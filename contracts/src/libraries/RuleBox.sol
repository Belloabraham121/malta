// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title RuleBox
/// @notice The depositor's hard rules for a vault, and the check every proposed move must pass.
/// @dev Design: docs/design/contracts.md (RuleBox, vault state machine), security.md.
///      Pure functions only: the vault passes in state and prices, so preview() and propose() always
///      reach the same verdict.
library RuleBox {
    enum State {
        Active,
        Cooling,
        Idle,
        Retired
    }

    enum Kind {
        Hold,
        Shift,
        Resize,
        Exit,
        Migrate
    }

    enum Reason {
        Ok,
        BadState,
        Cooldown,
        TooManyMoves,
        WidthTooSmall,
        WidthTooLarge,
        NotAligned,
        TwapDeviation,
        PoolNotAllowed,
        BadParams
    }

    /// @dev Ticks stand in for basis points: one tick is a 0.01% price step.
    struct Rules {
        uint32 cooldown; // seconds after a range move before the next one
        uint8 maxMovesPerDay; // range moves (Shift, Resize, Migrate) per rolling 24 h
        uint24 minWidth; // ticks
        uint24 maxWidth; // ticks
        uint24 maxSlippageTicks; // every internal swap stops this far past the TWAP price
        uint24 maxTwapDeviation; // refuse range moves and deposits while |spot - TWAP| is larger
        uint16 maxLossVsHoldBps; // stopLoss() opens when NAV is this far below holding
        bool safeIsToken0; // Exit converts everything into this side of the pair
    }

    struct Move {
        Kind kind;
        int24 tickLower; // Shift, Migrate
        int24 tickUpper; // Shift, Migrate
        int16 resizeBps; // Resize: -10_000..10_000, not 0
        bool zeroForOne; // Shift, Migrate: direction of the optional rebalancing swap
        uint128 swapAmount; // Shift, Migrate: exact input of that swap (0 = no swap)
        uint256 targetPool; // Migrate: index into the vault's allowed pools
    }

    struct Context {
        State state;
        uint32 now_;
        uint32 lastMoveAt;
        uint8 movesInWindow; // range moves since windowStart
        uint32 windowStart;
        int24 spotTick;
        int24 twapTick;
        bool twapAvailable; // false until the hook has a full TWAP window; range moves need it
        int24 tickSpacing; // of the pool the move lands in (target pool for Migrate)
        uint256 allowedPools; // count of allowed pools (Migrate)
        uint256 currentPool; // index of the pool the vault is in
    }

    uint32 internal constant DAY = 1 days;
    int16 internal constant MAX_BPS = 10_000;

    error RulesInvalid();
    error RulesLoosened();

    // ---------- presets (docs/design/cli-and-watch.md: safe, balanced, aggressive) ----------

    function safe(bool safeIsToken0) internal pure returns (Rules memory) {
        return Rules({
            cooldown: 24 hours,
            maxMovesPerDay: 1,
            minWidth: 2000,
            maxWidth: 20_000,
            maxSlippageTicks: 20,
            maxTwapDeviation: 30,
            maxLossVsHoldBps: 300,
            safeIsToken0: safeIsToken0
        });
    }

    function balanced(bool safeIsToken0) internal pure returns (Rules memory) {
        return Rules({
            cooldown: 12 hours,
            maxMovesPerDay: 2,
            minWidth: 200,
            maxWidth: 4000,
            maxSlippageTicks: 30,
            maxTwapDeviation: 50,
            maxLossVsHoldBps: 500,
            safeIsToken0: safeIsToken0
        });
    }

    function aggressive(bool safeIsToken0) internal pure returns (Rules memory) {
        return Rules({
            cooldown: 1 hours,
            maxMovesPerDay: 6,
            minWidth: 60,
            maxWidth: 2000,
            maxSlippageTicks: 50,
            maxTwapDeviation: 100,
            maxLossVsHoldBps: 1000,
            safeIsToken0: safeIsToken0
        });
    }

    // ---------- validation ----------

    /// @notice Reverts unless the rules are internally consistent.
    function validate(Rules memory r) internal pure {
        if (
            r.minWidth == 0 || r.minWidth > r.maxWidth || r.maxMovesPerDay == 0 || r.maxSlippageTicks == 0
                || r.maxTwapDeviation == 0 || r.maxLossVsHoldBps == 0 || r.maxLossVsHoldBps > 10_000
        ) revert RulesInvalid();
    }

    /// @notice Reverts unless every field of `next` is equal to or stricter than `current`.
    function requireTighter(Rules memory current, Rules memory next) internal pure {
        validate(next);
        if (
            next.cooldown < current.cooldown || next.maxMovesPerDay > current.maxMovesPerDay
                || next.minWidth < current.minWidth || next.maxWidth > current.maxWidth
                || next.maxSlippageTicks > current.maxSlippageTicks || next.maxTwapDeviation > current.maxTwapDeviation
                || next.maxLossVsHoldBps > current.maxLossVsHoldBps || next.safeIsToken0 != current.safeIsToken0
        ) revert RulesLoosened();
    }

    // ---------- the check ----------

    /// @notice The verdict on one move. Same inputs, same answer, for preview and propose.
    /// @dev Exit is always allowed while a position exists (Active or Cooling), even in cooldown or
    ///      over the move cap: leaving must never be blocked by rules. Its swap is still price-limited.
    function check(Move memory m, Rules memory r, Context memory c) internal pure returns (Reason) {
        if (c.state == State.Retired) return Reason.BadState;
        if (m.kind == Kind.Hold) return Reason.Ok;

        if (m.kind == Kind.Exit) {
            return c.state == State.Idle ? Reason.BadState : Reason.Ok;
        }

        // Range moves: Shift, Resize, Migrate.
        if (m.kind == Kind.Resize) {
            if (c.state == State.Idle) return Reason.BadState;
            if (m.resizeBps == 0 || m.resizeBps > MAX_BPS || m.resizeBps < -MAX_BPS) return Reason.BadParams;
        }
        if (c.state == State.Cooling) return Reason.Cooldown;
        if (c.lastMoveAt != 0 && c.now_ < c.lastMoveAt + r.cooldown) return Reason.Cooldown;
        uint8 moves = c.now_ >= c.windowStart + DAY ? 0 : c.movesInWindow;
        if (moves >= r.maxMovesPerDay) return Reason.TooManyMoves;
        if (!c.twapAvailable || _deviation(c.spotTick, c.twapTick) > r.maxTwapDeviation) {
            return Reason.TwapDeviation;
        }

        if (m.kind == Kind.Shift || m.kind == Kind.Migrate) {
            if (m.kind == Kind.Migrate && (m.targetPool >= c.allowedPools || m.targetPool == c.currentPool)) {
                return Reason.PoolNotAllowed;
            }
            if (m.tickLower >= m.tickUpper) return Reason.BadParams;
            if (m.tickLower % c.tickSpacing != 0 || m.tickUpper % c.tickSpacing != 0) return Reason.NotAligned;
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 width = uint256(int256(m.tickUpper) - int256(m.tickLower));
            if (width < r.minWidth) return Reason.WidthTooSmall;
            if (width > r.maxWidth) return Reason.WidthTooLarge;
        }
        return Reason.Ok;
    }

    /// @notice True for kinds that count toward maxMovesPerDay and start a cooldown.
    function isRangeMove(Kind k) internal pure returns (bool) {
        return k == Kind.Shift || k == Kind.Resize || k == Kind.Migrate;
    }

    /// @notice Price limit for an internal swap: TWAP price moved `maxSlippageTicks` against the swapper.
    function limitTick(int24 twapTick, bool zeroForOne, uint24 maxSlippageTicks) internal pure returns (int24) {
        int256 t = zeroForOne
            ? int256(twapTick) - int256(uint256(maxSlippageTicks))
            : int256(twapTick) + int256(uint256(maxSlippageTicks));
        // v4 needs MIN_SQRT_PRICE < limit < MAX_SQRT_PRICE (strict), so stay one tick inside the range.
        if (t < -887_271) t = -887_271;
        if (t > 887_271) t = 887_271;
        // Clamped to the v4 tick range, so it fits int24.
        // forge-lint: disable-next-line(unsafe-typecast)
        return int24(t);
    }

    function _deviation(int24 a, int24 b) private pure returns (uint256) {
        int256 d = int256(a) - int256(b);
        // forge-lint: disable-next-line(unsafe-typecast)
        return d < 0 ? uint256(-d) : uint256(d);
    }
}

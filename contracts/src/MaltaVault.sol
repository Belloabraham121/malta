// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaHook} from "./MaltaHook.sol";
import {GhostMath} from "./libraries/GhostMath.sol";
import {RuleBox} from "./libraries/RuleBox.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {TransientSlot} from "@openzeppelin/contracts/utils/TransientSlot.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/utils/CurrencySettler.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

/// @title MaltaVault
/// @notice One managed strategy. Depositors hold ERC-20 shares; a manager (or its agent key) proposes
///         moves; RuleBox decides. Withdraw is always open.
/// @dev Design: docs/design/contracts.md (MaltaVault, RuleBox, state machine), security.md.
///      The vault owns its liquidity directly in the PoolManager through unlock/unlockCallback, with
///      one position at a time under a vault-specific salt. Every unlock settles to zero.
contract MaltaVault is ERC20, ReentrancyGuardTransient, IUnlockCallback {
    using SafeERC20 for IERC20;
    using CurrencySettler for Currency;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;
    using TransientSlot for bytes32;
    using TransientSlot for TransientSlot.BooleanSlot;

    // ---------- constants ----------

    /// @notice Shares minted to a dead address on the first deposit (first-depositor attack guard).
    uint256 public constant DEAD_SHARES = 1000;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 public constant MAX_POOLS = 4;
    /// @notice Keeper tip for a valid stopLoss, in basis points of the safe token after the exit.
    uint256 public constant KEEPER_TIP_BPS = 5;
    uint256 internal constant BPS = 10_000;

    // ---------- types ----------

    enum Action {
        Deposit,
        Withdraw,
        Move,
        Collect
    }

    struct Position {
        uint8 pool; // index into pools
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
    }

    struct Amounts {
        uint256 amount0;
        uint256 amount1;
    }

    // ---------- immutable config ----------

    IPoolManager public immutable poolManager;
    MaltaHook public immutable hook;
    Currency public immutable currency0;
    Currency public immutable currency1;
    address public immutable manager;
    address public immutable registry; // may retire the vault (phase 4); zero = none
    bytes32 public immutable salt;

    // ---------- state ----------

    PoolKey[] internal pools;
    RuleBox.Rules internal rules;
    Position public position;
    RuleBox.State public state;
    address public agent;

    uint32 public lastMoveAt;
    uint32 public windowStart;
    uint8 public movesInWindow;

    /// @notice What depositors put in since the epoch started, net of withdrawals ("just hold").
    Amounts public hold;
    /// @notice LP fees collected by the vault's positions since the epoch started.
    Amounts public feesCollected;
    /// @dev Reset by MaltaRegistry.closeEpoch in phase 4, so not immutable.
    // slither-disable-next-line immutable-states
    uint32 public epochStart;

    /// @dev keccak256("malta.vault.unlocking") - 1. Transient flag: set only while this vault itself is
    ///      inside poolManager.unlock, so unlockCallback data (including the payer) always comes from
    ///      this contract's own deposit/withdraw/move call.
    bytes32 internal constant UNLOCKING_SLOT = 0x5ff52c974059d155b9975df87a2fe4f844b73719d14391f8d4c2707f31f07088;

    // ---------- events ----------

    event Deposited(address indexed owner, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdrawn(address indexed owner, uint256 shares, uint256 amount0, uint256 amount1);
    event MoveProposed(address indexed caller, RuleBox.Move move);
    event MoveRefused(address indexed caller, RuleBox.Kind kind, RuleBox.Reason reason);
    event MoveExecuted(RuleBox.Kind kind, uint8 pool, int24 tickLower, int24 tickUpper, uint128 liquidity);
    event StateChanged(RuleBox.State from, RuleBox.State to);
    event StopLoss(address indexed keeper, uint256 nav, uint256 holdValue, uint256 tip);
    event RulesTightened(RuleBox.Rules rules);
    event AgentSet(address indexed agent);
    event FeesCollected(uint256 fee0, uint256 fee1);

    // ---------- errors ----------

    error NotManager();
    error NotManagerOrAgent();
    error NotPoolManager();
    error NotSelfUnlock();
    error BadPools();
    error BadInitialRange();
    error ZeroShares();
    error TooMuchIn(uint256 amount0, uint256 amount1);
    error TooLittleOut(uint256 amount0, uint256 amount1);
    error Expired();
    error Refused(RuleBox.Reason reason);
    error StopLossNotReached(uint256 nav, uint256 holdValue);
    error InvalidTransition(RuleBox.State from, RuleBox.State to);
    error DepositPriceOff(int24 spot, int24 twap);
    error Retired();
    error NotRetirer();

    // ---------- modifiers ----------

    modifier onlyManagerOrAgent() {
        if (msg.sender != manager && msg.sender != agent) revert NotManagerOrAgent();
        _;
    }

    modifier beforeDeadline(uint256 deadline) {
        if (block.timestamp > deadline) revert Expired();
        _;
    }

    /// @param poolKeys Allowed pools. All must use the same two currencies and `hook_`. Index 0 is
    ///        where the vault starts. At most MAX_POOLS.
    /// @param rules_ Depositor rules (validated).
    /// @param tickLower Initial range, aligned to pool 0's tick spacing.
    constructor(
        string memory name_,
        string memory symbol_,
        IPoolManager poolManager_,
        MaltaHook hook_,
        PoolKey[] memory poolKeys,
        RuleBox.Rules memory rules_,
        address manager_,
        address registry_,
        int24 tickLower,
        int24 tickUpper
    ) ERC20(name_, symbol_) {
        if (poolKeys.length == 0 || poolKeys.length > MAX_POOLS || manager_ == address(0)) {
            revert BadPools();
        }
        for (uint256 i = 0; i < poolKeys.length; ++i) {
            PoolKey memory k = poolKeys[i];
            if (
                Currency.unwrap(k.currency0) != Currency.unwrap(poolKeys[0].currency0)
                    || Currency.unwrap(k.currency1) != Currency.unwrap(poolKeys[0].currency1)
                    || address(k.hooks) != address(hook_) || Currency.unwrap(k.currency0) == address(0)
            ) revert BadPools();
            // slither-disable-next-line unused-return (only the registered flag is needed)
            (bool registered,) = hook_.poolConfig(k.toId());
            if (!registered) revert BadPools();
            pools.push(k);
        }
        RuleBox.validate(rules_);
        int24 spacing = poolKeys[0].tickSpacing;
        if (tickLower >= tickUpper || tickLower % spacing != 0 || tickUpper % spacing != 0) revert BadInitialRange();
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 width = uint256(int256(tickUpper) - int256(tickLower));
        if (width < rules_.minWidth || width > rules_.maxWidth) revert BadInitialRange();

        poolManager = poolManager_;
        hook = hook_;
        currency0 = poolKeys[0].currency0;
        currency1 = poolKeys[0].currency1;
        manager = manager_;
        registry = registry_;
        salt = bytes32(uint256(uint160(address(this))));
        rules = rules_;
        position = Position({pool: 0, tickLower: tickLower, tickUpper: tickUpper, liquidity: 0});
        state = RuleBox.State.Active;
        epochStart = _now();
    }

    // =====================================================================
    // Depositors
    // =====================================================================

    /// @notice Mints exactly `shares`, pulling the matching share of every holding (pro rata).
    /// @dev The first deposit sets 1 share = 1 unit of liquidity in the initial range and locks
    ///      DEAD_SHARES. Refused while spot is far from the TWAP (deposit price manipulation guard).
    ///      Caller must approve this vault for both tokens.
    function deposit(uint256 shares, uint256 max0, uint256 max1, uint256 deadline)
        external
        nonReentrant
        beforeDeadline(deadline)
        returns (uint256 amount0, uint256 amount1)
    {
        if (state == RuleBox.State.Retired) revert Retired();
        if (shares == 0) revert ZeroShares();
        _requirePriceNearTwap();
        uint256 supply = totalSupply();
        if (supply == 0 && shares <= DEAD_SHARES) revert ZeroShares();

        bytes memory out = _unlock(abi.encode(Action.Deposit, msg.sender, shares, supply));
        (amount0, amount1) = abi.decode(out, (uint256, uint256));
        if (amount0 > max0 || amount1 > max1) revert TooMuchIn(amount0, amount1);

        hold.amount0 += amount0;
        hold.amount1 += amount1;
        if (supply == 0) {
            _mint(DEAD, DEAD_SHARES);
            _mint(msg.sender, shares - DEAD_SHARES);
        } else {
            _mint(msg.sender, shares);
        }
        emit Deposited(msg.sender, shares, amount0, amount1);
    }

    /// @notice Burns `shares` and sends the owner the same share of every holding. Never paused,
    ///         never gated by the manager, any state.
    function withdraw(uint256 shares, uint256 min0, uint256 min1, uint256 deadline)
        external
        nonReentrant
        beforeDeadline(deadline)
        returns (uint256 amount0, uint256 amount1)
    {
        if (shares == 0) revert ZeroShares();
        uint256 supply = totalSupply();
        // Effects first: burn before any token leaves (reverts on insufficient balance).
        _burn(msg.sender, shares);
        hold.amount0 -= FullMath.mulDiv(hold.amount0, shares, supply);
        hold.amount1 -= FullMath.mulDiv(hold.amount1, shares, supply);

        bytes memory out = _unlock(abi.encode(Action.Withdraw, msg.sender, shares, supply));
        (amount0, amount1) = abi.decode(out, (uint256, uint256));
        if (amount0 < min0 || amount1 < min1) revert TooLittleOut(amount0, amount1);
        emit Withdrawn(msg.sender, shares, amount0, amount1);
    }

    // =====================================================================
    // Manager
    // =====================================================================

    /// @notice Proposes a move. Refused moves revert with the RuleBox reason (see preview()).
    function propose(RuleBox.Move calldata move) external nonReentrant onlyManagerOrAgent {
        _syncCooling();
        RuleBox.Reason reason = RuleBox.check(move, rules, _context(move));
        if (reason != RuleBox.Reason.Ok) revert Refused(reason);
        emit MoveProposed(msg.sender, move);
        if (move.kind == RuleBox.Kind.Hold) return;
        _executeMove(move);
    }

    /// @notice Same verdict propose() would reach right now.
    function preview(RuleBox.Move calldata move) external view returns (RuleBox.Reason) {
        RuleBox.Context memory c = _context(move);
        // slither-disable-next-line incorrect-equality (enum comparison, not a balance)
        if (c.state == RuleBox.State.Cooling && c.now_ >= lastMoveAt + rules.cooldown) c.state = RuleBox.State.Active;
        return RuleBox.check(move, rules, c);
    }

    /// @notice Manager may only make rules stricter.
    function tightenRules(RuleBox.Rules calldata next) external nonReentrant {
        if (msg.sender != manager) revert NotManager();
        RuleBox.requireTighter(rules, next);
        rules = next;
        emit RulesTightened(next);
    }

    /// @notice Sets the agent key (propose only). Zero removes it.
    function setAgent(address agent_) external {
        if (msg.sender != manager) revert NotManager();
        agent = agent_;
        emit AgentSet(agent_);
    }

    // =====================================================================
    // Registry (epochs, docs/design/contracts.md "Fee-proof pay")
    // =====================================================================

    /// @notice Ends the epoch's measurement: collects fees, prices NAV and hold at the TWAP, and if
    ///         NAV >= hold mints the manager a performance fee worth perfFeeBps of the fees earned.
    /// @dev Fee is paid in new shares (no tokens move). Call startEpoch() after any slash transfer.
    function closeEpoch(uint16 perfFeeBps, address feeTo)
        external
        nonReentrant
        returns (uint256 nav, uint256 holdValue, uint256 feeShares)
    {
        if (registry == address(0) || msg.sender != registry) revert NotRetirer();
        if (position.liquidity > 0) _unlock(abi.encode(Action.Collect));
        (nav, holdValue) = navAndHold();
        uint256 supply = totalSupply();
        if (nav >= holdValue && supply > 0 && perfFeeBps > 0) {
            uint160 twap = hook.twapSqrtPriceX96(pools[position.pool].toId());
            uint256 feeValue =
                GhostMath.valueInToken1(feesCollected.amount0, feesCollected.amount1, twap) * perfFeeBps / BPS;
            if (feeValue > 0 && feeValue < nav) {
                feeShares = FullMath.mulDiv(supply, feeValue, nav - feeValue);
                _mint(feeTo, feeShares);
            }
        }
    }

    /// @notice Starts a new epoch: the hold baseline becomes what the vault holds now.
    function startEpoch() external nonReentrant {
        if (registry == address(0) || msg.sender != registry) revert NotRetirer();
        Position memory p = position;
        PoolKey memory k = pools[p.pool];
        (hold.amount0, hold.amount1) = _holdings(p, k, hook.twapSqrtPriceX96(k.toId()));
        feesCollected = Amounts(0, 0);
        epochStart = _now();
    }

    /// @notice Retires the vault: withdraw only from now on. Manager or registry.
    function retire() external nonReentrant {
        if (msg.sender != manager && (registry == address(0) || msg.sender != registry)) revert NotRetirer();
        _transition(RuleBox.State.Retired);
    }

    // =====================================================================
    // Anyone
    // =====================================================================

    /// @notice Exits to the safe token when NAV is maxLossVsHoldBps below holding (TWAP prices).
    function stopLoss() external nonReentrant {
        _syncCooling();
        if (state != RuleBox.State.Active && state != RuleBox.State.Cooling) revert Refused(RuleBox.Reason.BadState);
        (uint256 nav, uint256 holdValue) = navAndHold();
        if (holdValue == 0 || nav * BPS > holdValue * (BPS - rules.maxLossVsHoldBps)) {
            revert StopLossNotReached(nav, holdValue);
        }

        _executeMove(_exitMove());

        Currency safeC = rules.safeIsToken0 ? currency0 : currency1;
        uint256 tip = safeC.balanceOfSelf() * KEEPER_TIP_BPS / BPS;
        emit StopLoss(msg.sender, nav, holdValue, tip);
        if (tip > 0) IERC20(Currency.unwrap(safeC)).safeTransfer(msg.sender, tip);
    }

    // =====================================================================
    // Views
    // =====================================================================

    function getRules() external view returns (RuleBox.Rules memory) {
        return rules;
    }

    function poolCount() external view returns (uint256) {
        return pools.length;
    }

    function poolKey(uint256 i) external view returns (PoolKey memory) {
        return pools[i];
    }

    /// @notice Everything the vault holds now: position at spot price, uncollected fees, idle tokens.
    function totalAmounts() public view returns (uint256 amount0, uint256 amount1) {
        Position memory p = position;
        PoolKey memory k = pools[p.pool];
        // slither-disable-next-line unused-return (only the price is needed)
        (uint160 spot,,,) = poolManager.getSlot0(k.toId());
        (amount0, amount1) = _holdings(p, k, spot);
    }

    /// @notice Most shares that `amount0` and `amount1` can buy right now, minus a small safety margin
    ///         (1e-6 + 1 share) so deposit()'s round-up never asks for more than given.
    function previewShares(uint256 amount0, uint256 amount1) external view returns (uint256 shares) {
        uint256 supply = totalSupply();
        Position memory p = position;
        PoolKey memory k = pools[p.pool];
        // slither-disable-next-line unused-return (only the price is needed)
        (uint160 spot,,,) = poolManager.getSlot0(k.toId());
        if (supply == 0) {
            shares = LiquidityAmounts.getLiquidityForAmounts(
                spot,
                TickMath.getSqrtPriceAtTick(p.tickLower),
                TickMath.getSqrtPriceAtTick(p.tickUpper),
                amount0,
                amount1
            );
        } else {
            (uint256 t0, uint256 t1) = _holdings(p, k, spot);
            if (t0 == 0 && t1 == 0) return 0;
            uint256 s0 = t0 == 0 ? type(uint256).max : FullMath.mulDiv(amount0, supply, t0);
            uint256 s1 = t1 == 0 ? type(uint256).max : FullMath.mulDiv(amount1, supply, t1);
            shares = s0 < s1 ? s0 : s1;
        }
        shares = shares - shares / 1e6;
        shares = shares > 1 ? shares - 1 : 0;
    }

    /// @notice NAV and the "just hold" value, both in token1 at the hook TWAP price.
    function navAndHold() public view returns (uint256 nav, uint256 holdValue) {
        Position memory p = position;
        PoolKey memory k = pools[p.pool];
        uint160 twap = hook.twapSqrtPriceX96(k.toId());
        (uint256 a0, uint256 a1) = _holdings(p, k, twap);
        nav = GhostMath.valueInToken1(a0, a1, twap);
        holdValue = GhostMath.valueInToken1(hold.amount0, hold.amount1, twap);
    }

    // =====================================================================
    // PoolManager callback
    // =====================================================================

    /// @inheritdoc IUnlockCallback
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        if (!UNLOCKING_SLOT.asBoolean().tload()) revert NotSelfUnlock();
        Action action = abi.decode(data[:32], (Action));
        if (action == Action.Deposit) {
            (, address payer, uint256 shares, uint256 supply) = abi.decode(data, (Action, address, uint256, uint256));
            return _onDeposit(payer, shares, supply);
        }
        if (action == Action.Withdraw) {
            (, address to, uint256 shares, uint256 supply) = abi.decode(data, (Action, address, uint256, uint256));
            return _onWithdraw(to, shares, supply);
        }
        if (action == Action.Collect) {
            _collectFees(position, pools[position.pool]);
            return "";
        }
        (, RuleBox.Move memory move) = abi.decode(data, (Action, RuleBox.Move));
        _onMove(move);
        return "";
    }

    // =====================================================================
    // Internal: unlock flows
    // =====================================================================

    function _unlock(bytes memory data) internal returns (bytes memory out) {
        UNLOCKING_SLOT.asBoolean().tstore(true);
        out = poolManager.unlock(data);
        UNLOCKING_SLOT.asBoolean().tstore(false);
    }

    function _onDeposit(address payer, uint256 shares, uint256 supply) internal returns (bytes memory) {
        Position memory p = position;
        PoolKey memory k = pools[p.pool];
        _collectFees(p, k);

        uint256 idle0 = currency0.balanceOfSelf();
        uint256 idle1 = currency1.balanceOfSelf();
        uint128 addL = 0;
        uint256 in0 = 0;
        uint256 in1 = 0;
        if (supply == 0) {
            // 1 share = 1 unit of liquidity on the first deposit.
            addL = _toUint128(shares);
        } else {
            addL = _toUint128(FullMath.mulDivRoundingUp(p.liquidity, shares, supply));
            in0 = FullMath.mulDivRoundingUp(idle0, shares, supply);
            in1 = FullMath.mulDivRoundingUp(idle1, shares, supply);
        }
        if (addL > 0 && (p.liquidity > 0 || supply == 0) && state != RuleBox.State.Idle) {
            _modify(k, p.tickLower, p.tickUpper, int256(uint256(addL)));
            position.liquidity = p.liquidity + addL;
        }
        // Pay what the pool is owed from the depositor; then pull the idle share into the vault.
        // `payer` is always deposit()'s msg.sender: unlockCallback only runs inside this vault's own
        // unlock (UNLOCKING_SLOT), so no caller can name someone else as payer (SF-11).
        (uint256 pool0, uint256 pool1) = _settleFrom(payer);
        // slither-disable-next-line arbitrary-send-erc20
        if (in0 > 0) IERC20(Currency.unwrap(currency0)).safeTransferFrom(payer, address(this), in0);
        // slither-disable-next-line arbitrary-send-erc20
        if (in1 > 0) IERC20(Currency.unwrap(currency1)).safeTransferFrom(payer, address(this), in1);
        return abi.encode(pool0 + in0, pool1 + in1);
    }

    function _onWithdraw(address to, uint256 shares, uint256 supply) internal returns (bytes memory) {
        Position memory p = position;
        PoolKey memory k = pools[p.pool];
        _collectFees(p, k);

        uint256 out0 = FullMath.mulDiv(currency0.balanceOfSelf(), shares, supply);
        uint256 out1 = FullMath.mulDiv(currency1.balanceOfSelf(), shares, supply);
        uint128 removeL = _toUint128(FullMath.mulDiv(p.liquidity, shares, supply));
        if (removeL > 0) {
            _modify(k, p.tickLower, p.tickUpper, -int256(uint256(removeL)));
            position.liquidity = p.liquidity - removeL;
        }
        (uint256 pool0, uint256 pool1) = _takeTo(to);
        if (out0 > 0) IERC20(Currency.unwrap(currency0)).safeTransfer(to, out0);
        if (out1 > 0) IERC20(Currency.unwrap(currency1)).safeTransfer(to, out1);
        return abi.encode(pool0 + out0, pool1 + out1);
    }

    function _executeMove(RuleBox.Move memory move) internal {
        _unlock(abi.encode(Action.Move, move));
        RuleBox.State from = state;
        if (move.kind == RuleBox.Kind.Exit) {
            _transition(RuleBox.State.Idle);
        } else {
            _countMove();
            if (from != RuleBox.State.Cooling) _transition(RuleBox.State.Cooling);
        }
        Position memory p = position;
        emit MoveExecuted(move.kind, p.pool, p.tickLower, p.tickUpper, p.liquidity);
    }

    // slither-disable-next-line reentrancy-no-eth (inside nonReentrant; PoolManager is trusted; SF-12)
    function _onMove(RuleBox.Move memory move) internal {
        Position memory p = position;
        PoolKey memory k = pools[p.pool];

        if (move.kind == RuleBox.Kind.Resize) {
            _resize(p, k, move.resizeBps);
        } else if (move.kind == RuleBox.Kind.Exit) {
            _removeAll(p, k);
            _swapAllToSafe(k);
        } else {
            // Shift (and, in phase 3, Migrate): leave the old range, rebalance, enter the new one.
            _removeAll(p, k);
            PoolKey memory target = k;
            uint8 targetIndex = p.pool;
            if (move.kind == RuleBox.Kind.Migrate) {
                // forge-lint: disable-next-line(unsafe-typecast)
                targetIndex = uint8(move.targetPool);
                target = pools[targetIndex];
            }
            if (move.swapAmount > 0) _limitedSwap(target, move.zeroForOne, move.swapAmount);
            uint128 newL = _addMax(target, move.tickLower, move.tickUpper);
            position =
                Position({pool: targetIndex, tickLower: move.tickLower, tickUpper: move.tickUpper, liquidity: newL});
        }
        _settleSelf();
    }

    // =====================================================================
    // Internal: pool actions (only inside unlockCallback)
    // =====================================================================

    function _modify(PoolKey memory k, int24 lower, int24 upper, int256 liquidityDelta)
        internal
        returns (BalanceDelta fees)
    {
        // slither-disable-next-line unused-return (caller delta is settled via currencyDelta)
        (, fees) = poolManager.modifyLiquidity(
            k,
            ModifyLiquidityParams({tickLower: lower, tickUpper: upper, liquidityDelta: liquidityDelta, salt: salt}),
            ""
        );
        _recordFees(fees);
    }

    /// @dev Zero-delta modify collects the position's fees into the vault, so share math sees them.
    function _collectFees(Position memory p, PoolKey memory k) internal {
        if (p.liquidity == 0) return;
        _modify(k, p.tickLower, p.tickUpper, 0);
        _takeTo(address(this));
    }

    function _removeAll(Position memory p, PoolKey memory k) internal {
        if (p.liquidity == 0) return;
        _modify(k, p.tickLower, p.tickUpper, -int256(uint256(p.liquidity)));
        position.liquidity = 0;
    }

    function _resize(Position memory p, PoolKey memory k, int16 bps) internal {
        if (bps < 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint128 removeL = _toUint128(uint256(p.liquidity) * uint256(uint16(-bps)) / BPS);
            if (removeL == 0) return;
            _modify(k, p.tickLower, p.tickUpper, -int256(uint256(removeL)));
            position.liquidity = p.liquidity - removeL;
        } else {
            // Grow from idle tokens only, capped by what idle balances can fund.
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 wanted = uint256(p.liquidity) * uint256(uint16(bps)) / BPS;
            uint128 fundable = _liquidityFor(k, p.tickLower, p.tickUpper);
            uint128 addL = _toUint128(wanted < fundable ? wanted : fundable);
            if (addL == 0) return;
            _modify(k, p.tickLower, p.tickUpper, int256(uint256(addL)));
            position.liquidity = p.liquidity + addL;
        }
    }

    function _addMax(PoolKey memory k, int24 lower, int24 upper) internal returns (uint128 liquidity) {
        liquidity = _liquidityFor(k, lower, upper);
        if (liquidity > 0) _modify(k, lower, upper, int256(uint256(liquidity)));
    }

    /// @dev Liquidity the vault can fund in [lower, upper) from idle balances plus open credits.
    function _liquidityFor(PoolKey memory k, int24 lower, int24 upper) internal view returns (uint128) {
        // slither-disable-next-line unused-return (only the price is needed)
        (uint160 spot,,,) = poolManager.getSlot0(k.toId());
        uint256 avail0 = _available(currency0);
        uint256 avail1 = _available(currency1);
        // v4 rounds owed amounts up; keep 2 wei of slack so the vault can always pay.
        avail0 = avail0 > 2 ? avail0 - 2 : 0;
        avail1 = avail1 > 2 ? avail1 - 2 : 0;
        return LiquidityAmounts.getLiquidityForAmounts(
            spot, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), avail0, avail1
        );
    }

    /// @dev Vault balance plus whatever the PoolManager currently owes the vault (or minus what it owes).
    function _available(Currency c) internal view returns (uint256) {
        int256 total = int256(c.balanceOfSelf()) + poolManager.currencyDelta(address(this), c);
        // forge-lint: disable-next-line(unsafe-typecast)
        return total > 0 ? uint256(total) : 0;
    }

    /// @dev Exact-input swap, stopped at the TWAP price +- maxSlippageTicks. Skipped (never reverts)
    ///      when spot is already past that limit, so an exit can never be blocked by the price.
    function _limitedSwap(PoolKey memory k, bool zeroForOne, uint256 amountIn) internal {
        if (amountIn == 0) return;
        PoolId id = k.toId();
        (bool twapOk, int24 twap) = _tryTwap(id);
        if (!twapOk) return; // no fair price yet: keep tokens rather than swap blind
        uint160 limit = TickMath.getSqrtPriceAtTick(RuleBox.limitTick(twap, zeroForOne, rules.maxSlippageTicks));
        // slither-disable-next-line unused-return (only the price is needed)
        (uint160 spot,,,) = poolManager.getSlot0(id);
        if (zeroForOne ? limit >= spot : limit <= spot) return;
        // slither-disable-next-line unused-return (the swap delta is settled via currencyDelta)
        poolManager.swap(
            k,
            SwapParams({
                zeroForOne: zeroForOne, amountSpecified: -SafeCast.toInt256(amountIn), sqrtPriceLimitX96: limit
            }),
            ""
        );
    }

    function _swapAllToSafe(PoolKey memory k) internal {
        bool safe0 = rules.safeIsToken0;
        // Selling token1 for token0 is oneForZero (zeroForOne = false).
        uint256 amount = _available(safe0 ? currency1 : currency0);
        _limitedSwap(k, !safe0, amount);
    }

    // =====================================================================
    // Internal: settlement
    // =====================================================================

    /// @dev Pays every negative delta from `payer` (transferFrom) and takes positive deltas to the vault.
    function _settleFrom(address payer) internal returns (uint256 paid0, uint256 paid1) {
        paid0 = _settleOne(currency0, payer);
        paid1 = _settleOne(currency1, payer);
    }

    function _settleOne(Currency c, address payer) internal returns (uint256 paid) {
        int256 d = poolManager.currencyDelta(address(this), c);
        if (d < 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            paid = uint256(-d);
            c.settle(poolManager, payer, paid, false);
        } else if (d > 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            c.take(poolManager, address(this), uint256(d), false);
        }
    }

    /// @dev Takes every positive delta to `to`. Negative deltas are paid by the vault.
    function _takeTo(address to) internal returns (uint256 got0, uint256 got1) {
        got0 = _takeOne(currency0, to);
        got1 = _takeOne(currency1, to);
    }

    function _takeOne(Currency c, address to) internal returns (uint256 got) {
        int256 d = poolManager.currencyDelta(address(this), c);
        if (d > 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            got = uint256(d);
            c.take(poolManager, to, got, false);
        } else if (d < 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            c.settle(poolManager, address(this), uint256(-d), false);
        }
    }

    /// @dev Vault pays its own debts and keeps its own credits.
    function _settleSelf() internal {
        _takeOne(currency0, address(this));
        _takeOne(currency1, address(this));
    }

    function _recordFees(BalanceDelta fees) internal {
        int128 f0 = fees.amount0();
        int128 f1 = fees.amount1();
        if (f0 > 0 || f1 > 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 u0 = f0 > 0 ? uint256(int256(f0)) : 0;
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 u1 = f1 > 0 ? uint256(int256(f1)) : 0;
            feesCollected.amount0 += u0;
            feesCollected.amount1 += u1;
            emit FeesCollected(u0, u1);
        }
    }

    // =====================================================================
    // Internal: state machine and helpers
    // =====================================================================

    /// @dev The only place state changes. Allowed pairs are the table in docs/design/contracts.md.
    function _transition(RuleBox.State to) internal {
        RuleBox.State from = state;
        bool ok = to == RuleBox.State.Retired
            ? from != RuleBox.State.Retired
            : from == RuleBox.State.Active
                ? (to == RuleBox.State.Cooling || to == RuleBox.State.Idle)
                : from == RuleBox.State.Cooling
                    ? (to == RuleBox.State.Active || to == RuleBox.State.Idle)
                    : from == RuleBox.State.Idle ? to == RuleBox.State.Cooling : false;
        if (!ok) revert InvalidTransition(from, to);
        state = to;
        emit StateChanged(from, to);
    }

    function _syncCooling() internal {
        if (state == RuleBox.State.Cooling && _now() >= lastMoveAt + rules.cooldown) {
            _transition(RuleBox.State.Active);
        }
    }

    function _countMove() internal {
        uint32 t = _now();
        if (t >= windowStart + RuleBox.DAY) {
            windowStart = t;
            movesInWindow = 0;
        }
        ++movesInWindow;
        lastMoveAt = t;
    }

    /// @dev Never reverts, so an Exit can always be checked. A missing TWAP is reported, not thrown.
    function _context(RuleBox.Move memory move) internal view returns (RuleBox.Context memory c) {
        Position memory p = position;
        PoolKey memory k = pools[p.pool];
        bool migrate = move.kind == RuleBox.Kind.Migrate && move.targetPool < pools.length;
        PoolKey memory landing = migrate ? pools[move.targetPool] : k;
        // Deviation is checked where the rebalancing swap and the new position happen.
        PoolId id = landing.toId();
        // slither-disable-next-line unused-return
        (, int24 spot,,) = poolManager.getSlot0(id);
        (bool twapOk, int24 twap) = _tryTwap(id);
        c = RuleBox.Context({
            state: state,
            now_: _now(),
            lastMoveAt: lastMoveAt,
            movesInWindow: movesInWindow,
            windowStart: windowStart,
            spotTick: spot,
            twapTick: twap,
            twapAvailable: twapOk,
            tickSpacing: landing.tickSpacing,
            allowedPools: pools.length,
            currentPool: p.pool
        });
    }

    function _tryTwap(PoolId id) internal view returns (bool ok, int24 tick) {
        try hook.twapTick(id) returns (int24 t) {
            return (true, t);
        } catch {
            return (false, 0);
        }
    }

    function _requirePriceNearTwap() internal view {
        PoolId id = pools[position.pool].toId();
        // slither-disable-next-line unused-return (only the tick is needed)
        (, int24 spot,,) = poolManager.getSlot0(id);
        int24 twap = hook.twapTick(id);
        int256 d = int256(spot) - int256(twap);
        if (d < 0) d = -d;
        // forge-lint: disable-next-line(unsafe-typecast)
        if (uint256(d) > rules.maxTwapDeviation) revert DepositPriceOff(spot, twap);
    }

    /// @dev Position amounts at `sqrtPriceX96` + uncollected fees + idle balances.
    function _holdings(Position memory p, PoolKey memory k, uint160 sqrtPriceX96)
        internal
        view
        returns (uint256 amount0, uint256 amount1)
    {
        amount0 = currency0.balanceOfSelf();
        amount1 = currency1.balanceOfSelf();
        if (p.liquidity == 0) return (amount0, amount1);
        (uint256 a0, uint256 a1) = GhostMath.amountsForLiquidity(sqrtPriceX96, p.tickLower, p.tickUpper, p.liquidity);
        (uint256 f0, uint256 f1) = _uncollectedFees(p, k);
        amount0 += a0 + f0;
        amount1 += a1 + f1;
    }

    function _uncollectedFees(Position memory p, PoolKey memory k) internal view returns (uint256 f0, uint256 f1) {
        PoolId id = k.toId();
        // slither-disable-next-line unused-return (liquidity comes from storage)
        (, uint256 last0, uint256 last1) =
            poolManager.getPositionInfo(id, address(this), p.tickLower, p.tickUpper, salt);
        (uint256 in0, uint256 in1) = poolManager.getFeeGrowthInside(id, p.tickLower, p.tickUpper);
        unchecked {
            f0 = FullMath.mulDiv(in0 - last0, p.liquidity, 1 << 128);
            f1 = FullMath.mulDiv(in1 - last1, p.liquidity, 1 << 128);
        }
    }

    function _exitMove() internal pure returns (RuleBox.Move memory m) {
        m.kind = RuleBox.Kind.Exit;
    }

    function _toUint128(uint256 x) internal pure returns (uint128) {
        if (x > type(uint128).max) revert TooMuchIn(x, 0);
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint128(x);
    }

    function _now() internal view returns (uint32) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint32(block.timestamp);
    }
}

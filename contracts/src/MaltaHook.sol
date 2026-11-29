// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IMaltaRegistry} from "./interfaces/IMaltaRegistry.sol";
import {GhostMath} from "./libraries/GhostMath.sol";
import {Heatmap} from "./libraries/Heatmap.sol";
import {Twap} from "./libraries/Twap.sol";
import {SlotDerivation} from "@openzeppelin/contracts/utils/SlotDerivation.sol";
import {TransientSlot} from "@openzeppelin/contracts/utils/TransientSlot.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @title MaltaHook
/// @notice Watches swaps. Keeps a fee heatmap and a TWAP per pool, and scores ghost positions.
/// @dev Design: docs/design/contracts.md (MaltaHook), shadow-score.md.
///      The hook holds no tokens, returns no deltas and never overrides fees. A bug here can make
///      scores wrong; it cannot move money. Swap-path callbacks are written so they cannot revert
///      for a registered pool.
contract MaltaHook is BaseHook {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;
    using Twap for Twap.State;
    using SlotDerivation for bytes32;
    using TransientSlot for bytes32;
    using TransientSlot for TransientSlot.Int256Slot;
    using TransientSlot for TransientSlot.Uint256Slot;

    // ---------- constants ----------

    /// @notice Bucket width = tickSpacing * BUCKET_K.
    int24 public constant BUCKET_K = 10;
    /// @notice TWAP window used for every valuation.
    uint32 public constant TWAP_WINDOW = 30 minutes;
    /// @notice Buckets pre-warmed on each side of the start price.
    uint256 public constant PREWARM_RADIUS = 8;
    uint256 public constant MAX_GHOSTS_PER_MANAGER = 4;
    uint256 public constant MAX_GHOST_BUCKETS = 200;
    uint32 public constant GHOST_LIFETIME = 7 days;
    uint24 internal constant FEE_DENOMINATOR = 1_000_000;

    /// @dev keccak256("malta.hook.swap.before") - 1
    bytes32 internal constant SWAP_BEFORE_BASE = 0xde12be0c0c4e65947b5c4ad7f4a41cd7e4d63e762be606fdd3ca2700b2bcfc86;

    // ---------- types ----------

    struct PoolConfig {
        bool registered;
        int24 bucketWidth;
    }

    /// @notice Bucket totals at one moment. Ghost start totals are stored as a hash only.
    struct BucketTotals {
        uint128 fee0;
        uint128 fee1;
        uint256 growth0X128;
        uint256 growth1X128;
    }

    struct Ghost {
        address owner;
        uint32 start;
        uint32 expiry;
        bool closed;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint160 startSqrtPriceX96;
        PoolId poolId;
        bytes32 startTotalsHash;
    }

    struct GhostScore {
        int256 score; // WAD, 1e18 = +100%
        uint256 fee0;
        uint256 fee1;
        uint256 lpValue; // token1 units at TWAP
        uint256 holdValue;
        bool active;
    }

    // ---------- storage ----------

    IMaltaRegistry public immutable registry;

    mapping(PoolId => PoolConfig) public poolConfig;
    mapping(PoolId => Twap.State) internal twaps;
    mapping(PoolId => mapping(int24 => Heatmap.Bucket)) internal buckets;

    uint256 public nextGhostId = 1;
    mapping(uint256 => Ghost) internal ghosts;
    mapping(address => uint256[]) internal ghostsOf;

    // ---------- events ----------

    event PoolRegistered(PoolId indexed poolId, int24 bucketWidth, int24 tick);
    event BucketsUpdated(
        PoolId indexed poolId, int24 firstBucket, int24 lastBucket, bool feeInToken0, uint256 fee, bool coarse
    );
    event GhostCreated(
        uint256 indexed ghostId,
        address indexed owner,
        PoolId indexed poolId,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        uint160 startSqrtPriceX96,
        uint32 expiry,
        BucketTotals[] startTotals
    );
    event GhostClosed(uint256 indexed ghostId);

    // ---------- errors ----------

    error NotManager(address account);
    error PoolNotRegistered(PoolId poolId);
    error InvalidRange(int24 tickLower, int24 tickUpper);
    error RangeNotAligned(int24 tickLower, int24 tickUpper, int24 bucketWidth);
    error RangeTooWide(uint256 buckets, uint256 max);
    error ZeroLiquidity();
    error TooManyGhosts(address owner);
    error GhostNotFound(uint256 ghostId);
    error NotGhostOwner(uint256 ghostId, address caller);
    error GhostAlreadyClosed(uint256 ghostId);
    error StartTotalsMismatch(uint256 ghostId);
    error ZeroAddress();

    constructor(IPoolManager poolManager_, IMaltaRegistry registry_) BaseHook(poolManager_) {
        if (address(registry_) == address(0)) revert ZeroAddress();
        registry = registry_;
    }

    /// @inheritdoc BaseHook
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ---------- callbacks ----------

    /// @dev Registers the pool, starts its TWAP and pre-warms storage near the start price.
    ///      PoolManager calls this once per pool, so no re-registration path exists.
    function _afterInitialize(address, PoolKey calldata key, uint160, int24 tick) internal override returns (bytes4) {
        PoolId id = key.toId();
        int24 width = key.tickSpacing * BUCKET_K;
        poolConfig[id] = PoolConfig({registered: true, bucketWidth: width});

        Twap.State storage twap = twaps[id];
        twap.initialize(_now(), tick);
        twap.prewarm();
        Heatmap.prewarm(buckets[id], Heatmap.bucketOf(tick, width), PREWARM_RADIUS);

        emit PoolRegistered(id, width, tick);
        return this.afterInitialize.selector;
    }

    /// @dev Read-only snapshot into transient storage. Zero delta, no fee override, every path.
    ///      Needed (instead of storing the last values after each swap) so that donations, which
    ///      raise fee growth without a swap, are never counted as swap fees.
    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        if (poolConfig[id].registered) {
            // Only the tick is needed from slot0 (SF-7: intentional partial read).
            // slither-disable-next-line unused-return
            (, int24 tick,,) = poolManager.getSlot0(id);
            (uint256 g0, uint256 g1) = poolManager.getFeeGrowthGlobals(id);
            bytes32 base = SWAP_BEFORE_BASE.deriveMapping(PoolId.unwrap(id));
            base.asInt256().tstore(tick);
            bytes32(uint256(base) + 1).asUint256().tstore(g0);
            bytes32(uint256(base) + 2).asUint256().tstore(g1);
        }
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    /// @dev Splits this swap's LP fee into heatmap buckets and updates the TWAP. Returns no delta.
    function _afterSwap(address, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        PoolId id = key.toId();
        PoolConfig memory cfg = poolConfig[id];
        if (cfg.registered) {
            bool zeroForOne = params.zeroForOne;
            _recordSwap(id, cfg.bucketWidth, zeroForOne, zeroForOne ? delta.amount0() : delta.amount1());
        }
        return (this.afterSwap.selector, 0);
    }

    function _recordSwap(PoolId id, int24 width, bool zeroForOne, int128 inputDelta) internal {
        Heatmap.SwapInput memory s = Heatmap.SwapInput({
            tickBefore: 0, tickAfter: 0, width: width, feeInToken0: zeroForOne, fee: 0, growthX128: 0
        });

        bytes32 base = SWAP_BEFORE_BASE.deriveMapping(PoolId.unwrap(id));
        // The tick was stored from slot0's int24 tick, so it fits int24.
        // forge-lint: disable-next-line(unsafe-typecast)
        s.tickBefore = int24(base.asInt256().tload());
        uint256 growthBefore = bytes32(uint256(base) + (zeroForOne ? 1 : 2)).asUint256().tload();

        uint24 lpFee;
        // Only tick and LP fee are needed from slot0 (SF-7: intentional partial read).
        // slither-disable-next-line unused-return
        (, s.tickAfter,, lpFee) = poolManager.getSlot0(id);
        (uint256 g0After, uint256 g1After) = poolManager.getFeeGrowthGlobals(id);
        unchecked {
            // v4 fee growth wraps; the difference is correct mod 2^256.
            s.growthX128 = (zeroForOne ? g0After : g1After) - growthBefore;
        }
        s.fee = _lpFee(inputDelta, lpFee);

        Heatmap.SplitResult memory r = Heatmap.split(buckets[id], s);
        // `written` only reports whether a new slot was used; nothing depends on it (SF-7).
        // slither-disable-next-line unused-return
        twaps[id].write(_now(), s.tickAfter);

        emit BucketsUpdated(id, r.firstBucket, r.lastBucket, zeroForOne, s.fee, r.coarse);
    }

    // ---------- ghosts ----------

    /// @notice Starts a ghost (pretend position) for the caller.
    /// @dev Checks, then effects, then the event. The only external call is a view on the registry.
    ///      Range must be bucket-aligned so every bucket is fully inside or fully outside it.
    function createGhost(PoolKey calldata key, int24 tickLower, int24 tickUpper, uint128 liquidity)
        external
        returns (uint256 ghostId)
    {
        if (!registry.isManager(msg.sender)) revert NotManager(msg.sender);
        PoolId id = key.toId();
        PoolConfig memory cfg = poolConfig[id];
        if (!cfg.registered) revert PoolNotRegistered(id);
        if (liquidity == 0) revert ZeroLiquidity();
        if (tickLower >= tickUpper || tickLower < TickMath.MIN_TICK || tickUpper > TickMath.MAX_TICK) {
            revert InvalidRange(tickLower, tickUpper);
        }
        if (tickLower % cfg.bucketWidth != 0 || tickUpper % cfg.bucketWidth != 0) {
            revert RangeNotAligned(tickLower, tickUpper, cfg.bucketWidth);
        }
        int24 first = tickLower / cfg.bucketWidth;
        int24 last = tickUpper / cfg.bucketWidth - 1;
        // last >= first because the range is aligned and non-empty.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 count = uint256(int256(last) - int256(first)) + 1;
        if (count > MAX_GHOST_BUCKETS) revert RangeTooWide(count, MAX_GHOST_BUCKETS);

        _pruneGhosts(msg.sender);
        if (ghostsOf[msg.sender].length >= MAX_GHOSTS_PER_MANAGER) revert TooManyGhosts(msg.sender);

        // Reverts while the TWAP has less than TWAP_WINDOW of history: no ghost without a fair price.
        uint160 startPrice = twapSqrtPriceX96(id);
        BucketTotals[] memory totals = bucketTotals(id, first, last);
        uint32 nowTs = _now();

        ghostId = nextGhostId;
        ++nextGhostId;
        ghosts[ghostId] = Ghost({
            owner: msg.sender,
            start: nowTs,
            expiry: nowTs + GHOST_LIFETIME,
            closed: false,
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidity: liquidity,
            startSqrtPriceX96: startPrice,
            poolId: id,
            startTotalsHash: keccak256(abi.encode(totals))
        });
        ghostsOf[msg.sender].push(ghostId);

        emit GhostCreated(
            ghostId, msg.sender, id, tickLower, tickUpper, liquidity, startPrice, nowTs + GHOST_LIFETIME, totals
        );
    }

    /// @notice Closes one of the caller's ghosts and frees its slot.
    function closeGhost(uint256 ghostId) external {
        Ghost storage g = ghosts[ghostId];
        if (g.owner == address(0)) revert GhostNotFound(ghostId);
        if (g.owner != msg.sender) revert NotGhostOwner(ghostId, msg.sender);
        if (g.closed) revert GhostAlreadyClosed(ghostId);
        g.closed = true;
        _removeGhost(msg.sender, ghostId);
        emit GhostClosed(ghostId);
    }

    // ---------- views ----------

    /// @notice A ghost's record.
    function getGhost(uint256 ghostId) external view returns (Ghost memory) {
        return ghosts[ghostId];
    }

    /// @notice Ids of the owner's ghosts that still hold a slot (may include expired ones until pruned).
    function ghostIdsOf(address owner) external view returns (uint256[] memory) {
        return ghostsOf[owner];
    }

    /// @notice True when the ghost exists, is not closed and has not expired.
    function isGhostActive(uint256 ghostId) public view returns (bool) {
        Ghost storage g = ghosts[ghostId];
        return g.owner != address(0) && !g.closed && _now() < g.expiry;
    }

    /// @notice Scores a ghost. `startTotals` must be the array from its GhostCreated event.
    function ghostScore(uint256 ghostId, BucketTotals[] calldata startTotals)
        external
        view
        returns (GhostScore memory s)
    {
        Ghost memory g = ghosts[ghostId];
        if (g.owner == address(0)) revert GhostNotFound(ghostId);
        if (keccak256(abi.encode(startTotals)) != g.startTotalsHash) revert StartTotalsMismatch(ghostId);
        s = scoreRange(g.poolId, g.tickLower, g.tickUpper, g.liquidity, startTotals, g.startSqrtPriceX96);
        s.active = isGhostActive(ghostId);
    }

    /// @notice Scores any bucket-aligned range from given start totals and start price, using the
    ///         same math as ghosts. Used by brains and by vaults for their real positions.
    /// @dev `startTotals[i]` belongs to bucket tickLower / width + i.
    function scoreRange(
        PoolId id,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        BucketTotals[] calldata startTotals,
        uint160 startSqrtPriceX96
    ) public view returns (GhostScore memory s) {
        PoolConfig memory cfg = poolConfig[id];
        if (!cfg.registered) revert PoolNotRegistered(id);
        // Modulo checks tick alignment, not randomness (SF-7: weak-prng false positive).
        // slither-disable-next-line weak-prng
        if (tickLower % cfg.bucketWidth != 0 || tickUpper % cfg.bucketWidth != 0 || tickLower >= tickUpper) {
            revert RangeNotAligned(tickLower, tickUpper, cfg.bucketWidth);
        }
        int24 first = tickLower / cfg.bucketWidth;
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 count = uint256(int256(tickUpper / cfg.bucketWidth) - int256(first));
        if (count > MAX_GHOST_BUCKETS) revert RangeTooWide(count, MAX_GHOST_BUCKETS);
        if (startTotals.length != count) revert InvalidRange(tickLower, tickUpper);

        (s.fee0, s.fee1) = _dilutedFees(buckets[id], first, liquidity, startTotals);
        _value(s, twapSqrtPriceX96(id), startSqrtPriceX96, tickLower, tickUpper, liquidity);
    }

    /// @notice Raw bucket totals for buckets [fromBucket, toBucket] (at most MAX_GHOST_BUCKETS).
    function bucketTotals(PoolId id, int24 fromBucket, int24 toBucket)
        public
        view
        returns (BucketTotals[] memory totals)
    {
        if (toBucket < fromBucket) revert InvalidRange(fromBucket, toBucket);
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 count = uint256(int256(toBucket) - int256(fromBucket)) + 1;
        if (count > MAX_GHOST_BUCKETS) revert RangeTooWide(count, MAX_GHOST_BUCKETS);
        totals = new BucketTotals[](count);
        mapping(int24 => Heatmap.Bucket) storage poolBuckets = buckets[id];
        for (uint256 i = 0; i < count; ++i) {
            // forge-lint: disable-next-line(unsafe-typecast)
            Heatmap.Bucket storage b = poolBuckets[fromBucket + int24(int256(i))];
            totals[i] = BucketTotals({
                fee0: b.feeAmount0, fee1: b.feeAmount1, growth0X128: b.growth0X128, growth1X128: b.growth1X128
            });
        }
    }

    /// @notice TWAP tick over TWAP_WINDOW. Reverts until the pool has that much history.
    function twapTick(PoolId id) public view returns (int24) {
        if (!poolConfig[id].registered) revert PoolNotRegistered(id);
        return twaps[id].meanTick(_now(), TWAP_WINDOW);
    }

    /// @notice TWAP price over TWAP_WINDOW as sqrtPriceX96.
    function twapSqrtPriceX96(PoolId id) public view returns (uint160) {
        return TickMath.getSqrtPriceAtTick(twapTick(id));
    }

    /// @notice Number of TWAP observations stored for the pool.
    function twapSize(PoolId id) external view returns (uint256) {
        return twaps[id].size();
    }

    // ---------- internal ----------

    /// @dev LP fee of a swap from the swapper's delta of the input token (negative = paid in).
    ///      Never reverts: a non-negative delta gives 0, and |int128| always fits uint256.
    function _lpFee(int128 inputDelta, uint24 lpFee) internal pure returns (uint256) {
        if (inputDelta >= 0) return 0;
        // -int256(inputDelta) is positive here and at most 2^127.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 amountIn = uint256(-int256(inputDelta));
        return amountIn * lpFee / FEE_DENOMINATOR;
    }

    /// @dev Sums diluted fees over buckets first .. first + startTotals.length - 1.
    function _dilutedFees(
        mapping(int24 => Heatmap.Bucket) storage poolBuckets,
        int24 first,
        uint128 liquidity,
        BucketTotals[] calldata startTotals
    ) internal view returns (uint256 fee0, uint256 fee1) {
        for (uint256 i = 0; i < startTotals.length; ++i) {
            // i < MAX_GHOST_BUCKETS, so the cast is exact.
            // forge-lint: disable-next-line(unsafe-typecast)
            Heatmap.Bucket storage b = poolBuckets[first + int24(int256(i))];
            BucketTotals calldata t = startTotals[i];
            fee0 += GhostMath.dilutedFee(
                Heatmap.delta128(b.feeAmount0, t.fee0), Heatmap.delta256(b.growth0X128, t.growth0X128), liquidity
            );
            fee1 += GhostMath.dilutedFee(
                Heatmap.delta128(b.feeAmount1, t.fee1), Heatmap.delta256(b.growth1X128, t.growth1X128), liquidity
            );
        }
    }

    /// @dev Fills lpValue, holdValue and score. Fees must already be in `s`.
    function _value(
        GhostScore memory s,
        uint160 price,
        uint160 startPrice,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity
    ) internal pure {
        (uint256 a0Start, uint256 a1Start) = GhostMath.amountsForLiquidity(startPrice, tickLower, tickUpper, liquidity);
        (uint256 a0Now, uint256 a1Now) = GhostMath.amountsForLiquidity(price, tickLower, tickUpper, liquidity);
        GhostMath.ScoreInput memory input = GhostMath.ScoreInput({
            amount0Start: a0Start,
            amount1Start: a1Start,
            amount0Now: a0Now,
            amount1Now: a1Now,
            fee0: s.fee0,
            fee1: s.fee1,
            sqrtPriceX96: price
        });
        s.lpValue = GhostMath.valueInToken1(input.amount0Now, input.amount1Now, price);
        s.holdValue = GhostMath.valueInToken1(input.amount0Start, input.amount1Start, price);
        s.score = GhostMath.score(input);
    }

    function _pruneGhosts(address owner) internal {
        uint256[] storage ids = ghostsOf[owner];
        uint256 i = 0;
        while (i < ids.length) {
            if (isGhostActive(ids[i])) {
                ++i;
            } else {
                ids[i] = ids[ids.length - 1];
                ids.pop();
            }
        }
    }

    function _removeGhost(address owner, uint256 ghostId) internal {
        uint256[] storage ids = ghostsOf[owner];
        for (uint256 i = 0; i < ids.length; ++i) {
            if (ids[i] == ghostId) {
                ids[i] = ids[ids.length - 1];
                ids.pop();
                return;
            }
        }
    }

    function _now() internal view returns (uint32) {
        // Wraps in 2106; Twap treats time as uint32 like Uniswap v3.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint32(block.timestamp);
    }
}

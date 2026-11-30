// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaHook} from "../../src/MaltaHook.sol";
import {MockRegistry} from "../utils/MockRegistry.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolDonateTest} from "@uniswap/v4-core/src/test/PoolDonateTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Test} from "forge-std/Test.sol";

/// @notice Mainnet fork base: the real v4 PoolManager, real USDC and WETH, and 175 real swaps from
///         the mainnet ETH/USDC 0.05% v4 pool (blocks 26,520,000 to 26,520,599).
/// @dev Design: docs/design/simulation.md. Fixture made by scripts/fetch_swaps.py (public data).
///      RPC: MAINNET_RPC if set, else a free archive endpoint. Pinned block, so Foundry caches state.
///      Orientation: the real pool is ETH(0)/USDC(1). Ours are USDC(0)/WETH(1), so prices invert
///      and the real "ETH in" direction is our oneForZero.
abstract contract ForkBase is Test {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    IPoolManager internal constant MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    PoolId internal constant REAL_ETH_USDC =
        PoolId.wrap(0x21c67e77068de97969ba93d4aab21826d33ca12bb9f565d8496e8fda8a82ca27);
    string internal constant FIXTURE = "test/fixtures/eth-usdc-500-swaps.json";
    string internal constant DEFAULT_RPC = "https://eth.drpc.org";
    uint24 internal constant FEE = 500;
    int24 internal constant SPACING = 10;
    uint256 internal constant Q128 = 1 << 128;

    PoolSwapTest internal swapRouter;
    PoolModifyLiquidityTest internal lpRouter;
    PoolDonateTest internal donateRouter;
    MockRegistry internal registry;
    MaltaHook internal hook;

    uint256 internal forkBlock;
    uint256 internal forkTimestamp;

    // Real swaps, oriented for a USDC(0)/WETH(1) pool.
    struct RealSwap {
        uint256 blockNumber;
        bool zeroForOne; // in OUR orientation
        uint256 amountIn; // input token amount the real swapper paid
        uint160 sqrtPriceX96; // real post-swap price, inverted to OUR orientation
    }

    RealSwap[] internal realSwaps;
    uint128 internal realLiquidity; // real pool's active liquidity at the start of the window

    function setUp() public virtual {
        string memory json = vm.readFile(FIXTURE);
        forkBlock = vm.parseJsonUint(json, ".forkBlock");
        vm.createSelectFork(vm.envOr("MAINNET_RPC", DEFAULT_RPC), forkBlock);
        forkTimestamp = vm.getBlockTimestamp();
        _loadSwaps(json);

        swapRouter = new PoolSwapTest(MANAGER);
        lpRouter = new PoolModifyLiquidityTest(MANAGER);
        donateRouter = new PoolDonateTest(MANAGER);
        registry = new MockRegistry();
        hook = _deployHook();

        deal(USDC, address(this), 1e15); // 1e9 USDC
        deal(WETH, address(this), 1e27); // 1e9 WETH
        address[3] memory spenders = [address(swapRouter), address(lpRouter), address(donateRouter)];
        for (uint256 i = 0; i < 3; ++i) {
            IERC20(USDC).approve(spenders[i], type(uint256).max);
            IERC20(WETH).approve(spenders[i], type(uint256).max);
        }
    }

    /// @dev Test routers refund any ETH they hold. On mainnet their deterministic addresses can already
    ///      hold dust, so the test contract must accept ETH.
    receive() external payable {}

    // ---------- pools ----------

    function _key(IHooks hooks) internal pure returns (PoolKey memory) {
        return PoolKey(Currency.wrap(USDC), Currency.wrap(WETH), FEE, SPACING, hooks);
    }

    /// @dev Initializes a USDC/WETH pool at the real pool's price at the fork block.
    function _initAtRealPrice(IHooks hooks) internal returns (PoolKey memory k, PoolId id) {
        k = _key(hooks);
        id = k.toId();
        (uint160 realSqrt,,,) = MANAGER.getSlot0(REAL_ETH_USDC);
        MANAGER.initialize(k, _invert(realSqrt));
    }

    function _realTick() internal view returns (int24 tick) {
        (, tick,,) = MANAGER.getSlot0(REAL_ETH_USDC);
    }

    function _tick(PoolId id) internal view returns (int24 tick) {
        (, tick,,) = MANAGER.getSlot0(id);
    }

    function _price(PoolId id) internal view returns (uint160 p) {
        (p,,,) = MANAGER.getSlot0(id);
    }

    function _addLiquidity(PoolKey memory k, int24 lower, int24 upper, uint128 liquidity, bytes32 salt) internal {
        lpRouter.modifyLiquidity(
            k,
            ModifyLiquidityParams({
                tickLower: lower, tickUpper: upper, liquidityDelta: int256(uint256(liquidity)), salt: salt
            }),
            ""
        );
    }

    /// @dev Real pool's active liquidity on a range around our start price, aligned to `align`.
    function _seedLikeReal(PoolKey memory k, int24 halfWidth, int24 align) internal {
        int24 t = _tick(k.toId());
        int24 lower = _floor(t - halfWidth, align);
        int24 upper = _floor(t + halfWidth, align) + align;
        _addLiquidity(k, lower, upper, realLiquidity, bytes32(0));
    }

    // ---------- replay ----------

    /// @dev Moves chain time to the real swap's block (12 s per block).
    function _toBlock(uint256 blockNumber) internal {
        vm.roll(blockNumber);
        vm.warp(forkTimestamp + (blockNumber - forkBlock) * 12);
    }

    /// @dev Price mode: swap until our pool reaches the real post-swap price (arbitrage-like).
    function _replayPrice(PoolKey memory k, RealSwap memory s) internal returns (bool swapped) {
        uint160 current = _price(k.toId());
        if (s.sqrtPriceX96 == current) return false;
        bool zeroForOne = s.sqrtPriceX96 < current;
        swapRouter.swap(
            k,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: -1e30, sqrtPriceLimitX96: s.sqrtPriceX96}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        return true;
    }

    /// @dev Amount mode: swap the exact real input amount in the real direction.
    function _replayAmount(PoolKey memory k, RealSwap memory s) internal returns (BalanceDelta) {
        return swapRouter.swap(
            k,
            SwapParams({
                zeroForOne: s.zeroForOne,
                amountSpecified: -int256(s.amountIn),
                sqrtPriceLimitX96: s.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    // ---------- helpers ----------

    function _deployHook() internal returns (MaltaHook) {
        return _deployHookAt(0x4444);
    }

    function _deployHookAt(uint160 prefix) internal returns (MaltaHook) {
        uint160 flags = uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);
        address target = address(flags ^ (prefix << 144));
        deployCodeTo("MaltaHook.sol:MaltaHook", abi.encode(MANAGER, registry), target);
        return MaltaHook(target);
    }

    /// @dev Price of the inverse pair: sqrt(1/p) in Q96 = 2^192 / sqrtP.
    function _invert(uint160 sqrtPriceX96) internal pure returns (uint160) {
        return uint160((uint256(1) << 192) / sqrtPriceX96);
    }

    function _floor(int24 tick, int24 align) internal pure returns (int24) {
        int24 q = tick / align;
        if (tick < 0 && tick % align != 0) --q;
        return q * align;
    }

    function _loadSwaps(string memory json) private {
        uint256[] memory blocks = vm.parseJsonUintArray(json, ".blocks");
        int256[] memory a0 = vm.parseJsonIntArray(json, ".amount0");
        int256[] memory a1 = vm.parseJsonIntArray(json, ".amount1");
        uint256[] memory prices = vm.parseJsonUintArray(json, ".sqrtPriceX96");
        uint256[] memory liq = vm.parseJsonUintArray(json, ".liquidity");
        for (uint256 i = 0; i < blocks.length; ++i) {
            // Real: amount0 = ETH, amount1 = USDC, negative = paid by the swapper.
            bool ethIn = a0[i] < 0;
            realSwaps.push(
                RealSwap({
                    blockNumber: blocks[i],
                    zeroForOne: !ethIn, // ours: USDC(0) in = zeroForOne
                    amountIn: ethIn ? uint256(-a0[i]) : uint256(-a1[i]),
                    sqrtPriceX96: _invert(uint160(prices[i]))
                })
            );
        }
        realLiquidity = uint128(liq[0]);
    }
}

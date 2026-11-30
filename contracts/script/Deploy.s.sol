// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaHook} from "../src/MaltaHook.sol";
import {MaltaRegistry} from "../src/MaltaRegistry.sol";
import {MaltaRouter} from "../src/MaltaRouter.sol";
import {MaltaVault} from "../src/MaltaVault.sol";
import {IMaltaRegistry} from "../src/interfaces/IMaltaRegistry.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";
import {Script} from "forge-std/Script.sol";

/// @notice Deploys Malta: MaltaHook (mined address), MaltaRegistry, MaltaRouter, and initializes
///         USDC/WETH pools (0.05% and 0.30%) at a given price. Plan 5.1, docs/design/simulation.md.
/// @dev The hook needs the registry address and the registry needs the hook address, so both are
///      computed before either is deployed: the registry by CREATE nonce, the hook by a mined CREATE2 salt.
///      Run: forge script script/Deploy.s.sol --rpc-url $RPC --broadcast  (env: OWNER, SQRT_PRICE_X96)
contract Deploy is Script {
    IPoolManager internal constant MAINNET_POOL_MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    struct Deployment {
        MaltaHook hook;
        MaltaRegistry registry;
        MaltaRouter router;
        PoolKey pool05;
        PoolKey pool30;
    }

    function run() external returns (Deployment memory d) {
        address owner = vm.envAddress("OWNER");
        uint160 sqrtPrice = uint160(vm.envUint("SQRT_PRICE_X96"));
        vm.startBroadcast();
        d = deploy(MAINNET_POOL_MANAGER, IERC20(USDC), WETH, owner, sqrtPrice, msg.sender, CREATE2_FACTORY);
        vm.stopBroadcast();
    }

    /// @param sender Account whose next CREATE deploys the registry.
    /// @param create2Deployer Address that executes `new X{salt: s}` (the CREATE2 factory when
    ///        broadcasting, this contract when called in a test).
    function deploy(
        IPoolManager manager,
        IERC20 usdc,
        address weth,
        address owner,
        uint160 sqrtPriceX96,
        address sender,
        address create2Deployer
    ) public returns (Deployment memory d) {
        uint160 flags = uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);
        address predictedRegistry = vm.computeCreateAddress(sender, vm.getNonce(sender));
        bytes memory hookArgs = abi.encode(manager, predictedRegistry);
        (address hookAddr, bytes32 salt) =
            HookMiner.find(create2Deployer, flags, type(MaltaHook).creationCode, hookArgs);

        d.registry = new MaltaRegistry(
            manager,
            MaltaHook(hookAddr),
            usdc,
            keccak256(type(MaltaVault).creationCode),
            MaltaRegistry.Limits({minBond: 10_000e6, minShadowScore: 0, minShadowDays: 3 days, maxSlashBps: 5000}),
            owner
        );
        require(address(d.registry) == predictedRegistry, "registry address mismatch");

        d.hook = new MaltaHook{salt: salt}(manager, IMaltaRegistry(address(d.registry)));
        require(address(d.hook) == hookAddr, "hook address mismatch");
        d.router = new MaltaRouter();

        (Currency c0, Currency c1) = address(usdc) < weth
            ? (Currency.wrap(address(usdc)), Currency.wrap(weth))
            : (Currency.wrap(weth), Currency.wrap(address(usdc)));
        d.pool05 = PoolKey(c0, c1, 500, 10, IHooks(address(d.hook)));
        d.pool30 = PoolKey(c0, c1, 3000, 60, IHooks(address(d.hook)));
        manager.initialize(d.pool05, sqrtPriceX96);
        manager.initialize(d.pool30, sqrtPriceX96);
    }
}

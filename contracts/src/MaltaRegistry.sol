// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaHook} from "./MaltaHook.sol";
import {MaltaVault} from "./MaltaVault.sol";
import {IMaltaRegistry} from "./interfaces/IMaltaRegistry.sol";
import {RuleBox} from "./libraries/RuleBox.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title MaltaRegistry
/// @notice Managers, bonds, Shadow Score qualification, vault creation, and fee-proof epochs.
/// @dev Design: docs/design/contracts.md (MaltaRegistry, manager state machine), shadow-score.md.
///      Vaults are deployed from bytecode passed in the call and accepted only when its hash equals
///      VAULT_CODE_HASH (the vault is too large to embed in a factory under EIP-170).
///      The admin can change limits only through a 2-day timelock and can never move bonds or vault funds.
contract MaltaRegistry is IMaltaRegistry, Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;

    // ---------- constants ----------

    uint32 public constant EPOCH = 7 days;
    uint32 public constant UNBOND_DELAY = 7 days;
    uint32 public constant LIMITS_DELAY = 2 days;
    uint256 public constant MAX_VAULTS_PER_MANAGER = 4;
    uint256 public constant MAX_QUALIFY_GHOSTS = 4;
    uint16 public constant MAX_PERF_FEE_BPS = 3000;
    uint256 internal constant BPS = 10_000;

    // ---------- types ----------

    enum ManagerState {
        None,
        Shadow,
        Qualified,
        Active,
        Slashed,
        Retired
    }

    struct Limits {
        uint256 minBond; // in bond token units
        int256 minShadowScore; // WAD; 0 = must match holding
        uint32 minShadowDays; // ghost age needed to count, in seconds
        uint16 maxSlashBps; // share of the bond one epoch can take
    }

    struct Manager {
        ManagerState state;
        uint32 unbondAt;
        uint256 bond;
        address[] vaults;
    }

    struct VaultInfo {
        address manager;
        uint16 perfFeeBps;
    }

    struct OpenParams {
        string name;
        string symbol;
        PoolKey[] pools;
        RuleBox.Rules rules;
        int24 tickLower;
        int24 tickUpper;
        uint16 perfFeeBps;
    }

    // ---------- immutables ----------

    IPoolManager public immutable poolManager;
    MaltaHook public immutable hook;
    IERC20 public immutable bondToken;
    bytes32 public immutable VAULT_CODE_HASH;

    // ---------- state ----------

    Limits internal limits;
    Limits internal pendingLimits;
    uint32 public pendingLimitsAt; // 0 = none

    mapping(address => Manager) internal managers;
    mapping(address => VaultInfo) public vaultInfo;
    uint256 public vaultNonce;

    // ---------- events ----------

    event Registered(address indexed manager, string metadataURI);
    event Bonded(address indexed manager, uint256 amount, uint256 total);
    event ManagerStateChanged(address indexed manager, ManagerState from, ManagerState to);
    event Qualified(address indexed manager, int256 medianScore);
    event VaultOpened(address indexed manager, address indexed vault, uint16 perfFeeBps);
    event EpochClosed(address indexed vault, uint256 nav, uint256 holdValue, uint256 feeShares, uint256 slashed);
    event UnbondRequested(address indexed manager, uint32 unbondAt);
    event Unbonded(address indexed manager, uint256 amount);
    event LimitsProposed(Limits limits, uint32 activeAt);
    event LimitsApplied(Limits limits);

    // ---------- errors ----------

    error AlreadyRegistered();
    error NotRegistered();
    error ZeroAmount();
    error InvalidManagerTransition(ManagerState from, ManagerState to);
    error TooManyGhosts();
    error NotGhostOwner(uint256 ghostId);
    error GhostTooYoung(uint256 ghostId);
    error ScoreTooLow(int256 median, int256 minimum);
    error BadVaultCode();
    error PerfFeeTooHigh();
    error BondTokenNotInPair();
    error TooManyVaults();
    error DeployFailed();
    error UnknownVault();
    error EpochNotOver(uint32 endsAt);
    error VaultsStillOpen();
    error UnbondNotReady(uint32 unbondAt);
    error NoPendingLimits();
    error LimitsTimelocked(uint32 activeAt);
    error BadLimits();
    error ZeroAddress();

    constructor(
        IPoolManager poolManager_,
        MaltaHook hook_,
        IERC20 bondToken_,
        bytes32 vaultCodeHash_,
        Limits memory limits_,
        address owner_
    ) Ownable(owner_) {
        if (address(poolManager_) == address(0) || address(hook_) == address(0) || address(bondToken_) == address(0)) {
            revert ZeroAddress();
        }
        _checkLimits(limits_);
        poolManager = poolManager_;
        hook = hook_;
        bondToken = bondToken_;
        VAULT_CODE_HASH = vaultCodeHash_;
        limits = limits_;
    }

    // =====================================================================
    // Managers
    // =====================================================================

    /// @notice Signs the caller up as a manager in the Shadow state.
    function register(string calldata metadataURI) external {
        Manager storage m = managers[msg.sender];
        if (m.state != ManagerState.None) revert AlreadyRegistered();
        _setState(msg.sender, ManagerState.Shadow);
        emit Registered(msg.sender, metadataURI);
    }

    /// @notice Adds to the caller's bond. Tops a Slashed manager back to Qualified once >= minBond.
    function bond(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        Manager storage m = managers[msg.sender];
        if (m.state == ManagerState.None || m.state == ManagerState.Retired) revert NotRegistered();
        uint256 before = bondToken.balanceOf(address(this));
        bondToken.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = bondToken.balanceOf(address(this)) - before;
        m.bond += received;
        emit Bonded(msg.sender, received, m.bond);
        // slither-disable-next-line incorrect-equality (enum comparison)
        if (m.state == ManagerState.Slashed && m.bond >= limits.minBond) {
            _setState(msg.sender, ManagerState.Qualified);
        }
    }

    /// @inheritdoc IMaltaRegistry
    function isManager(address account) external view returns (bool) {
        Manager storage m = managers[account];
        return (m.state == ManagerState.Shadow || m.state == ManagerState.Qualified || m.state == ManagerState.Active)
            && m.bond >= limits.minBond;
    }

    /// @notice Qualifies a Shadow manager when the median score of their ghosts passes.
    /// @param ghostIds Up to MAX_QUALIFY_GHOSTS ghosts owned by `account`, each at least minShadowDays old.
    /// @param startTotals Each ghost's start totals from its GhostCreated event (checked by the hook).
    /// @dev Anyone may call. Simplification vs the design doc: the median is taken across ghosts at
    ///      call time, not across daily snapshots (no daily history is stored on chain).
    function qualify(address account, uint256[] calldata ghostIds, MaltaHook.BucketTotals[][] calldata startTotals)
        external
    {
        Manager storage m = managers[account];
        if (m.state != ManagerState.Shadow) revert InvalidManagerTransition(m.state, ManagerState.Qualified);
        uint256 n = ghostIds.length;
        if (n == 0 || n > MAX_QUALIFY_GHOSTS || startTotals.length != n) revert TooManyGhosts();
        if (m.bond < limits.minBond) revert NotRegistered();

        int256[] memory scores = new int256[](n);
        for (uint256 i = 0; i < n; ++i) {
            MaltaHook.Ghost memory g = hook.getGhost(ghostIds[i]);
            if (g.owner != account) revert NotGhostOwner(ghostIds[i]);
            if (block.timestamp < uint256(g.start) + limits.minShadowDays) revert GhostTooYoung(ghostIds[i]);
            scores[i] = hook.ghostScore(ghostIds[i], startTotals[i]).score;
        }
        int256 median = _median(scores);
        if (median < limits.minShadowScore) revert ScoreTooLow(median, limits.minShadowScore);
        _setState(account, ManagerState.Qualified);
        emit Qualified(account, median);
    }

    /// @notice Deploys a vault for the caller. `creationCode` must be MaltaVault's (hash-checked).
    function openVault(bytes calldata creationCode, OpenParams calldata p)
        external
        nonReentrant
        returns (MaltaVault vault)
    {
        Manager storage m = managers[msg.sender];
        if (m.state != ManagerState.Qualified && m.state != ManagerState.Active) {
            revert InvalidManagerTransition(m.state, ManagerState.Active);
        }
        if (m.bond < limits.minBond) revert NotRegistered();
        if (keccak256(creationCode) != VAULT_CODE_HASH) revert BadVaultCode();
        if (p.perfFeeBps > MAX_PERF_FEE_BPS) revert PerfFeeTooHigh();
        if (m.vaults.length >= MAX_VAULTS_PER_MANAGER) revert TooManyVaults();
        if (p.pools.length == 0) revert BondTokenNotInPair();
        address b = address(bondToken);
        if (Currency.unwrap(p.pools[0].currency0) != b && Currency.unwrap(p.pools[0].currency1) != b) {
            revert BondTokenNotInPair();
        }

        // Init code = hash-checked creation code followed by ABI-encoded constructor args.
        bytes memory initCode = bytes.concat(
            creationCode,
            abi.encode(
                p.name,
                p.symbol,
                poolManager,
                hook,
                p.pools,
                p.rules,
                msg.sender,
                address(this),
                p.tickLower,
                p.tickUpper
            )
        );
        bytes32 salt = keccak256(abi.encode(msg.sender, vaultNonce));
        ++vaultNonce;
        address addr;
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            addr := create2(0, add(initCode, 0x20), mload(initCode), salt)
        }
        if (addr == address(0)) revert DeployFailed();
        vault = MaltaVault(addr);

        vaultInfo[addr] = VaultInfo({manager: msg.sender, perfFeeBps: p.perfFeeBps});
        m.vaults.push(addr);
        if (m.state == ManagerState.Qualified) _setState(msg.sender, ManagerState.Active);
        emit VaultOpened(msg.sender, addr, p.perfFeeBps);
    }

    /// @notice Ends a vault's 7-day epoch. Pays the manager from fees earned if NAV >= hold, or slashes
    ///         the bond toward depositors if NAV < hold. Anyone may call.
    function closeEpoch(MaltaVault vault) external nonReentrant {
        VaultInfo memory info = vaultInfo[address(vault)];
        if (info.manager == address(0)) revert UnknownVault();
        uint32 endsAt = vault.epochStart() + EPOCH;
        if (block.timestamp < endsAt) revert EpochNotOver(endsAt);

        (uint256 nav, uint256 holdValue, uint256 feeShares) = vault.closeEpoch(info.perfFeeBps, info.manager);

        uint256 slashed = 0;
        if (nav < holdValue) {
            Manager storage m = managers[info.manager];
            uint256 owed = _toBondToken(vault, holdValue - nav);
            uint256 cap = m.bond * limits.maxSlashBps / BPS;
            slashed = owed < cap ? owed : cap;
            if (slashed > 0) {
                m.bond -= slashed;
                if (m.bond < limits.minBond && m.state == ManagerState.Active) {
                    _setState(info.manager, ManagerState.Slashed);
                    _retireAll(m.vaults);
                }
                bondToken.safeTransfer(address(vault), slashed);
            }
        }
        vault.startEpoch();
        emit EpochClosed(address(vault), nav, holdValue, feeShares, slashed);
    }

    /// @notice Starts the unbond delay. Every vault of the caller must be Retired.
    function requestUnbond() external {
        Manager storage m = managers[msg.sender];
        if (m.state == ManagerState.None || m.state == ManagerState.Retired) revert NotRegistered();
        for (uint256 i = 0; i < m.vaults.length; ++i) {
            if (MaltaVault(m.vaults[i]).state() != RuleBox.State.Retired) revert VaultsStillOpen();
        }
        _setState(msg.sender, ManagerState.Retired);
        // forge-lint: disable-next-line(unsafe-typecast)
        m.unbondAt = uint32(block.timestamp) + UNBOND_DELAY;
        emit UnbondRequested(msg.sender, m.unbondAt);
    }

    /// @notice Returns the bond after the unbond delay.
    function unbond() external nonReentrant {
        Manager storage m = managers[msg.sender];
        if (m.state != ManagerState.Retired) revert NotRegistered();
        if (block.timestamp < m.unbondAt) revert UnbondNotReady(m.unbondAt);
        uint256 amount = m.bond;
        if (amount == 0) revert ZeroAmount();
        m.bond = 0;
        emit Unbonded(msg.sender, amount);
        bondToken.safeTransfer(msg.sender, amount);
    }

    // =====================================================================
    // Admin (timelocked limits only)
    // =====================================================================

    function proposeLimits(Limits calldata next) external onlyOwner {
        _checkLimits(next);
        pendingLimits = next;
        // forge-lint: disable-next-line(unsafe-typecast)
        pendingLimitsAt = uint32(block.timestamp) + LIMITS_DELAY;
        emit LimitsProposed(next, pendingLimitsAt);
    }

    function applyLimits() external onlyOwner {
        uint32 at = pendingLimitsAt;
        if (at == 0) revert NoPendingLimits();
        if (block.timestamp < at) revert LimitsTimelocked(at);
        limits = pendingLimits;
        pendingLimitsAt = 0;
        emit LimitsApplied(limits);
    }

    // =====================================================================
    // Views
    // =====================================================================

    function getLimits() external view returns (Limits memory) {
        return limits;
    }

    function managerOf(address account)
        external
        view
        returns (ManagerState state, uint256 bondAmount, uint32 unbondAt, address[] memory vaults)
    {
        Manager storage m = managers[account];
        return (m.state, m.bond, m.unbondAt, m.vaults);
    }

    // =====================================================================
    // Internal
    // =====================================================================

    /// @dev The only place manager state changes. Allowed pairs: docs/design/contracts.md.
    // slither-disable-next-line incorrect-equality (enum comparisons in the transition table)
    function _setState(address account, ManagerState to) internal {
        ManagerState from = managers[account].state;
        bool ok = to == ManagerState.Retired
            ? (from != ManagerState.None && from != ManagerState.Retired)
            : from == ManagerState.None
                ? to == ManagerState.Shadow
                : from == ManagerState.Shadow
                    ? to == ManagerState.Qualified
                    : from == ManagerState.Qualified
                        ? to == ManagerState.Active
                        : from == ManagerState.Active
                            ? to == ManagerState.Slashed
                            : from == ManagerState.Slashed ? to == ManagerState.Qualified : false;
        if (!ok) revert InvalidManagerTransition(from, to);
        managers[account].state = to;
        emit ManagerStateChanged(account, from, to);
    }

    function _retireAll(address[] storage vaults) internal {
        for (uint256 i = 0; i < vaults.length; ++i) {
            MaltaVault v = MaltaVault(vaults[i]);
            if (v.state() != RuleBox.State.Retired) v.retire();
        }
    }

    /// @dev Converts a token1-denominated value into bond token units at the vault's TWAP.
    function _toBondToken(MaltaVault vault, uint256 valueInToken1) internal view returns (uint256) {
        if (Currency.unwrap(vault.currency1()) == address(bondToken)) return valueInToken1;
        // slither-disable-next-line unused-return (only the pool index is needed)
        (uint8 p,,,) = vault.position();
        uint160 sqrtP = hook.twapSqrtPriceX96(vault.poolKey(p).toId());
        return FullMath.mulDiv(FullMath.mulDiv(valueInToken1, 1 << 96, sqrtP), 1 << 96, sqrtP);
    }

    function _median(int256[] memory a) internal pure returns (int256) {
        uint256 n = a.length;
        for (uint256 i = 1; i < n; ++i) {
            int256 x = a[i];
            uint256 j = i;
            while (j > 0 && a[j - 1] > x) {
                a[j] = a[j - 1];
                --j;
            }
            a[j] = x;
        }
        return n % 2 == 1 ? a[n / 2] : (a[n / 2 - 1] + a[n / 2]) / 2;
    }

    function _checkLimits(Limits memory lim) internal pure {
        if (lim.minBond == 0 || lim.maxSlashBps == 0 || lim.maxSlashBps > BPS) revert BadLimits();
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {
    IPortal,
    CreateTaxTokenParams,
    Distribution,
    DistributionTarget,
    FeeSlotType,
    FeeConfigVault,
    LauncherDataSchema,
    VaultDataSchema,
    FieldDescriptor,
    FactoryPolicy
} from "./FlapTypes.sol";
import {VeilLauncher, VeilConfig} from "./VeilLauncher.sol";
import {VeilVault} from "./VeilVault.sol";

/// @title VeilLauncherFactory
/// @notice Launcher factory for VeilLauncher, implementing the Flap "lf-v1" surface:
///         newLauncher is Portal-only, factorySpecVersion() returns "lf-v1", and
///         launcherDataSchema() drives the default creation form. Launchers are
///         immutable (no beacon), so upgradeVaultImplementation always reverts;
///         the Guardian check still runs first so only the Guardian can even ask.
///         The paired VeilVaultFactory is fixed at construction: a VeilLauncher can
///         never point its tax revenue at a different vault factory.
contract VeilLauncherFactory {
    address public immutable hub;
    address public immutable guardian;
    address public immutable pairedVaultFactory;

    uint256 public constant MIN_TARGET = 0.1 ether;
    uint256 public constant MAX_TARGET = 10_000 ether;
    uint256 public constant MAX_SALE_DURATION = 30 days;
    uint256 public constant MAX_CLAIM_WINDOW = 90 days;

    event VeilLauncherCreated(address indexed launcher, address indexed creator, bytes32 launchSalt);

    error NotHub(address caller);
    error NotGuardian(address caller);
    error ZeroAddress();
    error InvalidData();
    error TargetOutOfRange(uint256 got);
    error DurationOutOfRange(uint256 got);
    error ImmutableLaunchers();

    constructor(address hub_, address guardian_, address pairedVaultFactory_) {
        if (hub_ == address(0) || guardian_ == address(0) || pairedVaultFactory_ == address(0)) revert ZeroAddress();
        hub = hub_;
        guardian = guardian_;
        pairedVaultFactory = pairedVaultFactory_;
    }

    function factorySpecVersion() external pure returns (string memory) {
        return "lf-v1";
    }

    function newLauncher(address creator, bytes calldata data) external payable returns (address launcher) {
        if (msg.sender != hub) revert NotHub(msg.sender);
        VeilConfig memory c = abi.decode(data, (VeilConfig));
        if (keccak256(abi.encode(c)) != keccak256(data)) revert InvalidData();
        if (c.targetRaise == 0 || c.targetRaise > MAX_TARGET || (c.quoteToken == address(0) && c.targetRaise < MIN_TARGET)) revert TargetOutOfRange(c.targetRaise);
        if (c.saleDuration == 0 || c.saleDuration > MAX_SALE_DURATION) revert DurationOutOfRange(c.saleDuration);
        if (c.claimWindow == 0 || c.claimWindow > MAX_CLAIM_WINDOW) revert DurationOutOfRange(c.claimWindow);

        launcher = address(new VeilLauncher{value: msg.value}(hub, creator, pairedVaultFactory, c));
        emit VeilLauncherCreated(launcher, creator, c.salt);
    }

    function upgradeVaultImplementation(address) external view {
        if (msg.sender != guardian) revert NotGuardian(msg.sender);
        revert ImmutableLaunchers();
    }

    function launcherDataSchema() external pure returns (LauncherDataSchema memory schema) {
        schema.description =
            "VeilVault launch: raise BNB to the target; the whole supply seeds the pool and 90% of tax revenue funds uniform-denomination privacy reward epochs (Merkle eligibility + nullifier, claimed to stealth addresses). 10% of tax is burned. Miss the target and contributions refund.";
        FieldDescriptor[] memory f = new FieldDescriptor[](8);
        f[0] = FieldDescriptor("name", "string", "Token name", 0);
        f[1] = FieldDescriptor("symbol", "string", "Token symbol", 0);
        f[2] = FieldDescriptor("meta", "string", "Metadata CID", 0);
        f[3] = FieldDescriptor("salt", "bytes32", "CREATE2 salt; token address must end in 0x7777", 0);
        f[4] = FieldDescriptor("targetRaise", "uint256", "BNB target; also the pool quote", 18);
        f[5] = FieldDescriptor("saleDuration", "uint256", "Contribution window in seconds", 0);
        f[6] = FieldDescriptor("claimWindow", "uint256", "Reward epoch claim window in seconds", 0);
        f[7] = FieldDescriptor("quoteToken", "address", "Quote token; zero address = native BNB", 0);
        schema.fields = f;
        schema.isArray = false;
    }
}

/// @title VeilVaultFactory
/// @notice Vault factory for VeilVault, implementing the Flap Pool Launch "pl-v1"
///         surface. It only serves launches by VeilLaunchers from the paired
///         launcher factory (checked against the Portal's own record), with the
///         exact fee shape the vault's accounting assumes: native quote, VAULT slot
///         at 9000 bps, whole supply in the pool (no reserve distribution).
///         Vaults are immutable; upgrades revert (Guardian check first).
contract VeilVaultFactory {
    address public immutable hub;
    address public immutable guardian;
    address public immutable launcherFactory;

    uint16 public constant VAULT_SLOT_BPS = 9000;

    event VeilVaultCreated(address indexed vault, address indexed token, address indexed launcher);

    error NotHub(address caller);
    error NotGuardian(address caller);
    error ZeroAddress();
    error UnsupportedLaunchKind(uint8 kind);
    error InvalidVaultData();
    error NotFromLauncherFactory(address launcher);
    error VaultDataLauncherMismatch(address expected, address got);
    error NativeQuoteOnly(address quoteToken);
    error VaultSlotMismatch();
    error UnexpectedDistribution();
    error ImmutableVaults();

    constructor(address hub_, address guardian_, address launcherFactory_) {
        if (hub_ == address(0) || guardian_ == address(0) || launcherFactory_ == address(0)) revert ZeroAddress();
        hub = hub_;
        guardian = guardian_;
        launcherFactory = launcherFactory_;
    }

    function factorySpecVersion() external pure returns (string memory) {
        return "pl-v1";
    }

    function isQuoteTokenSupported(address) external pure returns (bool) {
        return true; // native and ERC20 quote both handled by balance-delta accounting
    }

    function newVault(address token, address creator, uint8 launchKind, bytes calldata launchParams)
        external
        returns (address vault)
    {
        if (msg.sender != hub) revert NotHub(msg.sender);
        if (token == address(0) || creator == address(0)) revert ZeroAddress();
        if (launchKind != 0) revert UnsupportedLaunchKind(launchKind);

        (CreateTaxTokenParams memory p, Distribution memory d) =
            abi.decode(launchParams, (CreateTaxTokenParams, Distribution));

        if (d.target != DistributionTarget.NONE || d.amount != 0) revert UnexpectedDistribution();
        if (p.poolToken != p.totalSupply) revert UnexpectedDistribution();

        // Exactly one VAULT slot, naming this factory, at the expected bps.
        bytes memory vaultData;
        uint256 vaultSlots;
        for (uint256 i = 0; i < p.feeConfigs.length; ++i) {
            if (p.feeConfigs[i].feeType != FeeSlotType.VAULT) continue;
            ++vaultSlots;
            FeeConfigVault memory v = abi.decode(p.feeConfigs[i].configData, (FeeConfigVault));
            if (v.vaultFactory != address(this) || p.feeConfigs[i].bps != VAULT_SLOT_BPS) revert VaultSlotMismatch();
            vaultData = v.vaultData;
        }
        if (vaultSlots != 1) revert VaultSlotMismatch();

        // The launch caller must be a VeilLauncher recorded by the Portal.
        if (IPortal(hub).getLauncher(creator).launcherFactory != launcherFactory) {
            revert NotFromLauncherFactory(creator);
        }

        if (vaultData.length != 128) revert InvalidVaultData();
        (address namedLauncher, address operator, uint256 claimWindow, address quoteToken) =
            abi.decode(vaultData, (address, address, uint256, address));
        if (quoteToken != p.quoteToken) revert InvalidVaultData();
        if (namedLauncher != creator) revert VaultDataLauncherMismatch(creator, namedLauncher);
        if (operator == address(0) || claimWindow == 0 || claimWindow > 90 days) revert InvalidVaultData();

        vault = address(new VeilVault{salt: bytes32(uint256(uint160(token)))}(
            token, quoteToken, creator, operator, guardian, claimWindow
        ));
        emit VeilVaultCreated(vault, token, creator);
    }

    function upgradeVaultImplementation(address) external view {
        if (msg.sender != guardian) revert NotGuardian(msg.sender);
        revert ImmutableVaults();
    }

    function vaultDataSchema() external pure returns (VaultDataSchema memory schema) {
        schema.description =
            "VeilVault: quote-token tax revenue funds uniform-denomination privacy reward epochs. Set by the paired VeilLauncher, not by hand.";
        FieldDescriptor[] memory f = new FieldDescriptor[](4);
        f[0] = FieldDescriptor("launcher", "address", "The VeilLauncher that is launching", 0);
        f[1] = FieldDescriptor("operator", "address", "Epoch operator (publishes Merkle roots)", 0);
        f[2] = FieldDescriptor("claimWindow", "uint256", "Epoch claim window in seconds", 0);
        f[3] = FieldDescriptor("quoteToken", "address", "Quote token; zero = native BNB", 0);
        schema.fields = f;
        schema.isArray = false;
    }

    function tokenCreationPolicies() external pure returns (FactoryPolicy[] memory policies) {
        policies = new FactoryPolicy[](2);
        policies[0] = FactoryPolicy({
            target: "quoteToken",
            operator: "in",
            value: abi.encode(address(0)),
            description: "Native BNB or an enabled ERC20 quote."
        });
        policies[1] = FactoryPolicy({
            target: "vaultSlotBps",
            operator: "eq",
            value: abi.encode(uint256(VAULT_SLOT_BPS)),
            description: "The VAULT slot must take exactly 90% of tax revenue."
        });
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {
    IPortal, CreateTaxTokenParams, Distribution, DistributionTarget, FeeSlotType,
    FeeConfigVault, LauncherDataSchema, VaultDataSchema, FieldDescriptor, FactoryPolicy,
    GraduationFloorParams, GraduationFloorResult
} from "./FlapTypes.sol";
import {VeilLauncher, VeilConfig} from "./VeilLauncher.sol";
import {VeilVault} from "./VeilVault.sol";
import {VeilBeacon, VeilBeaconProxy} from "./VeilBeacon.sol";

/// @title VeilLauncherFactory (lf-v1)
/// @notice Beacon-proxy launchers, Guardian-only upgrade, creation-floor and
///         quote-pair precheck at creation time (a launcher that can never
///         launch is rejected up front, not after a 30-day raise), official
///         schema field types, quoteCreationFee auto-fill.
contract VeilLauncherFactory {
    address public immutable hub;
    // BUG-HUNT-9: guardian was immutable, so vault-level rotation could
    // never rotate the beacon upgrade authority (PAID Network: old key
    // stayed admin). Two-step rotation with expiry, like the vault.
    address public guardian;
    address public pendingGuardian;
    uint256 public pendingGuardianExpiry;
    address public immutable pairedVaultFactory;
    VeilBeacon public immutable beacon;

    uint256 public constant MAX_TARGET = 10_000 ether;
    uint16 public constant MAX_SALE_DAYS = 30;
    uint16 public constant MAX_CLAIM_DAYS = 90;

    event VeilLauncherCreated(address indexed launcher, address indexed creator, bytes32 launchSalt);

    error NotHub(address caller);
    error NotGuardian(address caller);
    error ZeroAddress();
    error InvalidData();
    error TargetOutOfRange(uint256 got);
    error DurationOutOfRange(uint256 got);
    error QuotePairNotEnabled(address quoteToken);
    error BelowCreationFloor(uint256 quoteUsdWad, uint256 createFloorUsdWad);

    constructor(address hub_, address guardian_, address pairedVaultFactory_) {
        // BUG-HUNT-15A: guardian in the precompile range (<0x100) can
        // never call upgrade/rotate -- the beacon upgrade authority
        // would be bricked at deployment with no recovery path.
        if (hub_ < address(0x100) || guardian_ < address(0x100) || pairedVaultFactory_ < address(0x100)) revert ZeroAddress();
        if (guardian_ == hub_ || guardian_ == pairedVaultFactory_ || guardian_ == address(this) || hub_ == pairedVaultFactory_) revert ZeroAddress();
        hub = hub_;
        guardian = guardian_;
        pairedVaultFactory = pairedVaultFactory_;
        beacon = new VeilBeacon(address(new VeilLauncher()), address(this), keccak256("VeilLauncher"));
    }

    function factorySpecVersion() external pure returns (string memory) { return "lf-v1"; }

    /// @notice Flap auto-fills msg.value from this: the salt-lock fee.
    function quoteCreationFee() external view returns (uint256) {
        return IPortal(hub).SALT_LOCK_FEE();
    }

    function newLauncher(address creator, bytes calldata data) external payable returns (address launcher) {
        if (msg.sender != hub) revert NotHub(msg.sender);
        // BUG-HUNT-17A: bounded config payload (max strings encode to
        // ~1.4KB); reject oversized calldata before abi.decode copies it.
        if (data.length > 4096) revert InvalidData();
        VeilConfig memory c = abi.decode(data, (VeilConfig));
        // Note: no re-encode equality check; off-chain encoders may add a tuple offset.
        if (c.targetRaise == 0 || c.targetRaise > MAX_TARGET) revert TargetOutOfRange(c.targetRaise);
        if (c.saleDays == 0 || c.saleDays > MAX_SALE_DAYS) revert DurationOutOfRange(c.saleDays);
        if (c.claimDays < 7 || c.claimDays > MAX_CLAIM_DAYS) revert DurationOutOfRange(c.claimDays); // BUG-HUNT-9 floor
        // BUG-HUNT-7: operator as quote token / either factory can never open
        // epochs; reject at creation, not at launch after the raise.
        // BUG-HUNT-12A: same for either beacon (a beacon cannot call
        // openEpoch; epochs would be dead until guardian rotates operator).
        address pairedBeacon = address(VeilVaultFactory(pairedVaultFactory).beacon());
        if (
            c.operator < address(0x100) || creator < address(0x100) // 15A precompile roles
                || c.operator == address(0) || c.operator == creator || c.operator == guardian || creator == guardian
                || c.operator == address(this) || c.operator == pairedVaultFactory
                || c.operator == address(beacon) || c.operator == pairedBeacon
                // FINAL-A: creator as hub/factory/beacon has a dead
                // cancel authority and a nonsensical extension creator;
                // no legit creator (EOA or smart wallet) is one of these.
                || creator == hub || creator == address(this)
                || creator == pairedVaultFactory || creator == address(beacon)
                || creator == pairedBeacon
                || (c.quoteToken != address(0) && c.operator == c.quoteToken)
                // C1 (VERIFY, v18): quote as guardian/creator/hub/either
                // factory/either beacon can never launch (vault init
                // rejects guardian == quote); reject before the raise.
                || (c.quoteToken != address(0) && (
                    c.quoteToken == guardian || c.quoteToken == creator
                    || c.quoteToken == hub || c.quoteToken == address(this)
                    || c.quoteToken == pairedVaultFactory
                    || c.quoteToken == address(beacon)
                    || c.quoteToken == pairedBeacon))
        ) revert InvalidData();
        _precheck(c);
        bytes memory init = abi.encodeCall(VeilLauncher.initialize, (hub, creator, guardian, pairedVaultFactory, c));
        launcher = address(new VeilBeaconProxy{value: msg.value, salt: keccak256(abi.encode(creator, c.saltHex))}(address(beacon), init));
        emit VeilLauncherCreated(launcher, creator, VeilLauncher(payable(launcher)).launchSalt());
    }

    /// @dev Creation-floor + quote-pair precheck against the live Portal.
    ///      poolQuote is half the raise (the other half is the contributor buy).
    function _precheck(VeilConfig memory c) internal view {
        (bool enabled, uint256 priceUsd) = IPortal(hub).launchQuoteConfig(0, c.quoteToken);
        if (!enabled || priceUsd == 0) revert QuotePairNotEnabled(c.quoteToken);
        GraduationFloorResult memory r = IPortal(hub).graduationFloorV2(GraduationFloorParams({
            quoteToken: c.quoteToken,
            quotePriceUsd: priceUsd,
            poolQuote: c.targetRaise / 2,
            poolToken: 1_000_000 ether,
            totalSupply: 1_000_000 ether,
            vaultFactory: pairedVaultFactory
        }));
        if (!r.meetsCreateFloor) revert BelowCreationFloor(r.quoteUsdWad, r.createFloorUsdWad);
    }

    event GuardianRotationProposed(address indexed currentGuardian, address indexed pendingGuardian);
    event GuardianRotated(address indexed oldGuardian, address indexed newGuardian);
    event GuardianRotationCancelled(address indexed currentGuardian, address indexed pendingGuardian);

    function rotateGuardian(address newGuardian) external {
        if (msg.sender != guardian) revert NotGuardian(msg.sender);
        if (
            newGuardian < address(0x100) // 15A: pending guardian there can never accept
                || newGuardian == address(0) || newGuardian == guardian || newGuardian == hub
                || newGuardian == pairedVaultFactory || newGuardian == address(this)
                || newGuardian == address(beacon)
                // DEEP D1: paired vault beacon can never accept either.
                || newGuardian == address(VeilVaultFactory(pairedVaultFactory).beacon())
        ) revert InvalidData();
        pendingGuardian = newGuardian;
        pendingGuardianExpiry = block.timestamp + 7 days;
        emit GuardianRotationProposed(guardian, newGuardian);
    }

    function cancelGuardianRotation() external {
        if (msg.sender != guardian) revert NotGuardian(msg.sender);
        if (pendingGuardian == address(0)) revert InvalidData();
        emit GuardianRotationCancelled(guardian, pendingGuardian);
        pendingGuardian = address(0);
        pendingGuardianExpiry = 0;
    }

    function acceptGuardian() external {
        if (msg.sender != pendingGuardian || pendingGuardian == address(0)) revert NotGuardian(msg.sender);
        if (pendingGuardian < address(0x100) || pendingGuardian == hub
            || pendingGuardian == pairedVaultFactory || pendingGuardian == address(this)
            || pendingGuardian == address(beacon)
            || pendingGuardian == address(VeilVaultFactory(pairedVaultFactory).beacon())
        ) revert InvalidData(); // 15A/DEEP-D1 recheck
        if (block.timestamp > pendingGuardianExpiry) revert InvalidData();
        emit GuardianRotated(guardian, pendingGuardian);
        guardian = pendingGuardian;
        pendingGuardian = address(0);
        pendingGuardianExpiry = 0;
    }

    /// @notice Official ILauncherFactory upgrade entry point. Flap names it
    ///         upgradeVaultImplementation on BOTH factories; on this factory
    ///         it upgrades the LAUNCHER beacon, on VeilVaultFactory the
    ///         VAULT beacon. The two are told apart by the factory address
    ///         being called, and each beacon additionally pins the
    ///         implementation kind (veilKind), so feeding a vault
    ///         implementation here reverts instead of bricking launchers.
    function upgradeVaultImplementation(address newImplementation) external {
        _upgradeLauncherImplementation(newImplementation);
    }

    /// @notice Alias kept for existing tooling/tests; identical Guardian-only
    ///         path as upgradeVaultImplementation above.
    function upgradeLauncherImplementation(address newImplementation) external {
        _upgradeLauncherImplementation(newImplementation);
    }

    function _upgradeLauncherImplementation(address newImplementation) internal {
        if (msg.sender != guardian) revert NotGuardian(msg.sender);
        beacon.upgradeTo(newImplementation);
    }

    function launcherDataSchema() external pure returns (LauncherDataSchema memory schema) {
        schema.description =
            "VeilVault launch: raise to target; half seeds the pool, half buys in the launch tx for pro-rata contributor claims (no vesting: claimable immediately, roughly 45% of supply at the opening price in the demo; the creator may also contribute, there is no per-contributor cap, and contributors cannot withdraw before launch/cancel/deadline -- creator/guardian may cancel any time before launch). 90% of tax (10%/10%, 30 days) funds uniform-denomination privacy reward epochs, 10% burned. Missed target or cancellation refunds in full. Creation fee is the non-refundable salt-lock fee. Target must clear the Flap creation floor (pool half).";
        FieldDescriptor[] memory f = new FieldDescriptor[](9);
        f[0] = FieldDescriptor("name", "string", "Token name (max 128 bytes)", 0);
        f[1] = FieldDescriptor("symbol", "string", "Token symbol (max 64 bytes)", 0);
        f[2] = FieldDescriptor("meta", "metadata", "Logo and token details (metadata JSON CID, max 512 bytes)", 0);
        f[3] = FieldDescriptor("saltHex", "string", "CREATE2 salt hex (token address must end in 0x7777); single-use per creator, generate a fresh one per launch", 0);
        // Official amount:BNB semantics: decimals = 18, entering 5 in the
        // form yields 5e18. targetRaise is denominated in the quote token's
        // smallest units, so for native BNB or an 18-decimal ERC20 quote the
        // form value is whole coins. A non-18-decimal ERC20 quote cannot be
        // entered correctly through this form: use a custom creation page or
        // a direct contract call with targetRaise in that token's smallest
        // units.
        f[4] = FieldDescriptor("targetRaise", "amount:BNB", "Raise target in quote smallest units; form scales by 18 decimals (enter 5 to get 5e18), so native BNB / 18-decimal ERC20 quote = whole coins. Non-18-decimal ERC20 quote: use a custom creation page or direct contract call. Half pools, half contributor buy", 18);
        f[5] = FieldDescriptor("saleDays", "select:uint16:1,7,14,30", "Contribution window (days)", 0);
        f[6] = FieldDescriptor("claimDays", "select:uint16:7,14,30,90", "Reward epoch claim window (days, min 7)", 0);
        f[7] = FieldDescriptor("quoteToken", "address", "Quote token; zero address = native BNB", 0);
        f[8] = FieldDescriptor("operator", "address", "Epoch operator (must differ from creator/guardian/quote and from the predicted tax-token address)", 0);
        schema.fields = f;
        schema.isArray = false;
    }
}

/// @title VeilVaultFactory (pl-v1)
/// @notice Beacon-proxy vaults, Guardian-only upgrade; only serves launches by
///         VeilLaunchers from the paired factory with the exact fee shape.
contract VeilVaultFactory {
    address public immutable hub;
    address public guardian;
    address public pendingGuardian;
    uint256 public pendingGuardianExpiry;
    address public immutable launcherFactory;
    VeilBeacon public immutable beacon;

    uint16 public constant VAULT_SLOT_BPS = 9000;

    event VeilVaultCreated(address indexed vault, address indexed token, address indexed launcher);

    error NotHub(address caller);
    error NotGuardian(address caller);
    error ZeroAddress();
    error UnsupportedLaunchKind(uint8 kind);
    error InvalidVaultData();
    error NotFromLauncherFactory(address launcher);
    error VaultDataLauncherMismatch(address expected, address got);
    error VaultSlotMismatch();
    error UnexpectedDistribution();

    constructor(address hub_, address guardian_, address launcherFactory_) {
        if (hub_ < address(0x100) || guardian_ < address(0x100) || launcherFactory_ < address(0x100)) revert ZeroAddress(); // 15A, see above
        if (guardian_ == hub_ || guardian_ == launcherFactory_ || guardian_ == address(this) || hub_ == launcherFactory_) revert ZeroAddress();
        hub = hub_;
        guardian = guardian_;
        launcherFactory = launcherFactory_;
        beacon = new VeilBeacon(address(new VeilVault()), address(this), keccak256("VeilVault"));
    }

    function factorySpecVersion() external pure returns (string memory) { return "pl-v1"; }

    function isQuoteTokenSupported(address quoteToken) external view returns (bool) {
        (bool enabled,) = IPortal(hub).launchQuoteConfig(0, quoteToken);
        return enabled;
    }

    function newVault(address token, address creator, uint8 launchKind, bytes calldata launchParams)
        external
        returns (address vault)
    {
        if (msg.sender != hub) revert NotHub(msg.sender);
        if (token < address(0x100) || creator < address(0x100)) revert ZeroAddress(); // 15A
        if (launchKind != 0) revert UnsupportedLaunchKind(launchKind);
        (CreateTaxTokenParams memory p, Distribution memory d) =
            abi.decode(launchParams, (CreateTaxTokenParams, Distribution));
        if (d.target != DistributionTarget.NONE || d.amount != 0) revert UnexpectedDistribution();
        if (p.poolToken != p.totalSupply) revert UnexpectedDistribution();
        if (p.poolQuote == 0 || p.creatorBuyQuote == 0) revert UnexpectedDistribution(); // contributor buy required
        // BUG-HUNT-17A: bound the fee-config scan (legit launches carry
        // 2 slots); an unbounded array is hub-supplied loop gas.
        if (p.feeConfigs.length > 16) revert VaultSlotMismatch();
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
        if (IPortal(hub).getLauncher(creator).launcherFactory != launcherFactory) {
            revert NotFromLauncherFactory(creator);
        }
        if (vaultData.length != 128) revert InvalidVaultData();
        // vaultData layout mirrors vaultDataSchema(): claimDays is a uint16
        // day count (official select:uint16 type), expanded to seconds here.
        // The pre-v9 layout carried claimWindow seconds as uint256; such a
        // word (>65535) now fails the uint16 decode check and reverts.
        (address namedLauncher, address operator, uint16 claimDays, address quoteToken) =
            abi.decode(vaultData, (address, address, uint16, address));
        if (quoteToken != p.quoteToken) revert InvalidVaultData();
        if (namedLauncher != creator) revert VaultDataLauncherMismatch(creator, namedLauncher);
        // Form offers select 7/14/30/90; direct callers may use any whole
        // day count in [7, 90] (same superset pattern as saleDays).
        if (operator < address(0x100) || operator == address(0) || operator == guardian || operator == creator || claimDays < 7 || claimDays > 90) revert InvalidVaultData(); // 15A
        // FINAL-A defence in depth (unreachable via the paired
        // launcher, whose config validation already excludes these):
        // an operator that is hub/factory/beacon/token can never open
        // an epoch.
        if (operator == hub || operator == address(this) || operator == launcherFactory
            || operator == address(beacon) || operator == token) revert InvalidVaultData();
        // C1 (VERIFY, v18): quote as guardian/launcher(creator)/hub/
        // either factory/beacon/token/operator is rejected by vault
        // initialize; surface it here before proxy creation too.
        if (quoteToken != address(0) && (quoteToken == guardian || quoteToken == creator
            || quoteToken == hub || quoteToken == address(this)
            || quoteToken == launcherFactory || quoteToken == address(beacon)
            || quoteToken == token || quoteToken == operator)) revert InvalidVaultData();
        uint256 claimWindow = uint256(claimDays) * 1 days;
        bytes memory init = abi.encodeCall(VeilVault.initialize, (token, quoteToken, creator, operator, guardian, claimWindow));
        vault = address(new VeilBeaconProxy{salt: bytes32(uint256(uint160(token)))}(address(beacon), init));
        emit VeilVaultCreated(vault, token, creator);
    }

    event GuardianRotationProposed(address indexed currentGuardian, address indexed pendingGuardian);
    event GuardianRotated(address indexed oldGuardian, address indexed newGuardian);
    event GuardianRotationCancelled(address indexed currentGuardian, address indexed pendingGuardian);

    function rotateGuardian(address newGuardian) external {
        if (msg.sender != guardian) revert NotGuardian(msg.sender);
        if (
            newGuardian < address(0x100) // 15A: pending guardian there can never accept
                || newGuardian == address(0) || newGuardian == guardian || newGuardian == hub
                || newGuardian == launcherFactory || newGuardian == address(this)
                || newGuardian == address(beacon)
                // DEEP D1: paired launcher beacon can never accept either.
                || newGuardian == address(VeilLauncherFactory(launcherFactory).beacon())
        ) revert InvalidVaultData();
        pendingGuardian = newGuardian;
        pendingGuardianExpiry = block.timestamp + 7 days;
        emit GuardianRotationProposed(guardian, newGuardian);
    }

    function cancelGuardianRotation() external {
        if (msg.sender != guardian) revert NotGuardian(msg.sender);
        if (pendingGuardian == address(0)) revert InvalidVaultData();
        emit GuardianRotationCancelled(guardian, pendingGuardian);
        pendingGuardian = address(0);
        pendingGuardianExpiry = 0;
    }

    function acceptGuardian() external {
        if (msg.sender != pendingGuardian || pendingGuardian == address(0)) revert NotGuardian(msg.sender);
        if (pendingGuardian < address(0x100) || pendingGuardian == hub
            || pendingGuardian == launcherFactory || pendingGuardian == address(this)
            || pendingGuardian == address(beacon)
            || pendingGuardian == address(VeilLauncherFactory(launcherFactory).beacon())
        ) revert InvalidVaultData(); // 15A/DEEP-D1 recheck
        if (block.timestamp > pendingGuardianExpiry) revert InvalidVaultData();
        emit GuardianRotated(guardian, pendingGuardian);
        guardian = pendingGuardian;
        pendingGuardian = address(0);
        pendingGuardianExpiry = 0;
    }

    /// @notice Official IDirectLaunchVaultFactory upgrade entry point;
    ///         upgrades the VAULT beacon. The paired VeilLauncherFactory
    ///         exposes the same function name for its launcher beacon:
    ///         callers must distinguish by factory address, and each beacon
    ///         pins its implementation kind, so a cross-fed implementation
    ///         reverts.
    function upgradeVaultImplementation(address newImplementation) external {
        if (msg.sender != guardian) revert NotGuardian(msg.sender);
        beacon.upgradeTo(newImplementation);
    }

    function vaultDataSchema() external pure returns (VaultDataSchema memory schema) {
        schema.description =
            "VeilVault: quote-token tax revenue funds uniform-denomination privacy reward epochs. Set by the paired VeilLauncher, not by hand.";
        FieldDescriptor[] memory f = new FieldDescriptor[](4);
        f[0] = FieldDescriptor("launcher", "address", "The VeilLauncher that is launching", 0);
        f[1] = FieldDescriptor("operator", "address", "Epoch operator (publishes Merkle roots, differs from creator)", 0);
        f[2] = FieldDescriptor("claimDays", "select:uint16:7,14,30,90", "Epoch claim window (days, min 7); expanded to seconds by the factory", 0);
        f[3] = FieldDescriptor("quoteToken", "address", "Quote token; zero = native BNB", 0);
        schema.fields = f;
        schema.isArray = false;
    }

    function tokenCreationPolicies() external pure returns (FactoryPolicy[] memory policies) {
        // No static quoteToken policy: supported quotes are native BNB plus
        // whichever ERC20 quotes the Portal has enabled, a live set that
        // cannot be enumerated here. Listing only address(0) (the pre-v9
        // policy) contradicted ERC20 support and could make a policy-driven
        // creation form reject valid ERC20 quotes. Quote support is checked
        // live instead: isQuoteTokenSupported() here and the launcher
        // factory's creation-floor/quote-pair precheck.
        policies = new FactoryPolicy[](1);
        policies[0] = FactoryPolicy({
            target: "vaultSlotBps",
            operator: "eq",
            value: abi.encode(uint256(VAULT_SLOT_BPS)),
            description: "The VAULT slot must take exactly 90% of tax revenue."
        });
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Minimal upgradeable beacon + immutable-beacon proxy (self-written;
///         beacon address is an immutable, not an ERC-1967 slot).
///         Shape follows the Flap Pool Launch audit checklist: deterministic
///         beacon-proxy deployment, Guardian-only upgrade path through the
///         factory, initialize-once implementations with initializers disabled
///         on the implementation itself. This is a self-written shape
///         alignment only: no official Flap base class (LauncherFactoryBase,
///         LauncherBase, DirectLaunchVaultFactoryBase, DirectLaunchVaultBase)
///         is inherited anywhere in this project, and nothing here claims
///         Flap mainnet enable eligibility, which per Flap's docs requires
///         inheriting LauncherFactoryBase plus Flap audit/enable. This file
///         does not import upstream code.
interface IVeilKind { function veilKind() external pure returns (bytes32); }
interface IVeilInitialized { function initialized() external view returns (bool); }
interface IVeilProxyBeacon { function beacon() external view returns (address); }
interface IVeilLayout { function veilStorageLayout() external pure returns (bytes32); }

contract VeilBeacon {
    address public implementation;
    address public immutable owner; // the factory; guardian acts through it
    bytes32 public immutable expectedKind;
    bytes32 public immutable expectedLayout;

    event Upgraded(address indexed implementation);

    error NotOwner();
    error ZeroAddress();
    error NotContract();
    error KindMismatch();
    error ImplNotDisabled();
    error ImplIsProxy();
    error LayoutMismatch();

    constructor(address implementation_, address owner_, bytes32 expectedKind_) {
        // BUG-HUNT-15A: owner in the precompile range can never call
        // upgradeTo; the beacon would be frozen at deployment.
        if (implementation_ == address(0) || owner_ < address(0x100)) revert ZeroAddress();
        if (implementation_.code.length == 0) revert NotContract();
        // Cross-kind upgrade (vault impl into launcher beacon or vice versa)
        // reinterprets proxy storage and can open an initialize takeover
        // window; the beacon pins the implementation kind forever.
        if (IVeilKind(implementation_).veilKind() != expectedKind_) revert KindMismatch();
        // FINAL-A: the constructor applied none of upgradeTo's
        // proxy/owner checks. A beacon born pointing at another
        // beacon's proxy forwards kind/layout/initialized, and the
        // inner beacon's owner could then upgrade this fleet bypassing
        // this beacon's owner and layout pin. Owner == implementation
        // or == this beacon (CREATE2-predictable) freezes upgrades.
        if (implementation_ == address(this) || implementation_ == owner_
            || owner_ == address(this)) revert ImplIsProxy();
        try IVeilProxyBeacon(implementation_).beacon() returns (address b) {
            if (b != address(0)) revert ImplIsProxy();
        } catch {}
        _requireDisabledImpl(implementation_);
        implementation = implementation_;
        owner = owner_;
        expectedKind = expectedKind_;
        // BUG-HUNT-13C: pin the first implementation's storage-layout
        // fingerprint; upgrades must match it (see VeilVault).
        expectedLayout = _layoutOf(implementation_);
        emit Upgraded(implementation_);
    }

    function upgradeTo(address newImplementation) external {
        if (msg.sender != owner) revert NotOwner();
        if (newImplementation == address(0)) revert ZeroAddress();
        // Delegatecall to a codeless address succeeds silently: every proxy
        // call would no-op (claims "succeed" unpaid). Refuse it.
        if (newImplementation.code.length == 0) revert NotContract();
        if (IVeilKind(newImplementation).veilKind() != expectedKind) revert KindMismatch();
        // BUG-HUNT-9: veilKind is forgeable and a live proxy forwards it,
        // so pasting a proxy address as the new implementation passed
        // every check and would delegatecall the fleet into recursion.
        // Reject beacon/owner/self and anything exposing beacon()
        // (a proxy), and require the implementation body itself to have
        // initializers disabled (Wormhole/Parity uninitialized-impl).
        if (newImplementation == address(this) || newImplementation == owner) revert ImplIsProxy();
        try IVeilProxyBeacon(newImplementation).beacon() returns (address b) {
            if (b != address(0)) revert ImplIsProxy();
        } catch {}
        _requireDisabledImpl(newImplementation);
        if (_layoutOf(newImplementation) != expectedLayout) revert LayoutMismatch();
        implementation = newImplementation;
        emit Upgraded(newImplementation);
    }

    function _layoutOf(address impl) internal pure returns (bytes32) {
        try IVeilLayout(impl).veilStorageLayout() returns (bytes32 layout) {
            if (layout == bytes32(0)) revert LayoutMismatch();
            return layout;
        } catch {
            revert LayoutMismatch();
        }
    }

    function _requireDisabledImpl(address impl) internal view {
        try IVeilInitialized(impl).initialized() returns (bool done) {
            if (!done) revert ImplNotDisabled();
        } catch {
            revert ImplNotDisabled();
        }
    }
}

contract VeilBeaconProxy {
    address public immutable beacon;

    error EmptyInitData();
    error InitNotApplied();
    error ImplMissing();

    constructor(address beacon_, bytes memory initData) payable {
        beacon = beacon_;
        // BUG-HUNT-9: an uninitialized proxy is an initialize-takeover
        // window (Parity). Init is mandatory and verified in proxy
        // storage, not merely "delegatecall did not revert".
        if (initData.length == 0) revert EmptyInitData();
        address impl = VeilBeacon(beacon_).implementation();
        if (impl.code.length == 0) revert ImplMissing();
        (bool ok, bytes memory ret) = impl.delegatecall(initData);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        (bool ok2, bytes memory ret2) =
            impl.delegatecall(abi.encodeWithSelector(IVeilInitialized.initialized.selector));
        if (!ok2 || ret2.length < 32 || !abi.decode(ret2, (bool))) revert InitNotApplied();
    }

    fallback() external payable {
        address impl = VeilBeacon(beacon).implementation();
        // Delegatecall to a vanished implementation silently succeeds
        // (claims "paid" unpaid); refuse instead.
        if (impl.code.length == 0) revert ImplMissing();
        assembly {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), impl, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch ok
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }

    receive() external payable {
        address impl = VeilBeacon(beacon).implementation();
        if (impl.code.length == 0) revert ImplMissing();
        assembly {
            let ok := delegatecall(gas(), impl, 0, 0, 0, 0)
            if iszero(ok) { revert(0, 0) }
        }
    }
}

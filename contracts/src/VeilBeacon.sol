// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Minimal upgradeable beacon + ERC1967 beacon proxy (self-written).
///         Shape follows the Flap Pool Launch audit checklist: deterministic
///         beacon-proxy deployment, Guardian-only upgrade path through the
///         factory, initialize-once implementations with initializers disabled
///         on the implementation itself. Official base-class inheritance is
///         merged on PC against the official src/flap files (see
///         LEARN-COMPLETE.md E1); this file does not import upstream code.
interface IVeilKind { function veilKind() external pure returns (bytes32); }

contract VeilBeacon {
    address public implementation;
    address public immutable owner; // the factory; guardian acts through it
    bytes32 public immutable expectedKind;

    event Upgraded(address indexed implementation);

    error NotOwner();
    error ZeroAddress();
    error NotContract();
    error KindMismatch();

    constructor(address implementation_, address owner_, bytes32 expectedKind_) {
        if (implementation_ == address(0) || owner_ == address(0)) revert ZeroAddress();
        if (implementation_.code.length == 0) revert NotContract();
        // Cross-kind upgrade (vault impl into launcher beacon or vice versa)
        // reinterprets proxy storage and can open an initialize takeover
        // window; the beacon pins the implementation kind forever.
        if (IVeilKind(implementation_).veilKind() != expectedKind_) revert KindMismatch();
        implementation = implementation_;
        owner = owner_;
        expectedKind = expectedKind_;
        emit Upgraded(implementation_);
    }

    function upgradeTo(address newImplementation) external {
        if (msg.sender != owner) revert NotOwner();
        if (newImplementation == address(0)) revert ZeroAddress();
        // Delegatecall to a codeless address succeeds silently: every proxy
        // call would no-op (claims "succeed" unpaid). Refuse it.
        if (newImplementation.code.length == 0) revert NotContract();
        if (IVeilKind(newImplementation).veilKind() != expectedKind) revert KindMismatch();
        implementation = newImplementation;
        emit Upgraded(newImplementation);
    }
}

contract VeilBeaconProxy {
    address public immutable beacon;

    constructor(address beacon_, bytes memory initData) payable {
        beacon = beacon_;
        if (initData.length > 0) {
            address impl = VeilBeacon(beacon_).implementation();
            (bool ok, bytes memory ret) = impl.delegatecall(initData);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    fallback() external payable {
        address impl = VeilBeacon(beacon).implementation();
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
        assembly {
            let ok := delegatecall(gas(), impl, 0, 0, 0, 0)
            if iszero(ok) { revert(0, 0) }
        }
    }
}

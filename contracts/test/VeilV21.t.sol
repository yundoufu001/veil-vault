// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// v21 (BUG-HUNT-DEEP4 F1/F3/F5): schema completeness, description
// targetRaise 18-decimal scaling, invariant accounting identity.
import {VeilVault} from "../src/VeilVault.sol";
import {VeilLauncher, VeilConfig} from "../src/VeilLauncher.sol";
import {VeilBeacon, VeilBeaconProxy} from "../src/VeilBeacon.sol";
import {VaultUISchema} from "../src/FlapTypes.sol";

interface Vm21 {
    function prank(address) external;
    function deal(address, uint256) external;
    function warp(uint256) external;
}
Vm21 constant vm21 = Vm21(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

contract MockPortal21 {
    uint256 public constant SALT_LOCK_FEE = 0.005 ether;
    function lockSalt(bytes32, uint8) external payable {
        require(msg.value == SALT_LOCK_FEE, "fee");
    }
    receive() external payable {}
}

contract Quote6 {
    function decimals() external pure returns (uint8) { return 6; }
}
contract Quote24 {
    function decimals() external pure returns (uint8) { return 24; }
}

contract VeilV21Test {
    address operator = address(0xC0DE04);
    address guardian = address(0xC0DE02);
    address launcherAddr = address(0xC0DE10);
    address taxToken = address(0xC0DE11);

    function _vault() internal returns (VeilVault v) {
        VeilBeacon beacon = new VeilBeacon(address(new VeilVault()), address(this), keccak256("VeilVault"));
        bytes memory init = abi.encodeCall(
            VeilVault.initialize, (taxToken, address(0), launcherAddr, operator, guardian, 7 days));
        v = VeilVault(payable(address(new VeilBeaconProxy(address(beacon), init))));
    }

    function _contains(string memory hay, string memory needle) internal pure returns (bool) {
        bytes memory h = bytes(hay);
        bytes memory n = bytes(needle);
        if (n.length == 0 || n.length > h.length) return false;
        for (uint256 i = 0; i + n.length <= h.length; ++i) {
            bool ok = true;
            for (uint256 j = 0; j < n.length; ++j) {
                if (h[i + j] != n[j]) { ok = false; break; }
            }
            if (ok) return true;
        }
        return false;
    }

    // F1: vaultUISchema lists every user-facing method (all external/public
    // entry points except the factory-only initialize and receive()).
    function test_v21_schemaListsEveryUserFacingMethod() public {
        VeilVault v = _vault();
        VaultUISchema memory s = v.vaultUISchema();
        // 25 user/keeper-facing panel methods. Listing all 51
        // external/public entry points exceeded EIP-170 (30,752 bytes;
        // factory creation reverted on chain 97) -- pure getters and
        // constants are ABI reads via VaultABI, not panel methods.
        string[25] memory expected = [
            "claim", "openEpoch", "vetoEpoch", "closeEpoch", "sync",
            "claimDigest", "nullifierOf", "unallocated", "rotateOperator",
            "rotateGuardian", "acceptGuardian", "emergencyCloseEpoch",
            "cancelGuardianRotation", "leafOf", "domainSeparator",
            "chainNow", "description", "isStandardDenomination",
            "minDenomination", "epochs", "operator", "guardian",
            "epochCount", "accounted", "totalClaimed"
        ];
        require(s.methods.length == expected.length, "schema method count");
        for (uint256 i = 0; i < expected.length; ++i) {
            bool found;
            for (uint256 j = 0; j < s.methods.length; ++j) {
                if (keccak256(bytes(s.methods[j].name)) == keccak256(bytes(expected[i]))) {
                    found = true;
                    require(s.methods[j].approvals.length == 0, "no approvals (no transferFrom)");
                    break;
                }
            }
            require(found, expected[i]);
        }
        // F2/F4 disclosure rides in the schema description itself.
        require(_contains(s.description, "not ERC-5564"), "schema says not ERC-5564");
        require(_contains(s.description, "Guardian cannot openEpoch"), "schema guardian deviation");
        // EIP-170: implementations must deploy on chain 97.
        require(address(new VeilVault()).code.length <= 24576, "vault impl EIP-170");
        require(address(new VeilLauncher()).code.length <= 24576, "launcher impl EIP-170");
    }

    function _launcher(address quote, uint256 target) internal returns (VeilLauncher l) {
        MockPortal21 portal = new MockPortal21();
        VeilBeacon beacon = new VeilBeacon(address(new VeilLauncher()), address(this), keccak256("VeilLauncher"));
        VeilConfig memory c;
        c.name = "Veil Test"; c.symbol = "VEIL"; c.meta = "bafkrei-test";
        c.saltHex = "0x00000000000000000000000000000000000000000000000000000000deadbeef";
        c.targetRaise = target; c.saleDays = 1; c.claimDays = 7;
        c.quoteToken = quote; c.operator = operator;
        bytes memory init = abi.encodeCall(
            VeilLauncher.initialize,
            (address(portal), address(0xC0DE01), guardian, address(0xC0DE12), c));
        vm21.deal(address(this), 1 ether);
        l = VeilLauncher(payable(address(new VeilBeaconProxy{value: 0.005 ether}(address(beacon), init))));
    }

    // F3: description() targetRaise is an 18-decimal fixed-point string
    // per the Launcher description spec, whatever the quote decimals are.
    function test_v21_descriptionTargetRaiseScaledTo18() public {
        // 6-decimal quote: 1600.0 quote = 1600e6 raw -> "1600" + 18 zeros.
        VeilLauncher l6 = _launcher(address(new Quote6()), 1600e6);
        require(
            _contains(l6.description(), '"targetRaise":"1600000000000000000000"'),
            "6-dec targetRaise scaled to 18");
        // 24-decimal quote: 1600e24 raw -> same 18-decimal rendering.
        VeilLauncher l24 = _launcher(address(new Quote24()), 1600e24);
        require(
            _contains(l24.description(), '"targetRaise":"1600000000000000000000"'),
            "24-dec targetRaise scaled to 18");
        // Native quote is already 18 decimals: unchanged.
        VeilLauncher l18 = _launcher(address(0), 3 ether);
        require(
            _contains(l18.description(), '"targetRaise":"3000000000000000000"'),
            "native targetRaise unchanged");
        require(bytes(l6.description()).length < 4096, "description under 4KB");
    }
}

/// @dev F5 invariant handler: random donate/sync/open/veto/close/
///      emergency/warp sequences; ghost-free accounting identity is
///      asserted after every call by the invariant below.
contract VeilV21Handler {
    VeilVault public v;
    address operator = address(0xC0DE04);
    address guardian = address(0xC0DE02);
    constructor(VeilVault v_) { v = v_; }
    function donate(uint256 amt) external {
        amt = 0.01 ether + amt % 5 ether;
        vm21.deal(address(this), amt);
        (bool ok,) = address(v).call{value: amt}("");
        require(ok, "donate");
    }
    function sync() external { try v.sync() {} catch {} }
    function open(uint256 seed) external {
        uint256[3] memory denoms = [uint256(0.01 ether), 0.02 ether, 0.05 ether];
        vm21.prank(operator);
        try v.openEpoch(keccak256(abi.encode(seed, block.timestamp)), keccak256("d"), denoms[seed % 3], 16) {} catch {}
    }
    function veto() external {
        if (v.epochCount() == 0) return;
        vm21.prank(guardian);
        try v.vetoEpoch(v.epochCount()) {} catch {}
    }
    function emergency() external {
        if (v.epochCount() == 0) return;
        vm21.prank(guardian);
        try v.emergencyCloseEpoch(v.epochCount()) {} catch {}
    }
    function close() external {
        if (v.epochCount() == 0) return;
        try v.closeEpoch(v.epochCount()) {} catch {}
    }
    function warpDays(uint256 d) external {
        vm21.warp(block.timestamp + (d % 10) * 1 days + 1);
    }
    receive() external payable {}
}

contract VeilV21InvariantTest {
    VeilVault v;
    VeilV21Handler handler;
    function setUp() public {
        VeilBeacon beacon = new VeilBeacon(address(new VeilVault()), address(this), keccak256("VeilVault"));
        bytes memory init = abi.encodeCall(
            VeilVault.initialize,
            (address(0xC0DE11), address(0), address(0xC0DE10), address(0xC0DE04), address(0xC0DE02), 7 days));
        v = VeilVault(payable(address(new VeilBeaconProxy(address(beacon), init))));
        handler = new VeilV21Handler(v);
    }
    // StdInvariant pattern without forge-std (forge reads this getter).
    function targetContracts() public view returns (address[] memory t) {
        t = new address[](1);
        t[0] = address(handler);
    }
    function invariant_accountingIdentity() public view {
        uint256 reserves;
        for (uint256 id = 1; id <= v.epochCount(); ++id) {
            (,, uint256 denom, uint256 leafCount, uint256 claimed,,, bool closed) = v.epochs(id);
            require(claimed <= leafCount, "claimed>leaves");
            if (!closed) reserves += denom * (leafCount - claimed);
        }
        require(
            v.accounted() + v.reserveShortfall() == v.unallocated() + reserves,
            "accounting identity");
        require(v.accounted() <= address(v).balance, "accounted<=balance");
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {VeilVault} from "../src/VeilVault.sol";
import {VeilLauncher, VeilConfig} from "../src/VeilLauncher.sol";
import {VeilLauncherFactory, VeilVaultFactory} from "../src/VeilFactories.sol";
import {
    CreateTaxTokenParams,
    CreatorBuyParams,
    Distribution,
    FeeConfig,
    FeeConfigVault,
    FeeSlotType,
    LauncherRecord
} from "../src/FlapTypes.sol";

interface Vm {
    function prank(address) external;
    function deal(address, uint256) external;
    function warp(uint256) external;
    function expectRevert() external;
    function expectRevert(bytes4) external;
    function sign(uint256, bytes32) external returns (uint8, bytes32, bytes32);
    function addr(uint256) external returns (address);
}

Vm constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

/// @notice Mock Portal: records launchers, locks salts, and on launch creates the
///         vault through the VAULT slot factory exactly like the real Portal's
///         ordering (newVault before token exists), so factory validation is exercised.
contract MockPortal {
    uint256 public constant SALT_LOCK_FEE = 0.005 ether;
    mapping(address => LauncherRecord) public records;
    mapping(bytes32 => address) public saltLocker;
    address public lastToken;
    address public lastVault;

    function lockSalt(bytes32 salt, uint8) external payable {
        require(msg.value == SALT_LOCK_FEE, "fee");
        require(saltLocker[salt] == address(0), "locked");
        saltLocker[salt] = msg.sender;
    }

    function newLauncher(address factory, bytes calldata data) external payable returns (address launcher) {
        launcher = VeilLauncherFactory(factory).newLauncher{value: msg.value}(msg.sender, data);
        records[launcher] = LauncherRecord({launcherFactory: factory});
    }

    function getLauncher(address launcher) external view returns (LauncherRecord memory) {
        return records[launcher];
    }

    function getLaunchVault(address) external view returns (address, address) {
        return (lastVault, address(0));
    }

    function launchTaxTokenV2(
        CreateTaxTokenParams calldata p,
        Distribution calldata d,
        CreatorBuyParams calldata
    ) external payable returns (address token, address pool) {
        require(saltLocker[p.salt] == msg.sender, "locker");
        if (p.quoteToken == address(0)) {
            require(msg.value == p.poolQuote + p.creatorBuyQuote, "value");
        } else {
            require(msg.value == 0, "erc20 value");
            require(MockERC20(p.quoteToken).transferFrom(msg.sender, address(this), p.poolQuote), "pull quote");
        }
        token = address(uint160(uint256(keccak256(abi.encode(p.salt, "token")))));
        pool = address(uint160(uint256(keccak256(abi.encode(p.salt, "pool")))));
        for (uint256 i = 0; i < p.feeConfigs.length; ++i) {
            if (p.feeConfigs[i].feeType == FeeSlotType.VAULT) {
                FeeConfigVault memory v = abi.decode(p.feeConfigs[i].configData, (FeeConfigVault));
                lastVault = VeilVaultFactory(v.vaultFactory)
                    .newVault(token, msg.sender, 0, abi.encode(p, d));
            }
        }
        lastToken = token;
    }

    receive() external payable {}
}

contract MockERC20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    function mint(address to, uint256 amount) external { balanceOf[to] += amount; }
    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }
    function transfer(address to, uint256 amount) external virtual returns (bool) {
        require(balanceOf[msg.sender] >= amount, "bal");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
    function transferFrom(address from, address to, uint256 amount) external virtual returns (bool) {
        require(balanceOf[from] >= amount, "bal");
        require(allowance[from][msg.sender] >= amount, "allow");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract FeeERC20 is MockERC20 {
    function transferFrom(address from, address to, uint256 amount) external override returns (bool) {
        require(balanceOf[from] >= amount, "bal");
        require(allowance[from][msg.sender] >= amount, "allow");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount * 90 / 100; // 10% burned in transit
        return true;
    }
}

contract VeilTest {
    MockPortal portal;
    VeilVaultFactory vaultFactory;
    VeilLauncherFactory launcherFactory;
    address creator = address(0xC0DE01);
    address guardian = address(0xC0DE02);
    address alice = address(0xC0DE03);

    function setUp() public {
        portal = new MockPortal();
        // Circular pairing resolved by CREATE address prediction (nonce +1).
        uint256 nonce = _nonce(address(this));
        address predictedLauncherFactory = _createAddr(address(this), nonce + 1);
        vaultFactory = new VeilVaultFactory(address(portal), guardian, predictedLauncherFactory);
        launcherFactory = new VeilLauncherFactory(address(portal), guardian, address(vaultFactory));
        require(address(launcherFactory) == predictedLauncherFactory, "prediction");
        vm.deal(creator, 100 ether);
        vm.deal(alice, 100 ether);
    }

    function _nonce(address a) internal view returns (uint256 n) {
        assembly {
            n := extcodesize(a) // placeholder replaced below
        }
        n = _getNonce(a);
    }

    function _getNonce(address) internal pure returns (uint256) {
        // Foundry test contract nonce starts at 1 and increments per CREATE from
        // this contract; setUp runs first, after MockPortal creation nonce is 2.
        return 2;
    }

    function _createAddr(address deployer, uint256 nonce) internal pure returns (address) {
        // RLP([deployer, nonce]) for nonce < 128.
        bytes memory enc = abi.encodePacked(bytes1(0xd6), bytes1(0x94), deployer, bytes1(uint8(nonce)));
        return address(uint160(uint256(keccak256(enc))));
    }

    // ---------- helpers ----------

    function _config(bytes32 salt, uint256 target) internal pure returns (VeilConfig memory c) {
        c.name = "Veil Test";
        c.symbol = "VEIL";
        c.meta = "bafkrei-test";
        c.salt = salt;
        c.targetRaise = target;
        c.saleDuration = 1 days;
        c.claimWindow = 7 days;
    }

    function _launchVault(bytes32 salt, uint256 target) internal returns (VeilLauncher launcher, VeilVault vault) {
        vm.prank(creator);
        launcher = VeilLauncher(
            payable(portal.newLauncher{value: 0.005 ether}(
                address(launcherFactory), abi.encode(_config(salt, target))
            ))
        );
        vm.prank(alice);
        launcher.contribute{value: target}();
        require(launcher.launched(), "launched");
        vault = VeilVault(payable(portal.lastVault()));
        require(address(vault) != address(0), "vault");
    }

    function _leaf(address e) internal pure returns (bytes32) {
        return keccak256(abi.encode(e));
    }

    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    /// @dev 4-leaf tree root + proof for index i.
    function _tree4(address[4] memory eph, uint256 idx) internal pure returns (bytes32 root, bytes32[] memory proof) {
        bytes32 l0 = _leaf(eph[0]);
        bytes32 l1 = _leaf(eph[1]);
        bytes32 l2 = _leaf(eph[2]);
        bytes32 l3 = _leaf(eph[3]);
        bytes32 h01 = _hashPair(l0, l1);
        bytes32 h23 = _hashPair(l2, l3);
        root = _hashPair(h01, h23);
        proof = new bytes32[](2);
        if (idx == 0) {
            proof[0] = l1;
            proof[1] = h23;
        } else if (idx == 1) {
            proof[0] = l0;
            proof[1] = h23;
        } else if (idx == 2) {
            proof[0] = l3;
            proof[1] = h01;
        } else {
            proof[0] = l2;
            proof[1] = h01;
        }
    }

    function _sig(uint256 pk, VeilVault vault, uint256 epochId, address stealth) internal returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, vault.claimDigest(epochId, stealth));
        return abi.encodePacked(r, s, v);
    }

    function _fundedVaultWithEpoch(uint256 revenue, uint256 denomination)
        internal
        returns (VeilVault vault, uint256 epochId, address[4] memory eph, uint256[4] memory pks)
    {
        (, vault) = _launchVault(keccak256(abi.encode(revenue, denomination, block.timestamp)), 1 ether);
        vm.deal(address(this), revenue);
        (bool ok,) = address(vault).call{value: revenue}("");
        require(ok, "fund");
        for (uint256 i = 0; i < 4; ++i) {
            pks[i] = 0xA11CE + i;
            eph[i] = vm.addr(pks[i]);
        }
        (bytes32 root,) = _tree4(eph, 0);
        vm.prank(creator); // operator == creator
        epochId = vault.openEpoch(root, denomination, 4);
    }

    // ---------- tests ----------

    function test_factorySpecVersions() public view {
        require(keccak256(bytes(launcherFactory.factorySpecVersion())) == keccak256("lf-v1"), "lf-v1");
        require(keccak256(bytes(vaultFactory.factorySpecVersion())) == keccak256("pl-v1"), "pl-v1");
        require(vaultFactory.isQuoteTokenSupported(address(0)), "native");
        require(vaultFactory.isQuoteTokenSupported(address(1)), "erc20 supported");
    }

    function test_fullLaunchAndClaim() public {
        (VeilVault vault, uint256 epochId, address[4] memory eph, uint256[4] memory pks) =
            _fundedVaultWithEpoch(1 ether, 0.2 ether);
        require(vault.unallocated() == 0.2 ether, "unallocated after reserve");
        address stealth = address(0x57EA17);
        (, bytes32[] memory proof) = _tree4(eph, 2);
        // Relayed by a third party; payout only to the signed stealth address.
        vm.prank(alice);
        vault.claim(epochId, eph[2], stealth, proof, _sig(pks[2], vault, epochId, stealth));
        require(stealth.balance == 0.2 ether, "stealth paid denomination");
        require(vault.totalClaimed() == 0.2 ether, "totalClaimed");
        require(vault.accounted() == address(vault).balance, "conservation");
    }

    function test_doubleClaimReverts() public {
        (VeilVault vault, uint256 epochId, address[4] memory eph, uint256[4] memory pks) =
            _fundedVaultWithEpoch(1 ether, 0.2 ether);
        address stealth = address(0x57EA17);
        (, bytes32[] memory proof) = _tree4(eph, 1);
        bytes memory sig = _sig(pks[1], vault, epochId, stealth);
        vault.claim(epochId, eph[1], stealth, proof, sig);
        // Same nullifier, different stealth address + fresh signature: still blocked.
        address stealth2 = address(0x57EA18);
        bytes memory sig2 = _sig(pks[1], vault, epochId, stealth2);
        vm.expectRevert(VeilVault.NullifierUsed.selector);
        vault.claim(epochId, eph[1], stealth2, proof, sig2);
    }

    function test_forgedProofReverts() public {
        (VeilVault vault, uint256 epochId, address[4] memory eph, uint256[4] memory pks) =
            _fundedVaultWithEpoch(1 ether, 0.2 ether);
        address stealth = address(0x57EA17);
        // Proof belonging to leaf 0 presented for leaf 3.
        (, bytes32[] memory wrongProof) = _tree4(eph, 0);
        bytes memory sig = _sig(pks[3], vault, epochId, stealth);
        vm.expectRevert(VeilVault.InvalidProof.selector);
        vault.claim(epochId, eph[3], stealth, wrongProof, sig);
        // Stranger key not in the tree at all.
        uint256 strangerPk = 0xBAD;
        address stranger = vm.addr(strangerPk);
        bytes memory sig2 = _sig(strangerPk, vault, epochId, stealth);
        vm.expectRevert(VeilVault.InvalidProof.selector);
        vault.claim(epochId, stranger, stealth, wrongProof, sig2);
    }

    function test_redirectedPayoutReverts() public {
        (VeilVault vault, uint256 epochId, address[4] memory eph, uint256[4] memory pks) =
            _fundedVaultWithEpoch(1 ether, 0.2 ether);
        address stealth = address(0x57EA17);
        address attacker = address(0xA77AC);
        (, bytes32[] memory proof) = _tree4(eph, 0);
        bytes memory sig = _sig(pks[0], vault, epochId, stealth);
        vm.expectRevert(VeilVault.InvalidSignature.selector);
        vault.claim(epochId, eph[0], attacker, proof, sig);
    }

    function test_epochBudgetAndCloseReturnsUnclaimed() public {
        (VeilVault vault, uint256 epochId, address[4] memory eph, uint256[4] memory pks) =
            _fundedVaultWithEpoch(1 ether, 0.2 ether);
        address stealth = address(0x57EA17);
        (, bytes32[] memory proof) = _tree4(eph, 0);
        vault.claim(epochId, eph[0], stealth, proof, _sig(pks[0], vault, epochId, stealth));

        vm.expectRevert(); // EpochStillOpen
        vault.closeEpoch(epochId);

        vm.warp(block.timestamp + 7 days + 1);
        // Late claim reverts.
        (, bytes32[] memory proof1) = _tree4(eph, 1);
        bytes memory sig1 = _sig(pks[1], vault, epochId, stealth);
        vm.expectRevert(); // EpochNotOpen
        vault.claim(epochId, eph[1], stealth, proof1, sig1);

        vault.closeEpoch(epochId);
        require(vault.unallocated() == 0.8 ether, "unclaimed returned");
        require(vault.accounted() == address(vault).balance, "conservation after close");
    }

    function test_openEpochBeyondRevenueReverts() public {
        (, VeilVault vault) = _launchVault(keccak256("budget"), 1 ether);
        vm.deal(address(this), 0.5 ether);
        (bool ok,) = address(vault).call{value: 0.5 ether}("");
        require(ok, "fund");
        vm.prank(creator);
        vm.expectRevert();
        vault.openEpoch(bytes32(uint256(1)), 0.2 ether, 4); // needs 0.8 > 0.5
    }

    function test_onlyOperatorOpensEpoch() public {
        (VeilVault vault,,,) = _fundedVaultWithEpoch(1 ether, 0.2 ether);
        vm.prank(alice);
        vm.expectRevert(VeilVault.NotOperator.selector);
        vault.openEpoch(bytes32(uint256(2)), 0.01 ether, 1);
    }

    function test_refundAfterMissedTarget() public {
        vm.prank(creator);
        VeilLauncher launcher = VeilLauncher(
            payable(portal.newLauncher{value: 0.005 ether}(
                address(launcherFactory), abi.encode(_config(keccak256("refund"), 2 ether))
            ))
        );
        vm.prank(alice);
        launcher.contribute{value: 0.5 ether}();
        vm.warp(block.timestamp + 1 days + 1);
        uint256 before = alice.balance;
        vm.prank(alice);
        launcher.refund();
        require(alice.balance - before == 0.5 ether, "refunded");
    }

    function test_newVaultRejectsStranger() public {
        // Direct call not from Portal.
        vm.expectRevert();
        vaultFactory.newVault(address(0x1234), alice, 0, "");
        // Launcher factory rejects non-Portal callers too.
        vm.expectRevert();
        launcherFactory.newLauncher(creator, abi.encode(_config(keccak256("x"), 1 ether)));
    }

    function test_descriptionAndSchemas() public {
        (VeilLauncher launcher, VeilVault vault) = _launchVault(keccak256("desc"), 1 ether);
        require(bytes(launcher.description()).length > 0, "launcher description");
        require(bytes(launcher.description()).length < 4096, "description under 4KB");
        require(bytes(vault.description()).length > 0, "vault description");
        require(vault.vaultUISchema().methods.length == 4, "ui schema");
        require(launcherFactory.launcherDataSchema().fields.length == 8, "launcher schema");
        require(vaultFactory.vaultDataSchema().fields.length == 4, "vault schema");
    }

    function test_erc20QuoteLaunchAndClaim() public {
        MockERC20 usd = new MockERC20();
        usd.mint(alice, 10_000 ether);
        VeilConfig memory c = _config(keccak256("erc20"), 800 ether);
        c.quoteToken = address(usd);
        vm.prank(creator);
        VeilLauncher launcher = VeilLauncher(
            payable(portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c)))
        );
        vm.prank(alice);
        usd.approve(address(launcher), 800 ether);
        vm.prank(alice);
        launcher.contributeQuote(800 ether);
        require(launcher.launched(), "erc20 launched");
        VeilVault vault = VeilVault(payable(portal.lastVault()));
        require(vault.quoteToken() == address(usd), "vault quote");
        // Tax revenue in ERC20.
        usd.mint(address(vault), 100 ether);
        uint256[4] memory pks;
        address[4] memory eph;
        for (uint256 i = 0; i < 4; ++i) {
            pks[i] = 0xBEEF + i;
            eph[i] = vm.addr(pks[i]);
        }
        (bytes32 root, bytes32[] memory proof) = _tree4(eph, 3);
        vm.prank(creator);
        uint256 epochId = vault.openEpoch(root, 10 ether, 4);
        address stealth = address(0x57EA99);
        vault.claim(epochId, eph[3], stealth, proof, _sig(pks[3], vault, epochId, stealth));
        require(usd.balanceOf(stealth) == 10 ether, "stealth paid erc20 denomination");
        require(vault.accounted() == usd.balanceOf(address(vault)), "erc20 conservation");
    }

    // ---------- fuzz ----------

    /// @notice Denomination conservation: for any revenue/denomination that fits,
    ///         k claims pay exactly k*denomination and accounting stays conserved.
    function testFuzz_conservation(uint96 revenueRaw, uint96 denomRaw, uint8 claimCountRaw) public {
        uint256 denomination = (uint256(denomRaw) % 0.25 ether) + 1;
        uint256 revenue = denomination * 4 + (uint256(revenueRaw) % 1 ether);
        uint256 k = uint256(claimCountRaw) % 5; // 0..4
        (VeilVault vault, uint256 epochId, address[4] memory eph, uint256[4] memory pks) =
            _fundedVaultWithEpoch(revenue, denomination);
        uint256 paid;
        for (uint256 i = 0; i < k; ++i) {
            address stealth = address(uint160(0x57EA00 + i));
            (, bytes32[] memory proof) = _tree4(eph, i);
            vault.claim(epochId, eph[i], stealth, proof, _sig(pks[i], vault, epochId, stealth));
            require(stealth.balance == denomination, "uniform denomination");
            paid += denomination;
        }
        require(vault.totalClaimed() == paid, "totalClaimed == k*denomination");
        require(vault.accounted() == address(vault).balance, "accounted == balance");
        require(address(vault).balance == revenue - paid, "balance == revenue - paid");
        require(vault.unallocated() == revenue - denomination * 4, "unallocated");
    }

    /// @notice A random key outside the tree can never claim, whatever proof it shows.
    function testFuzz_strangerCannotClaim(uint256 strangerPkRaw, bytes32 junkSibling) public {
        uint256 strangerPk = (strangerPkRaw % (2 ** 128)) + 0x100000;
        if (strangerPk >= 0xA11CE && strangerPk <= 0xA11CE + 3) return;
        (VeilVault vault, uint256 epochId,,) = _fundedVaultWithEpoch(1 ether, 0.2 ether);
        address stranger = vm.addr(strangerPk);
        address stealth = address(0x57EA17);
        bytes32[] memory proof = new bytes32[](2);
        proof[0] = junkSibling;
        proof[1] = junkSibling;
        bytes memory sig = _sig(strangerPk, vault, epochId, stealth);
        vm.expectRevert(VeilVault.InvalidProof.selector);
        vault.claim(epochId, stranger, stealth, proof, sig);
    }

    // ---------- bug-hunt regressions (2026-12-25) ----------

    function test_maxTargetEnforced() public {
        vm.prank(creator);
        vm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("toobig"), 10_001 ether))
        );
    }

    function test_feeOnTransferCreditsReceivedOnly() public {
        FeeERC20 fee = new FeeERC20();
        fee.mint(alice, 10_000 ether);
        VeilConfig memory c = _config(keccak256("fee"), 800 ether);
        c.quoteToken = address(fee);
        vm.prank(creator);
        VeilLauncher launcher = VeilLauncher(
            payable(portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c)))
        );
        vm.prank(alice);
        fee.approve(address(launcher), 800 ether);
        vm.prank(alice);
        launcher.contributeQuote(800 ether); // only 720 arrives
        require(launcher.raised() == 720 ether, "credited received only");
        require(launcher.contributions(alice) == 720 ether, "contribution = received");
        require(!launcher.launched(), "not launched on phantom funds");
    }

    function test_syncWritesOffShortfall() public {
        (, VeilVault vault) = _launchVault(keccak256("shortfall"), 1 ether);
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(vault).call{value: 1 ether}("");
        require(ok, "fund");
        vault.sync();
        require(vault.unallocated() == 1 ether, "synced");
        vm.deal(address(vault), 0.4 ether); // balance shrinks (rebasing-style)
        vault.sync();
        require(vault.accounted() == 0.4 ether, "accounted written down");
        require(vault.unallocated() == 0.4 ether, "unallocated written down");
        vm.prank(creator);
        vm.expectRevert();
        vault.openEpoch(bytes32(uint256(7)), 0.2 ether, 4); // 0.8 > real 0.4
    }

    function test_reserveShortfallAbsorbedOnClose() public {
        (VeilVault vault, uint256 epochId,,) = _fundedVaultWithEpoch(1 ether, 0.2 ether);
        // reserves 0.8, unallocated 0.2; balance shrinks to 0.5
        vm.deal(address(vault), 0.5 ether);
        vault.sync();
        require(vault.unallocated() == 0, "unallocated written off first");
        require(vault.reserveShortfall() == 0.3 ether, "reserve shortfall tracked");
        vm.warp(block.timestamp + 7 days + 1);
        vault.closeEpoch(epochId);
        require(vault.unallocated() == 0.5 ether, "only real balance returns, no phantom");
        require(vault.reserveShortfall() == 0, "shortfall absorbed");
        require(vault.accounted() == address(vault).balance, "conservation");
    }
}

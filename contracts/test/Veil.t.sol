// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {VeilVault} from "../src/VeilVault.sol";
import {VeilLauncher, VeilConfig} from "../src/VeilLauncher.sol";
import {VeilLauncherFactory, VeilVaultFactory} from "../src/VeilFactories.sol";
import {
    CreateTaxTokenParams, CreatorBuyParams, Distribution, FeeConfig, FeeConfigVault,
    FeeSlotType, LauncherRecord, GraduationFloorParams, GraduationFloorResult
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

contract MockERC20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    function mint(address to, uint256 amount) external { balanceOf[to] += amount; }
    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount; return true;
    }
    function transfer(address to, uint256 amount) external virtual returns (bool) {
        require(balanceOf[msg.sender] >= amount, "bal");
        balanceOf[msg.sender] -= amount; balanceOf[to] += amount; return true;
    }
    function transferFrom(address from, address to, uint256 amount) external virtual returns (bool) {
        require(balanceOf[from] >= amount, "bal");
        require(allowance[from][msg.sender] >= amount, "allow");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount; balanceOf[to] += amount; return true;
    }
}

contract FeeERC20 is MockERC20 {
    function transferFrom(address from, address to, uint256 amount) external override returns (bool) {
        require(balanceOf[from] >= amount, "bal");
        require(allowance[from][msg.sender] >= amount, "allow");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount; balanceOf[to] += amount * 90 / 100; return true;
    }
}

/// @notice Mock Portal with live-verified precheck semantics: native quote
///         $600, ERC20 quote $1, creation floor $750 x supply/poolToken.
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
    function getLauncher(address launcher) external view returns (LauncherRecord memory) { return records[launcher]; }
    function getLaunchVault(address) external view returns (address, address) { return (lastVault, address(0)); }
    function launchQuoteConfig(uint8, address quoteToken) external pure returns (bool, uint256) {
        return (true, quoteToken == address(0) ? 600 ether : 1 ether);
    }
    function graduationFloorV2(GraduationFloorParams calldata p) external pure returns (GraduationFloorResult memory r) {
        r.quoteUsdWad = p.poolQuote * p.quotePriceUsd / 1 ether;
        r.createFloorUsdWad = 750 ether * p.totalSupply / p.poolToken;
        r.floorUsdWad = 1500 ether * p.totalSupply / p.poolToken;
        r.multiplierBps = 10000;
        r.meetsCreateFloor = r.quoteUsdWad >= r.createFloorUsdWad;
        r.meetsFloor = r.quoteUsdWad >= r.floorUsdWad;
    }
    function launchTaxTokenV2(CreateTaxTokenParams calldata p, Distribution calldata d, CreatorBuyParams calldata buy)
        external payable returns (address token, address pool)
    {
        require(saltLocker[p.salt] == msg.sender, "locker");
        if (p.quoteToken == address(0)) {
            require(msg.value == p.poolQuote + p.creatorBuyQuote, "value");
        } else {
            require(msg.value == 0, "erc20 value");
            require(MockERC20(p.quoteToken).transferFrom(msg.sender, address(this), p.poolQuote + p.creatorBuyQuote), "pull");
        }
        MockERC20 t = new MockERC20();
        token = address(t);
        pool = address(uint160(uint256(keccak256(abi.encode(p.salt, "pool")))));
        // Simulate same-tx creator buy landing in the launcher (custodied).
        // Live v10 bought 449,436.796 of 1,000,000 supply; mock 44.9% and
        // enforce the creator-buy minimum output like a real Portal.
        if (p.creatorBuyQuote > 0) {
            uint256 bought = p.totalSupply * 449 / 1000;
            require(bought >= buy.minOutputAmount, "minOutput");
            t.mint(msg.sender, bought);
        }
        for (uint256 i = 0; i < p.feeConfigs.length; ++i) {
            if (p.feeConfigs[i].feeType == FeeSlotType.VAULT) {
                FeeConfigVault memory v = abi.decode(p.feeConfigs[i].configData, (FeeConfigVault));
                lastVault = VeilVaultFactory(v.vaultFactory).newVault(token, msg.sender, 0, abi.encode(p, d));
            }
        }
        lastToken = token;
    }
    receive() external payable {}
}

contract VeilTest {
    MockPortal portal;
    VeilVaultFactory vaultFactory;
    VeilLauncherFactory launcherFactory;
    address creator = address(0xC0DE01);
    address guardian = address(0xC0DE02);
    address alice = address(0xC0DE03);
    address operator = address(0xC0DE04);

    function setUp() public {
        portal = new MockPortal();
        address predicted = _createAddr(address(this), 3);
        vaultFactory = new VeilVaultFactory(address(portal), guardian, predicted);
        launcherFactory = new VeilLauncherFactory(address(portal), guardian, address(vaultFactory));
        require(address(launcherFactory) == predicted, "prediction");
        vm.deal(creator, 1000 ether);
        vm.deal(alice, 1000 ether);
        vm.deal(operator, 100 ether);
    }
    function _createAddr(address deployer, uint256 nonce) internal pure returns (address) {
        bytes memory enc = abi.encodePacked(bytes1(0xd6), bytes1(0x94), deployer, bytes1(uint8(nonce)));
        return address(uint160(uint256(keccak256(enc))));
    }
    function _hex(bytes32 v) internal pure returns (string memory) {
        bytes memory chars = "0123456789abcdef";
        bytes memory out = new bytes(66);
        out[0] = "0"; out[1] = "x";
        for (uint256 i = 0; i < 32; ++i) {
            out[2 + i * 2] = chars[uint8(v[i]) >> 4];
            out[3 + i * 2] = chars[uint8(v[i]) & 0xf];
        }
        return string(out);
    }
    function _config(bytes32 salt, uint256 target) internal view returns (VeilConfig memory c) {
        c.name = "Veil Test"; c.symbol = "VEIL"; c.meta = "bafkrei-test";
        c.saltHex = _hex(salt); c.targetRaise = target;
        c.saleDays = 1; c.claimDays = 7; c.operator = operator;
    }
    function _launchVault(bytes32 salt, uint256 target) internal returns (VeilLauncher launcher, VeilVault vault) {
        vm.prank(creator);
        launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(_config(salt, target)))));
        vm.prank(alice);
        launcher.contribute{value: target}();
        require(launcher.launched(), "launched");
        vault = VeilVault(payable(portal.lastVault()));
        require(address(vault) != address(0), "vault");
    }
    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }
    /// @dev 16-leaf tree for a vault epoch (epochId known before open: count+1).
    function _tree16(VeilVault vault, uint256 epochId, uint256 basePk, uint256 idx)
        internal returns (bytes32 root, bytes32[] memory proof, address[] memory eph, uint256[] memory pks)
    {
        eph = new address[](16); pks = new uint256[](16);
        bytes32[] memory level = new bytes32[](16);
        for (uint256 i = 0; i < 16; ++i) {
            pks[i] = basePk + i; eph[i] = vm.addr(pks[i]);
            level[i] = vault.leafOf(epochId, eph[i]);
        }
        proof = new bytes32[](4);
        uint256 pos = idx;
        for (uint256 depth = 0; depth < 4; ++depth) {
            proof[depth] = level[pos ^ 1];
            bytes32[] memory next = new bytes32[](level.length / 2);
            for (uint256 i = 0; i < next.length; ++i) next[i] = _pair(level[i * 2], level[i * 2 + 1]);
            level = next; pos /= 2;
        }
        root = level[0];
    }
    function _sig(uint256 pk, VeilVault vault, uint256 epochId, address stealth) internal returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, vault.claimDigest(epochId, stealth));
        return abi.encodePacked(r, s, v);
    }
    function _fundedEpoch(uint256 revenue, uint256 denomination)
        internal returns (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof0)
    {
        (, vault) = _launchVault(keccak256(abi.encode(revenue, denomination, block.timestamp, gasleft())), 3 ether);
        vm.deal(address(this), revenue);
        (bool ok,) = address(vault).call{value: revenue}("");
        require(ok, "fund");
        epochId = vault.epochCount() + 1;
        bytes32 root;
        (root, proof0, eph, pks) = _tree16(vault, epochId, 0xA11CE, 0);
        vm.prank(operator);
        uint256 opened = vault.openEpoch(root, keccak256("leaf-list"), denomination, 16);
        require(opened == epochId, "epoch id");
    }

    function test_factorySpecVersionsAndFee() public view {
        require(keccak256(bytes(launcherFactory.factorySpecVersion())) == keccak256("lf-v1"), "lf-v1");
        require(keccak256(bytes(vaultFactory.factorySpecVersion())) == keccak256("pl-v1"), "pl-v1");
        require(launcherFactory.quoteCreationFee() == 0.005 ether, "quoteCreationFee");
        require(vaultFactory.isQuoteTokenSupported(address(0)), "native supported");
    }

    function test_fullLaunchClaimAndContributor() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(20 ether, 0.2 ether);
        require(vault.unallocated() == 16.8 ether, "unallocated after reserve");
        address stealth = address(0x57EA17);
        // Challenge period: claim too early reverts.
        bytes memory earlySig = _sig(pks[0], vault, epochId, stealth);
        vm.expectRevert();
        vault.claim(epochId, eph[0], stealth, proof, earlySig);
        vm.warp(block.timestamp + 1 days + 1);
        vm.prank(alice);
        vault.claim(epochId, eph[0], stealth, proof, _sig(pks[0], vault, epochId, stealth));
        require(stealth.balance == 0.2 ether, "stealth paid");
        require(vault.accounted() == address(vault).balance, "conservation");
    }

    function test_contributorProRataClaim() public {
        vm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("contrib"), 4 ether)))));
        vm.prank(alice);
        launcher.contribute{value: 1 ether}();
        vm.prank(creator);
        launcher.contribute{value: 3 ether}();
        require(launcher.launched(), "launched");
        uint256 bought = launcher.boughtTokens();
        require(bought > 0, "creator buy custodied");
        require(launcher.contributorAllocation(alice) == bought / 4, "alice quarter");
        vm.prank(alice);
        launcher.claimContributor();
        require(MockERC20(launcher.token()).balanceOf(alice) == bought / 4, "alice claimed");
        vm.prank(alice);
        vm.expectRevert();
        launcher.claimContributor();
    }

    function test_doubleClaimAndForgedProof() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(20 ether, 0.2 ether);
        vm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA17);
        bytes memory sig0 = _sig(pks[0], vault, epochId, stealth);
        vault.claim(epochId, eph[0], stealth, proof, sig0);
        vm.expectRevert(VeilVault.NullifierUsed.selector);
        vault.claim(epochId, eph[0], stealth, proof, sig0);
        // Stranger with junk proof.
        uint256 spk = 0xBAD;
        address stranger = vm.addr(spk);
        bytes32[] memory junk = new bytes32[](4);
        bytes memory strangerSig = _sig(spk, vault, epochId, stealth);
        vm.expectRevert(VeilVault.InvalidProof.selector);
        vault.claim(epochId, stranger, stealth, junk, strangerSig);
        // Redirected payout.
        (, bytes32[] memory proof1,,) = _tree16(vault, epochId, 0xA11CE, 1);
        bytes memory sig = _sig(pks[1], vault, epochId, stealth);
        vm.expectRevert(VeilVault.InvalidSignature.selector);
        vault.claim(epochId, eph[1], address(0xA77AC), proof1, sig);
    }

    function test_epochCapsMinLeavesDenominationVeto() public {
        (, VeilVault vault) = _launchVault(keccak256("caps"), 3 ether);
        vm.deal(address(this), 20 ether);
        (bool ok,) = address(vault).call{value: 20 ether}("");
        require(ok, "fund");
        // Min leaves.
        vm.prank(operator);
        vm.expectRevert();
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 0.2 ether, 15);
        // Non-standard denomination.
        vm.prank(operator);
        vm.expectRevert();
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 0.3 ether, 16);
        // Single-epoch cap: 0.5*16=8 > 25% of 20.
        vm.prank(operator);
        vm.expectRevert();
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 0.5 ether, 16);
        // Guardian cannot open.
        vm.prank(guardian);
        vm.expectRevert(VeilVault.NotOperator.selector);
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 0.2 ether, 16);
        // Valid open, guardian veto in challenge returns reserve.
        (bytes32 root,,,) = _tree16(vault, 1, 0xB0B, 0);
        vm.prank(operator);
        uint256 epochId = vault.openEpoch(root, keccak256("list"), 0.2 ether, 16);
        require(vault.unallocated() == 16.8 ether, "reserved");
        vm.prank(guardian);
        vault.vetoEpoch(epochId);
        require(vault.unallocated() == 20 ether, "veto returned");
    }

    function test_closeReturnsUnclaimed() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(20 ether, 0.2 ether);
        vm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA17);
        vault.claim(epochId, eph[0], stealth, proof, _sig(pks[0], vault, epochId, stealth));
        vm.expectRevert();
        vault.closeEpoch(epochId);
        vm.warp(block.timestamp + 7 days + 1);
        vault.closeEpoch(epochId);
        require(vault.unallocated() == 20 ether - 0.2 ether, "unclaimed returned");
        require(vault.accounted() == address(vault).balance, "conservation");
    }

    function test_belowCreationFloorRejected() public {
        // Native target 2 ether -> pool 1 ether x $600 = $600 < $750 floor.
        vm.prank(creator);
        vm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(_config(keccak256("floor"), 2 ether)));
    }

    function test_operatorEqualsCreatorRejected() public {
        VeilConfig memory c = _config(keccak256("op"), 3 ether);
        c.operator = creator;
        vm.prank(creator);
        vm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
    }

    function test_refundAndCancel() public {
        vm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("refund"), 4 ether)))));
        vm.prank(alice);
        launcher.contribute{value: 0.5 ether}();
        vm.prank(creator);
        launcher.cancel();
        uint256 before = alice.balance;
        vm.prank(alice);
        launcher.refund();
        require(alice.balance - before == 0.5 ether, "cancel refund");
        // Missed target refund.
        vm.prank(creator);
        VeilLauncher l2 = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("refund2"), 4 ether)))));
        vm.prank(alice);
        l2.contribute{value: 0.5 ether}();
        vm.warp(block.timestamp + 1 days + 1);
        before = alice.balance;
        vm.prank(alice);
        l2.refund();
        require(alice.balance - before == 0.5 ether, "deadline refund");
    }

    function test_descriptionAndSchemas() public {
        (VeilLauncher launcher, VeilVault vault) = _launchVault(keccak256("desc"), 3 ether);
        require(bytes(launcher.description()).length < 4096, "description under 4KB");
        require(bytes(vault.description()).length > 0, "vault description");
        require(vault.vaultUISchema().methods.length == 13, "ui schema methods");
        require(launcherFactory.launcherDataSchema().fields.length == 9, "launcher schema");
        // Official closed field-type table only.
        string[9] memory allowed = ["string","string","metadata","string","amount:BNB","select:uint16:1,7,14,30","select:uint16:7,14,30,90","address","address"];
        for (uint256 i = 0; i < 9; ++i) {
            require(keccak256(bytes(launcherFactory.launcherDataSchema().fields[i].fieldType)) == keccak256(bytes(allowed[i])), "official field type");
        }
    }

    function test_erc20QuoteLaunchAndClaim() public {
        MockERC20 usd = new MockERC20();
        usd.mint(alice, 100_000 ether);
        VeilConfig memory c = _config(keccak256("erc20"), 1600 ether);
        c.quoteToken = address(usd);
        vm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c))));
        vm.prank(alice);
        usd.approve(address(launcher), 1600 ether);
        vm.prank(alice);
        launcher.contributeQuote(1600 ether);
        require(launcher.launched(), "erc20 launched");
        VeilVault vault = VeilVault(payable(portal.lastVault()));
        usd.mint(address(vault), 1000 ether);
        (bytes32 root, bytes32[] memory proof, address[] memory eph, uint256[] memory pks) = _tree16(vault, 1, 0xBEEF, 3);
        vm.prank(operator);
        uint256 epochId = vault.openEpoch(root, keccak256("list"), 10 ether, 16);
        vm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA99);
        vault.claim(epochId, eph[3], stealth, proof, _sig(pks[3], vault, epochId, stealth));
        require(usd.balanceOf(stealth) == 10 ether, "erc20 denomination");
        require(vault.accounted() == usd.balanceOf(address(vault)), "erc20 conservation");
    }

    function test_feeOnTransferCreditsReceivedOnly() public {
        FeeERC20 fee = new FeeERC20();
        fee.mint(alice, 100_000 ether);
        VeilConfig memory c = _config(keccak256("fee"), 1600 ether);
        c.quoteToken = address(fee);
        vm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c))));
        vm.prank(alice);
        fee.approve(address(launcher), 1600 ether);
        vm.prank(alice);
        launcher.contributeQuote(1600 ether);
        require(launcher.raised() == 1440 ether, "received only");
        require(!launcher.launched(), "not launched on phantom");
    }

    function test_syncAndReserveShortfall() public {
        (VeilVault vault, uint256 epochId,,,) = _fundedEpoch(20 ether, 0.2 ether);
        vm.deal(address(vault), 2 ether);
        vault.sync();
        require(vault.unallocated() == 0, "unallocated written off");
        require(vault.reserveShortfall() == 1.2 ether, "shortfall tracked");
        vm.warp(block.timestamp + 8 days + 1);
        vault.closeEpoch(epochId);
        require(vault.unallocated() == 2 ether, "only real balance returns");
        require(vault.reserveShortfall() == 0, "absorbed");
    }

    function test_upgradeOnlyGuardianAndInitializeOnce() public {
        VeilVault impl = new VeilVault();
        vm.prank(alice);
        vm.expectRevert();
        vaultFactory.upgradeVaultImplementation(address(impl));
        vm.prank(guardian);
        vaultFactory.upgradeVaultImplementation(address(impl));
        (, VeilVault vault) = _launchVault(keccak256("init"), 3 ether);
        vm.expectRevert();
        vault.initialize(address(1), address(0), address(2), operator, guardian, 7 days);
    }

    function testFuzz_conservation(uint8 denomIdx, uint8 claimCountRaw) public {
        uint256[6] memory denoms = [uint256(0.01 ether), 0.02 ether, 0.05 ether, 0.1 ether, 0.2 ether, 0.5 ether];
        uint256 denomination = denoms[denomIdx % 6];
        uint256 revenue = denomination * 64 + 1 ether;
        uint256 k = uint256(claimCountRaw) % 17;
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks,) =
            _fundedEpoch(revenue, denomination);
        vm.warp(block.timestamp + 1 days + 1);
        uint256 paid;
        for (uint256 i = 0; i < k; ++i) {
            (, bytes32[] memory proof,,) = _tree16(vault, epochId, 0xA11CE, i);
            address stealth = address(uint160(0x57EA00 + i));
            vault.claim(epochId, eph[i], stealth, proof, _sig(pks[i], vault, epochId, stealth));
            require(stealth.balance == denomination, "uniform");
            paid += denomination;
        }
        require(vault.totalClaimed() == paid, "totalClaimed");
        require(vault.accounted() == address(vault).balance, "conservation");
    }
}

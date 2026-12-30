// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// Attacker-perspective tests (BUG-HUNT-4, 2026-12-25). Written as post-fix
// assertions: on the pre-fix source the D1-D4 tests FAIL (that failure is the
// bug demonstration), after the fix they pass. Documented-limitation tests
// assert current behaviour and pass both ways; they are labelled as such.

import {VeilVault} from "../src/VeilVault.sol";
import {VeilBeacon, VeilBeaconProxy} from "../src/VeilBeacon.sol";
import {VeilLauncher, VeilConfig} from "../src/VeilLauncher.sol";
import {VeilLauncherFactory, VeilVaultFactory} from "../src/VeilFactories.sol";
import {
    CreateTaxTokenParams, CreatorBuyParams, Distribution, DistributionTarget,
    FeeConfig, FeeConfigVault,
    FeeSlotType, LauncherRecord, GraduationFloorParams, GraduationFloorResult
} from "../src/FlapTypes.sol";

interface AtkVm {
    function prank(address) external;
    function deal(address, uint256) external;
    function warp(uint256) external;
    function expectRevert() external;
    function sign(uint256, bytes32) external returns (uint8, bytes32, bytes32);
    function addr(uint256) external returns (address);
    function etch(address, bytes calldata) external;
    function store(address, bytes32, bytes32) external;
    function chainId(uint256) external;
    function recordLogs() external;
    function getRecordedLogs() external returns (AtkLog[] memory);
}
struct AtkLog { bytes32[] topics; bytes data; address emitter; }
AtkVm constant avm = AtkVm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

contract AtkERC20 {
    uint8 public decimals = 18;
    function setDecimals(uint8 d) external { decimals = d; }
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

/// @dev 10% fee on every transfer/transferFrom (sender debited in full).
contract AtkFeeERC20 is AtkERC20 {
    function transfer(address to, uint256 amount) external override returns (bool) {
        require(balanceOf[msg.sender] >= amount, "bal");
        balanceOf[msg.sender] -= amount; balanceOf[to] += amount * 90 / 100; return true;
    }
    function transferFrom(address from, address to, uint256 amount) external override returns (bool) {
        require(balanceOf[from] >= amount, "bal");
        require(allowance[from][msg.sender] >= amount, "allow");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount; balanceOf[to] += amount * 90 / 100; return true;
    }
}

interface IAtkHook { function reenterClaim() external; }

/// @dev Tax-token stand-in whose transfer hooks back into the recipient.
contract AtkHookERC20 is AtkERC20 {
    address public hookTarget;
    bool public armed;
    function arm(address target) external { hookTarget = target; armed = true; }
    function transfer(address to, uint256 amount) external override returns (bool) {
        require(balanceOf[msg.sender] >= amount, "bal");
        balanceOf[msg.sender] -= amount; balanceOf[to] += amount;
        if (armed && to == hookTarget) {
            armed = false;
            IAtkHook(to).reenterClaim();
        }
        return true;
    }
}

/// @notice Mock Portal; optionally reenters the launcher mid-launchTaxTokenV2
///         (mode 1 = launch() again, mode 2 = cancel() as guardian).
///         Deliberately does NOT enforce salt uniqueness on launch, to test
///         the launcher's own guard rather than the Portal's.
contract AtkGuardianReenterer {
    function attackCancel(address launcher) external { VeilLauncher(payable(launcher)).cancel(); }
}
contract AtkPortal {
    uint256 public constant SALT_LOCK_FEE = 0.005 ether;
    mapping(address => LauncherRecord) public records;
    address public lastToken;
    address public lastVault;
    uint256 public launchCalls;
    uint8 public reenterMode;
    bool public reentrySucceeded;
    bool public hookToken;
    address public guardianHelper;
    // BUG-HUNT-12A: simulate a Portal/pool that shortchanges the creator
    // buy (ignoring minOutputAmount) to prove the launcher's own floor.
    bool public zeroPool; // FINAL-A: Portal returning a zero pool
    function setZeroPool(bool z) external { zeroPool = z; }
    uint256 public boughtOverride;
    bool public useBoughtOverride;
    uint256 public lastMinOutput;
    function setBoughtOverride(uint256 amount) external { boughtOverride = amount; useBoughtOverride = true; }
    function setGuardianHelper(address g) external { guardianHelper = g; }

    function setReenterMode(uint8 m) external { reenterMode = m; }
    function setHookToken(bool h) external { hookToken = h; }
    function lockSalt(bytes32, uint8) external payable { require(msg.value == SALT_LOCK_FEE, "fee"); }
    function newLauncher(address factory, bytes calldata data) external payable returns (address launcher) {
        launcher = VeilLauncherFactory(factory).newLauncher{value: msg.value}(msg.sender, data);
        records[launcher] = LauncherRecord({launcherFactory: factory});
    }
    function getLauncher(address launcher) external view returns (LauncherRecord memory) { return records[launcher]; }
    function launchQuoteConfig(uint8, address quoteToken) external pure returns (bool, uint256) {
        return (true, quoteToken == address(0) ? 600 ether : 1 ether);
    }
    function graduationFloorV2(GraduationFloorParams calldata p) external pure returns (GraduationFloorResult memory r) {
        r.quoteUsdWad = p.poolQuote * p.quotePriceUsd / 1 ether;
        r.createFloorUsdWad = 750 ether * p.totalSupply / p.poolToken;
        r.meetsCreateFloor = r.quoteUsdWad >= r.createFloorUsdWad;
    }
    function launchTaxTokenV2(CreateTaxTokenParams calldata p, Distribution calldata d, CreatorBuyParams calldata buy)
        external payable returns (address token, address pool)
    {
        launchCalls += 1;
        lastMinOutput = buy.minOutputAmount;
        if (reenterMode == 1 && launchCalls == 1) {
            try VeilLauncher(payable(msg.sender)).launch() { reentrySucceeded = true; } catch {}
        } else if (reenterMode == 2 && launchCalls == 1) {
            try AtkGuardianReenterer(guardianHelper).attackCancel(msg.sender) { reentrySucceeded = true; } catch {}
        }
        if (p.quoteToken != address(0)) {
            require(AtkERC20(p.quoteToken).transferFrom(msg.sender, address(this), p.poolQuote + p.creatorBuyQuote), "pull");
        }
        AtkERC20 t = hookToken ? AtkERC20(address(new AtkHookERC20())) : new AtkERC20();
        token = address(t);
        pool = zeroPool ? address(0)
            : address(uint160(uint256(keccak256(abi.encode(p.salt, "pool", launchCalls)))));
        if (p.creatorBuyQuote > 0) {
            // Live v10 bought 449,436.796 / 1,000,000 supply (44.94%).
            t.mint(msg.sender, useBoughtOverride ? boughtOverride : p.totalSupply * 449 / 1000);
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

/// @dev Deploys the factory pair with CREATE-address prediction internally.
contract AtkFactoryHelper {
    function deploy(address portal, address guardian)
        external returns (VeilVaultFactory vaultFactory, VeilLauncherFactory launcherFactory)
    {
        address predicted = address(uint160(uint256(keccak256(abi.encodePacked(
            bytes1(0xd6), bytes1(0x94), address(this), bytes1(uint8(2)))))));
        vaultFactory = new VeilVaultFactory(portal, guardian, predicted);
        launcherFactory = new VeilLauncherFactory(portal, guardian, address(vaultFactory));
        require(address(launcherFactory) == predicted, "prediction");
    }
}

contract AtkClaimReenterer {
    VeilVault public vault;
    uint256 public epochId;
    address public ephemeral;
    bytes32[] public proof;
    bytes public sig;
    bool public armed;
    bool public claimReentrySucceeded;
    bool public syncReentrySucceeded;
    function arm(VeilVault v, uint256 e, address eph, bytes32[] calldata p, bytes calldata s) external {
        vault = v; epochId = e; ephemeral = eph; sig = s; armed = true;
        delete proof;
        for (uint256 i = 0; i < p.length; ++i) proof.push(p[i]);
    }
    receive() external payable {
        if (!armed) return;
        armed = false;
        try vault.claim(epochId, ephemeral, address(this), proof, sig) { claimReentrySucceeded = true; } catch {}
        try vault.sync() { syncReentrySucceeded = true; } catch {}
    }
}

contract AtkRefunder {
    VeilLauncher public launcher;
    bool public armed;
    bool public refundReentrySucceeded;
    bool public contributeReentrySucceeded;
    function join(VeilLauncher l) external payable { launcher = l; l.contribute{value: msg.value}(); }
    function attackRefund() external { armed = true; launcher.refund(); }
    receive() external payable {
        if (!armed) return;
        armed = false;
        try launcher.refund() { refundReentrySucceeded = true; } catch {}
        try launcher.contribute{value: 0.1 ether}() { contributeReentrySucceeded = true; } catch {}
    }
}

contract AtkContributor {
    VeilLauncher public launcher;
    bool public reentrySucceeded;
    function join(VeilLauncher l) external payable { launcher = l; l.contribute{value: msg.value}(); }
    function claim() external { launcher.claimContributor(); }
    function reenterClaim() external {
        try launcher.claimContributor() { reentrySucceeded = true; } catch {}
    }
}

/// @dev Hook-bearing quote (ERC777-style): transferFrom callbacks the
///      contributor, who re-enters contributeQuote mid-measurement (BUG-C1).
contract AtkHookQuote is AtkERC20 {
    address public callback;
    bool public armed;
    function arm(address cb) external { callback = cb; armed = true; }
    function transferFrom(address from, address to, uint256 amount) external override returns (bool) {
        require(balanceOf[from] >= amount, "bal");
        require(allowance[from][msg.sender] >= amount, "allow");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount; balanceOf[to] += amount;
        if (armed) { armed = false; AtkQuoteAttacker(callback).reenter(); }
        return true;
    }
}
contract AtkQuoteAttacker {
    VeilLauncher public launcher;
    bool public reentrySucceeded;
    function join(VeilLauncher l, AtkERC20 q, uint256 amount) external {
        launcher = l; q.approve(address(l), type(uint256).max);
        l.contributeQuote(amount);
    }
    function reenter() external {
        try launcher.contributeQuote(400 ether) { reentrySucceeded = true; } catch {}
    }
}

/// @dev Contract wallet that rejects plain native transfers (refund lock case).
contract AtkRejectingWallet {
    VeilLauncher public launcher;
    function join(VeilLauncher l) external payable { launcher = l; l.contribute{value: msg.value}(); }
    function refund() external { launcher.refund(); }
    function refundTo(address r) external { launcher.refundTo(r); }
    function claimTo(address r) external { launcher.claimContributorTo(r); }
    receive() external payable { revert("no plain transfers"); }
}


/// @dev BUG-HUNT-10 weird ERC20: mode 1 true-noop, 2 partial 50%,
///      3 extra-debit 110%, 4 false-on-success; balanceOf can revert.
contract AtkWeirdERC20 {
    uint8 public decimals = 18;
    uint8 public mode;
    bool public balanceReverts;
    mapping(address => uint256) public balanceOfMap;
    mapping(address => mapping(address => uint256)) public allowance;
    function setMode(uint8 m) external { mode = m; }
    function setBalanceReverts(bool b) external { balanceReverts = b; }
    function mint(address to, uint256 amount) external { balanceOfMap[to] += amount; }
    function burn(address from, uint256 amount) external { balanceOfMap[from] -= amount; }
    function balanceOf(address a) external view returns (uint256) {
        require(!balanceReverts, "paused");
        return balanceOfMap[a];
    }
    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount; return mode != 4;
    }
    function _move(address from, address to, uint256 amount) internal returns (bool) {
        if (mode == 1) return true; // true but nothing moves
        uint256 debit = mode == 3 ? amount * 110 / 100 : amount;
        uint256 credit = mode == 2 ? amount / 2 : amount;
        require(balanceOfMap[from] >= debit, "bal");
        balanceOfMap[from] -= debit; balanceOfMap[to] += credit;
        return mode != 4;
    }
    function transfer(address to, uint256 amount) external returns (bool) {
        return _move(msg.sender, to, amount);
    }
    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(allowance[from][msg.sender] >= amount, "allow");
        allowance[from][msg.sender] -= amount;
        return _move(from, to, amount);
    }
}

contract VeilAttackTest {
    AtkPortal portal;
    VeilVaultFactory vaultFactory;
    VeilLauncherFactory launcherFactory;
    address creator = address(0xC0DE01);
    address guardian = address(0xC0DE02);
    address alice = address(0xC0DE03);
    address operator = address(0xC0DE04);

    function setUp() public {
        portal = new AtkPortal();
        (vaultFactory, launcherFactory) = new AtkFactoryHelper().deploy(address(portal), guardian);
        avm.deal(creator, 1000 ether);
        avm.deal(alice, 1000 ether);
        avm.deal(operator, 100 ether);
        avm.deal(address(this), 1000 ether);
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
        c.name = "Veil Atk"; c.symbol = "VEIL"; c.meta = "bafkrei-test";
        c.saltHex = _hex(salt); c.targetRaise = target;
        c.saleDays = 1; c.claimDays = 7; c.operator = operator;
    }
    function _launch(bytes32 salt, uint256 target) internal returns (VeilLauncher launcher, VeilVault vault) {
        avm.prank(creator);
        launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(_config(salt, target)))));
        avm.prank(alice);
        launcher.contribute{value: target}();
        require(launcher.launched(), "launched");
        vault = VeilVault(payable(portal.lastVault()));
    }
    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }
    function _tree16(VeilVault vault, uint256 epochId, uint256 basePk, uint256 idx)
        internal returns (bytes32 root, bytes32[] memory proof, address[] memory eph, uint256[] memory pks)
    {
        eph = new address[](16); pks = new uint256[](16);
        bytes32[] memory level = new bytes32[](16);
        for (uint256 i = 0; i < 16; ++i) {
            pks[i] = basePk + i; eph[i] = avm.addr(pks[i]);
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
        (uint8 v, bytes32 r, bytes32 s) = avm.sign(pk, vault.claimDigest(epochId, stealth));
        return abi.encodePacked(r, s, v);
    }
    function _fundedEpoch(bytes32 salt, uint256 revenue, uint256 denomination)
        internal returns (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof0)
    {
        (, vault) = _launch(salt, 3 ether);
        (bool ok,) = address(vault).call{value: revenue}("");
        require(ok, "fund");
        epochId = vault.epochCount() + 1;
        bytes32 root;
        (root, proof0, eph, pks) = _tree16(vault, epochId, 0xA11CE, 0);
        avm.prank(operator);
        require(vault.openEpoch(root, keccak256("leaf-list"), denomination, 16) == epochId, "epoch id");
    }

    // ---- D1: operator == guardian collapses the veto check ----
    function test_atk_operatorEqualsGuardianRejected() public {
        VeilConfig memory c = _config(keccak256("opguard"), 3 ether);
        c.operator = guardian;
        avm.prank(creator);
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
    }

    // ---- D2: reentrant launch()/cancel() during Portal callback ----
    function _evilSetup(uint8 mode) internal returns (AtkPortal p2, VeilLauncher launcher) {
        p2 = new AtkPortal();
        p2.setReenterMode(mode);
        // Guardian is a contract the portal calls back into, so cancel()
        // reentry is privileged and must fail on the launching guard.
        AtkGuardianReenterer g = new AtkGuardianReenterer();
        p2.setGuardianHelper(address(g));
        (, VeilLauncherFactory lf2) = new AtkFactoryHelper().deploy(address(p2), address(g));
        avm.prank(creator);
        launcher = VeilLauncher(payable(p2.newLauncher{value: 0.005 ether}(
            address(lf2), abi.encode(_config(keccak256(abi.encode("evil", mode)), 3 ether)))));
    }
    function test_atk_reentrantLaunchBlocked() public {
        (AtkPortal p2, VeilLauncher launcher) = _evilSetup(1);
        avm.prank(alice);
        launcher.contribute{value: 3 ether}();
        require(launcher.launched(), "launched once");
        require(!p2.reentrySucceeded(), "reentrant launch must revert");
        require(p2.launchCalls() == 1, "exactly one Portal launch");
    }
    function test_atk_reentrantCancelDuringLaunchBlocked() public {
        (AtkPortal p2, VeilLauncher launcher) = _evilSetup(2);
        avm.prank(alice);
        launcher.contribute{value: 3 ether}();
        require(launcher.launched() && !launcher.cancelled(), "not launched+cancelled");
        require(!p2.reentrySucceeded(), "cancel during launch must revert");
    }

    // ---- D3: beacon upgrade to a codeless address ----
    function test_atk_upgradeToEoaRejected() public {
        avm.prank(guardian);
        avm.expectRevert();
        vaultFactory.upgradeVaultImplementation(address(0xE0A));
        avm.prank(guardian);
        avm.expectRevert();
        launcherFactory.upgradeLauncherImplementation(address(0xE0A));
        // A real contract still upgrades fine.
        VeilVault impl = new VeilVault();
        avm.prank(guardian);
        vaultFactory.upgradeVaultImplementation(address(impl));
        require(vaultFactory.beacon().implementation() == address(impl), "upgraded");
    }

    // ---- D4: guardian veto must not burn the rolling-window quota ----
    function test_atk_vetoRestoresWindowQuota() public {
        (VeilVault vault, uint256 epochId,,,) = _fundedEpoch(keccak256("vetoquota"), 20 ether, 0.2 ether);
        require(vault.windowSpent() == 3.2 ether, "quota spent on open");
        avm.prank(guardian);
        vault.vetoEpoch(epochId);
        require(vault.unallocated() == 20 ether, "reserve returned");
        require(vault.windowSpent() == 0, "veto restores window quota");
        // Operator can re-open a corrected epoch at full size after the
        // 12h veto cooldown (BUG-HUNT-6 anti-flood).
        (bytes32 root,,,) = _tree16(vault, 2, 0xB0B, 0);
        avm.warp(block.timestamp + 12 hours + 1);
        avm.prank(operator);
        vault.openEpoch(root, keccak256("list2"), 0.2 ether, 16);
        require(vault.windowSpent() == 3.2 ether, "re-open counts once");
    }

    // ---- Defended: claim payout reentrancy (native recipient) ----
    function test_atk_claimReentrancySinglePayment() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("claimre"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days + 1);
        AtkClaimReenterer r = new AtkClaimReenterer();
        bytes memory sig = _sig(pks[0], vault, epochId, address(r));
        r.arm(vault, epochId, eph[0], proof, sig);
        // BUG-HUNT-13B: code-bearing stealth recipients are rejected
        // outright, so native-payout recipient reentrancy is unreachable;
        // the nonReentrant lock still guards ERC20-quote hook reentry.
        avm.expectRevert();
        vault.claim(epochId, eph[0], address(r), proof, sig);
        require(address(r).balance == 0, "contract stealth unpaid");
        require(!r.claimReentrySucceeded() && !r.syncReentrySucceeded(), "reentry blocked");
        address stealth = address(0x57EA19);
        vault.claim(epochId, eph[0], stealth, proof, _sig(pks[0], vault, epochId, stealth));
        require(stealth.balance == 0.2 ether, "paid exactly once");
        require(vault.accounted() == address(vault).balance, "conservation");
    }

    // ---- Defended: refund reentrancy ----
    function test_atk_refundReentrancySingle() public {
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("refundre"), 4 ether)))));
        AtkRefunder r = new AtkRefunder();
        r.join{value: 0.5 ether}(launcher);
        avm.prank(creator);
        launcher.cancel();
        r.attackRefund();
        require(address(r).balance == 0.5 ether, "refunded exactly once");
        require(!r.refundReentrySucceeded() && !r.contributeReentrySucceeded(), "reentry blocked");
    }

    // ---- Defended: contributor-claim reentrancy via token transfer hook ----
    function test_atk_contributorClaimReentrancySingle() public {
        portal.setHookToken(true);
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("contribre"), 3 ether)))));
        AtkContributor c = new AtkContributor();
        c.join{value: 1 ether}(launcher);
        avm.prank(alice);
        launcher.contribute{value: 2 ether}();
        require(launcher.launched(), "launched");
        AtkHookERC20 token = AtkHookERC20(launcher.token());
        uint256 alloc = launcher.contributorAllocation(address(c));
        require(alloc > 0, "allocation");
        token.arm(address(c));
        c.claim();
        require(token.balanceOf(address(c)) == alloc, "allocation exactly once");
        require(!c.reentrySucceeded(), "reentry blocked");
    }

    // ---- Defended: Merkle proof extension / cross-epoch leaf ----
    function test_atk_merkleExtensionAndCrossEpoch() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("merkle"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA17);
        // Extended proof (extra fold) must not verify.
        bytes32[] memory ext = new bytes32[](5);
        for (uint256 i = 0; i < 4; ++i) ext[i] = proof[i];
        ext[4] = bytes32(uint256(0xDEAD));
        bytes memory sig = _sig(pks[0], vault, epochId, stealth);
        avm.expectRevert();
        vault.claim(epochId, eph[0], stealth, ext, sig);
        // Truncated proof must not verify.
        bytes32[] memory trunc = new bytes32[](3);
        for (uint256 i = 0; i < 3; ++i) trunc[i] = proof[i];
        avm.expectRevert();
        vault.claim(epochId, eph[0], stealth, trunc, sig);
        // Genuine claim still works exactly once.
        vault.claim(epochId, eph[0], stealth, proof, sig);
        require(stealth.balance == 0.2 ether, "genuine claim paid");
    }

    // ---- Operator bound: root with 1 real leaf but leafCount declared 16 ----
    function test_atk_singleLeafRootDeclared16Bounded() public {
        (, VeilVault vault) = _launch(keccak256("singleleaf"), 3 ether);
        (bool ok,) = address(vault).call{value: 20 ether}("");
        require(ok, "fund");
        uint256 pk = 0x5010;
        address eph = avm.addr(pk);
        bytes32 root = vault.leafOf(1, eph); // one-leaf tree, empty proof
        avm.prank(operator);
        uint256 epochId = vault.openEpoch(root, keccak256("list"), 0.2 ether, 16);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA18);
        // BUG-HUNT-9: proof depth (0) != ceil(log2(16))=4, fake anonymity
        // set now pays nobody; guardian emergency-closes in challenge aftermath.
        bytes memory sig0 = _sig(pk, vault, epochId, stealth);
        avm.expectRevert();
        vault.claim(epochId, eph, stealth, new bytes32[](0), sig0);
        require(stealth.balance == 0, "fake anonymity set pays nobody");
        // Nobody else can claim against this root.
        uint256 pk2 = 0x5011;
        bytes memory sig2 = _sig(pk2, vault, epochId, stealth);
        avm.expectRevert();
        vault.claim(epochId, avm.addr(pk2), stealth, new bytes32[](0), sig2);
        // Unclaimed reserve returns at close; operator gained no extra.
        avm.warp(block.timestamp + 7 days + 1);
        vault.closeEpoch(epochId);
        require(vault.unallocated() == 20 ether, "full reserve returned");
    }

    // ---- Defended: signature malleability / replay ----
    function test_atk_signatureMalleabilityAndReplay() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("sig"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA19);
        (uint8 v, bytes32 r, bytes32 s) = avm.sign(pks[0], vault.claimDigest(epochId, stealth));
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes memory highS = abi.encodePacked(r, bytes32(n - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        avm.expectRevert();
        vault.claim(epochId, eph[0], stealth, proof, highS);
        bytes memory badV = abi.encodePacked(r, s, uint8(29));
        avm.expectRevert();
        vault.claim(epochId, eph[0], stealth, proof, badV);
        // Replay of a genuine signature against a different epoch id fails
        // (digest + leaf + nullifier are all epoch-bound).
        bytes memory sig = abi.encodePacked(r, s, v);
        avm.expectRevert();
        vault.claim(epochId + 1, eph[0], stealth, proof, sig);
        vault.claim(epochId, eph[0], stealth, proof, sig);
        require(stealth.balance == 0.2 ether, "genuine sig paid once");
    }

    // ---- Defended: overflow + denomination table ----
    function test_atk_openEpochOverflowAndDenomTable() public {
        (, VeilVault vault) = _launch(keccak256("overflow"), 3 ether);
        (bool ok,) = address(vault).call{value: 20 ether}("");
        require(ok, "fund");
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 5e37, type(uint256).max / 5e37 + 1);
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 0.2 ether, type(uint256).max);
        require(vault.isStandardDenomination(1), "1");
        require(vault.isStandardDenomination(20), "20");
        require(vault.isStandardDenomination(5e17), "5e17");
        require(vault.isStandardDenomination(1 ether), "1 ether");
        require(!vault.isStandardDenomination(0), "0");
        require(!vault.isStandardDenomination(3), "3");
        require(!vault.isStandardDenomination(15), "15");
        require(!vault.isStandardDenomination(25e16), "2.5e17 tail");
        require(!vault.isStandardDenomination(101), "101");
    }

    // ---- Defended: donation mid-window does not raise the window cap ----
    function test_atk_donationDoesNotRaiseWindowCap() public {
        (VeilVault vault,,,,) = _fundedEpoch(keccak256("donate"), 20 ether, 0.2 ether);
        // windowBase=20, windowCap=10, spent=3.2. Donate 100 to inflate
        // unallocated; a budget-8 epoch passes the 25% epoch cap but must
        // still hit the fixed window cap (3.2+8 > 10).
        (bool ok,) = address(vault).call{value: 100 ether}("");
        require(ok, "donate");
        (bytes32 root,,,) = _tree16(vault, 2, 0xD0A7E, 0);
        avm.warp(block.timestamp + 1 days + 1); // past challenge serialisation
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(root, keccak256("list"), 0.5 ether, 16);
    }

    // ---- Boundaries: exact cap, claimStart, deadline, veto/close edges ----
    function test_atk_epochCapExactEqualityAndBoundaries() public {
        // revenue 12.8, budget 3.2 == exactly 25% cap: must pass.
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("bounds"), 12.8 ether, 0.2 ether);
        (,,,,, uint256 claimStart, uint256 deadline,) = vault.epochs(epochId);
        // Veto at claimStart-1 would work; at claimStart it must revert.
        avm.warp(claimStart);
        avm.prank(guardian);
        avm.expectRevert();
        vault.vetoEpoch(epochId);
        // Claim at exactly claimStart works.
        address stealth = address(0x57EA20);
        vault.claim(epochId, eph[0], stealth, proof, _sig(pks[0], vault, epochId, stealth));
        require(stealth.balance == 0.2 ether, "claim at claimStart");
        // Close at exactly deadline reverts; claim at deadline works; close after works.
        avm.warp(deadline);
        avm.expectRevert();
        vault.closeEpoch(epochId);
        (, bytes32[] memory proof1,,) = _tree16(vault, epochId, 0xA11CE, 1);
        address stealth2 = address(0x57EA21);
        vault.claim(epochId, eph[1], stealth2, proof1, _sig(pks[1], vault, epochId, stealth2));
        require(stealth2.balance == 0.2 ether, "claim at deadline");
        avm.warp(deadline + 1);
        vault.closeEpoch(epochId);
        require(vault.unallocated() == 12.8 ether - 0.4 ether, "close after deadline");
    }

    // ---- Tax accounting: reserve shortfall, no overpay, conservation ----
    function test_atk_shortfallConservationNoOverpay() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks,) =
            _fundedEpoch(keccak256("shortfall"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days + 1);
        // Simulate quote balance collapse (rebasing/confiscation) to 0.5 ether.
        avm.deal(address(vault), 0.5 ether);
        uint256 paid;
        for (uint256 i = 0; i < 16; ++i) {
            (, bytes32[] memory proof,,) = _tree16(vault, epochId, 0xA11CE, i);
            address stealth = address(uint160(0x57EB00 + i));
            try vault.claim(epochId, eph[i], stealth, proof, _sig(pks[i], vault, epochId, stealth)) {
                paid += 0.2 ether;
                require(stealth.balance == 0.2 ether, "full denomination or revert");
            } catch {
                require(stealth.balance == 0, "failed claim pays nothing");
            }
            require(vault.accounted() == address(vault).balance, "conservation each step");
        }
        require(paid == 0.4 ether, "only real balance paid out");
        require(address(vault).balance == 0.1 ether, "dust remains, not invented");
    }

    // ---- Privilege matrix ----
    function test_atk_privilegeMatrix() public {
        (VeilVault vault, uint256 epochId,,,) = _fundedEpoch(keccak256("priv"), 20 ether, 0.2 ether);
        // Operator cannot veto; guardian cannot open; stranger can do neither.
        avm.prank(operator);
        avm.expectRevert();
        vault.vetoEpoch(epochId);
        avm.prank(guardian);
        avm.expectRevert();
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 0.2 ether, 16);
        avm.prank(alice);
        avm.expectRevert();
        vault.vetoEpoch(epochId);
        // Non-hub cannot create launchers/vaults.
        avm.prank(alice);
        avm.expectRevert();
        launcherFactory.newLauncher(creator, abi.encode(_config(keccak256("priv2"), 3 ether)));
        avm.prank(alice);
        avm.expectRevert();
        vaultFactory.newVault(address(0x1234), creator, 0, "");
        // Initialize-once on the live proxy and on a fresh implementation.
        avm.expectRevert();
        vault.initialize(address(1), address(0), address(2), operator, guardian, 7 days);
        VeilVault impl = new VeilVault();
        avm.expectRevert();
        impl.initialize(address(1), address(0), address(2), operator, guardian, 7 days);
        // Stranger cannot upgrade either beacon.
        avm.prank(alice);
        avm.expectRevert();
        vaultFactory.upgradeVaultImplementation(address(impl));
        avm.prank(operator);
        avm.expectRevert();
        launcherFactory.upgradeLauncherImplementation(address(impl));
    }


    // ---- E1 (BUG-HUNT-5): balance recovery must not double-count ----
    // Collapse creates reserveShortfall; recovery credited in full to
    // unallocated (pre-fix) leaves phantom unallocated > accounted and
    // inflates the %-of-unallocated caps on future revenue.
    function test_atk5_syncRecoveryOffsetsShortfall() public {
        (VeilVault vault,,,,) = _fundedEpoch(keccak256("phantom"), 20 ether, 0.2 ether);
        require(vault.unallocated() == 16.8 ether, "reserved 3.2");
        avm.deal(address(vault), 2 ether); // collapse
        vault.sync();
        require(vault.unallocated() == 0 && vault.reserveShortfall() == 1.2 ether, "shortfall");
        avm.deal(address(vault), 20 ether); // full recovery
        vault.sync();
        require(vault.reserveShortfall() == 0, "shortfall offset first");
        require(vault.unallocated() == 16.8 ether, "no phantom unallocated");
        require(vault.unallocated() <= vault.accounted(), "unallocated within accounted");
        require(vault.accounted() == address(vault).balance, "conservation");
    }

    // ---- E2: ephemeral/stealth reuse links claims with certainty ----
    function test_atk5_ephemeralAndStealthReuseRejected() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("reuse"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EC01);
        vault.claim(epochId, eph[0], stealth, proof, _sig(pks[0], vault, epochId, stealth));
        // Epoch 2 reusing the same ephemeral set (builder laziness / sybil
        // operator recycling keys): eph[0] already claimed, must revert
        // even to a fresh stealth.
        (bytes32 root2, bytes32[] memory proof2_0,,) = _tree16(vault, 2, 0xA11CE, 0);
        avm.prank(operator);
        vault.openEpoch(root2, keccak256("list2"), 0.2 ether, 16);
        // Absolute warp: via_ir may cache block.timestamp across cheatcodes.
        (,,,,, uint256 claimStart2,,) = vault.epochs(2);
        avm.warp(claimStart2 + 1);
        address fresh = address(0x57EC02);
        bytes memory sigReuse = _sig(pks[0], vault, 2, fresh);
        avm.expectRevert();
        vault.claim(2, eph[0], fresh, proof2_0, sigReuse);
        // Fresh ephemeral but recycled stealth recipient: linked, revert.
        (, bytes32[] memory proof2_1,,) = _tree16(vault, 2, 0xA11CE, 1);
        bytes memory sigStealth = _sig(pks[1], vault, 2, stealth);
        avm.expectRevert();
        vault.claim(2, eph[1], stealth, proof2_1, sigStealth);
        // Stealth == ephemeral / operator / vault itself: never fresh.
        bytes memory sigSelf = _sig(pks[1], vault, 2, eph[1]);
        avm.expectRevert();
        vault.claim(2, eph[1], eph[1], proof2_1, sigSelf);
        bytes memory sigOp = _sig(pks[1], vault, 2, operator);
        avm.expectRevert();
        vault.claim(2, eph[1], operator, proof2_1, sigOp);
        bytes memory sigVault = _sig(pks[1], vault, 2, address(vault));
        avm.expectRevert();
        vault.claim(2, eph[1], address(vault), proof2_1, sigVault);
        // Legit fresh pair still claims.
        vault.claim(2, eph[1], fresh, proof2_1, _sig(pks[1], vault, 2, fresh));
        require(fresh.balance == 0.2 ether, "fresh claim paid");
    }

    // ---- E3: one epoch in challenge at a time (veto-flood / hide-the-rug) ----
    function test_atk5_challengeSerialised() public {
        (VeilVault vault, uint256 epochId,,,) = _fundedEpoch(keccak256("serial"), 20 ether, 0.2 ether);
        (bytes32 root2,,,) = _tree16(vault, 2, 0xB0B, 0);
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(root2, keccak256("list2"), 0.2 ether, 16);
        // Veto starts a 12h cooldown (BUG-HUNT-6 anti-flood), then frees.
        avm.prank(guardian);
        vault.vetoEpoch(epochId);
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(root2, keccak256("list2"), 0.2 ether, 16);
        avm.warp(block.timestamp + 12 hours + 1);
        avm.prank(operator);
        vault.openEpoch(root2, keccak256("list2"), 0.2 ether, 16);
        // Next epoch waits out this challenge period, then opens.
        (bytes32 root3,,,) = _tree16(vault, 3, 0xC0C, 0);
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(root3, keccak256("list3"), 0.2 ether, 16);
        avm.warp(block.timestamp + 1 days + 1);
        avm.prank(operator);
        vault.openEpoch(root3, keccak256("list3"), 0.2 ether, 16);
    }

    // ---- E4: guardian rotates lost/compromised operator (and itself) ----
    function test_atk5_guardianRotatesOperator() public {
        (VeilVault vault, uint256 epochId,,,) = _fundedEpoch(keccak256("rotate"), 20 ether, 0.2 ether);
        address newOperator = address(0xC0DE05);
        avm.prank(alice);
        avm.expectRevert();
        vault.rotateOperator(newOperator);
        avm.prank(operator);
        avm.expectRevert();
        vault.rotateOperator(newOperator);
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateOperator(guardian);
        address launcherAddr = vault.launcher();
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateOperator(launcherAddr);
        avm.prank(guardian);
        vault.rotateOperator(newOperator);
        require(vault.operator() == newOperator, "rotated");
        // Old operator can no longer open; new operator can (after challenge).
        avm.warp(block.timestamp + 1 days + 1);
        (bytes32 root2,,,) = _tree16(vault, 2, 0xB0B, 0);
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(root2, keccak256("list2"), 0.2 ether, 16);
        avm.prank(newOperator);
        uint256 epoch2 = vault.openEpoch(root2, keccak256("list2"), 0.2 ether, 16);
        // Guardian self-rotation: old guardian loses veto, new guardian has it.
        address newGuardian = address(0xC0DE06);
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateGuardian(newOperator);
        avm.prank(guardian);
        vault.rotateGuardian(newGuardian); // propose only (two-step)
        require(vault.guardian() == guardian && vault.pendingGuardian() == newGuardian, "pending");
        avm.prank(alice);
        avm.expectRevert();
        vault.acceptGuardian();
        avm.prank(newGuardian);
        vault.acceptGuardian();
        require(vault.guardian() == newGuardian && vault.pendingGuardian() == address(0), "accepted");
        avm.prank(guardian);
        avm.expectRevert();
        vault.vetoEpoch(epoch2);
        avm.prank(newGuardian);
        vault.vetoEpoch(epoch2);
        require(epochId == 1 && epoch2 == 2, "epochs");
    }

    // ---- Documented limitation: fee-on-transfer quote can never launch ----
    // contributeQuote caps the NOMINAL amount at the remaining gap but credits
    // only the received amount, so with a fee quote the gap shrinks
    // asymptotically and raised never equals targetRaise. Funds stay
    // refundable (refund itself is fee'd again). A fee quote is therefore
    // unusable end-to-end, which also makes fee-shortchanged claims
    // unreachable through the normal launch path.
    function test_atk_feeQuoteCannotLaunch_documented() public {
        AtkFeeERC20 fee = new AtkFeeERC20();
        fee.mint(alice, 100_000 ether);
        VeilConfig memory c = _config(keccak256("feequote"), 1800 ether);
        c.quoteToken = address(fee);
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(c))));
        avm.prank(alice);
        fee.approve(address(launcher), 100_000 ether);
        avm.prank(alice);
        launcher.contributeQuote(1800 ether); // nominal == target, credits 1620
        require(launcher.raised() == 1620 ether && !launcher.launched(), "gap remains");
        avm.prank(alice);
        launcher.contributeQuote(180 ether); // nominal == gap, credits 162
        require(launcher.raised() == 1782 ether && !launcher.launched(), "gap shrinks, never closes");
        // Exit path still works: cancel + refund (refund transfer fee'd again).
        avm.prank(creator);
        launcher.cancel();
        uint256 before = fee.balanceOf(alice);
        avm.prank(alice);
        launcher.refund();
        require(fee.balanceOf(alice) - before == 1782 ether * 90 / 100, "documented: refund fee'd");
    }

    // ---- F1 (BUG-HUNT-6): role-address collisions brick veto/epochs ----
    // guardian == launcher/vault/token can never call veto/rotate; operator
    // == vault/token can never open; creator == guardian collapses cancel+
    // veto+upgrade into one party. All must revert at creation/initialize.
    function test_atk6_roleCollisionsRejected() public {
        avm.deal(guardian, 10 ether);
        // creator == guardian at factory creation
        avm.prank(guardian);
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(_config(keccak256("f1a"), 3 ether)));
        // operator == hub / vaultFactory in config
        VeilConfig memory c = _config(keccak256("f1b"), 3 ether);
        c.operator = address(portal);
        avm.prank(creator);
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
        c.operator = address(vaultFactory);
        avm.prank(creator);
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
        // Direct vault initialize collisions (fresh proxy-less impl is locked,
        // so exercise via a beacon proxy through the factory path is complex;
        // rotate guards cover the live-vault half):
        (VeilVault vault,,,,) = _fundedEpoch(keccak256("f1c"), 20 ether, 0.2 ether);
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateOperator(address(vault));
        address taxToken = vault.taxToken();
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateOperator(taxToken);
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateGuardian(address(vault));
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateGuardian(taxToken);
    }

    // ---- F2: ephemeral/stealth equal to token/role addresses ----
    function test_atk6_ephemeralStealthTokenRejected() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof0) =
            _fundedEpoch(keccak256("f2"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA17);
        // stealth == tax token: funds would lock inside the token contract
        address taxToken = vault.taxToken();
        bytes memory sigToken = _sig(pks[0], vault, epochId, taxToken);
        avm.expectRevert();
        vault.claim(epochId, eph[0], taxToken, proof0, sigToken);
        vault.claim(epochId, eph[0], stealth, proof0, _sig(pks[0], vault, epochId, stealth));
        require(stealth.balance == 0.2 ether, "normal claim still works");
    }

    // Ephemeral == operator with a valid proof AND valid operator signature:
    // pre-fix this paid out and named the operator as claimant in calldata.
    function test_atk6_ephemeralEqualsOperatorRejected() public {
        uint256 opPk = 0x09E7A70;
        address opAddr = avm.addr(opPk);
        VeilConfig memory c = _config(keccak256("f2b"), 3 ether);
        c.operator = opAddr;
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(c))));
        avm.prank(alice);
        launcher.contribute{value: 3 ether}();
        VeilVault vault = VeilVault(payable(portal.lastVault()));
        (bool ok,) = address(vault).call{value: 20 ether}("");
        require(ok, "fund");
        // Tree of 16 where leaf 0 is the operator itself.
        bytes32[] memory level = new bytes32[](16);
        level[0] = vault.leafOf(1, opAddr);
        for (uint256 i = 1; i < 16; ++i) level[i] = vault.leafOf(1, avm.addr(0xF200 + i));
        bytes32[] memory proof = new bytes32[](4);
        uint256 pos = 0;
        bytes32[] memory cur = level;
        for (uint256 depth = 0; depth < 4; ++depth) {
            proof[depth] = cur[pos ^ 1];
            bytes32[] memory next = new bytes32[](cur.length / 2);
            for (uint256 i = 0; i < next.length; ++i) next[i] = _pair(cur[i * 2], cur[i * 2 + 1]);
            cur = next; pos /= 2;
        }
        avm.prank(opAddr);
        vault.openEpoch(cur[0], keccak256("list"), 0.2 ether, 16);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA18);
        bytes memory sigOp = _sig(opPk, vault, 1, stealth);
        avm.expectRevert();
        vault.claim(1, opAddr, stealth, proof, sigOp);
        require(stealth.balance == 0, "operator-as-ephemeral paid nothing");
    }

    // ---- F3: contract-wallet contributor refund/claim redirection ----
    function test_atk6_rejectingWalletRefundTo() public {
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("f3"), 3 ether)))));
        AtkRejectingWallet wallet = new AtkRejectingWallet();
        wallet.join{value: 1 ether}(launcher);
        avm.prank(creator);
        launcher.cancel();
        avm.expectRevert();
        wallet.refund(); // plain transfer rejected: pre-fix this locked forever
        uint256 before = alice.balance;
        wallet.refundTo(alice);
        require(alice.balance - before == 1 ether, "refund redirected in full");
        // Zero recipient rejected; double refund rejected.
        avm.expectRevert();
        wallet.refundTo(address(0));
    }


    // ---- F2b: cross-kind beacon upgrade rejected both ways ----
    function test_atk6_crossKindUpgradeRejected() public {
        VeilLauncher launcherImpl = new VeilLauncher();
        avm.prank(guardian);
        avm.expectRevert();
        vaultFactory.upgradeVaultImplementation(address(launcherImpl));
        VeilVault vaultImpl = new VeilVault();
        avm.prank(guardian);
        avm.expectRevert();
        launcherFactory.upgradeLauncherImplementation(address(vaultImpl));
        // Correct kind still upgrades.
        avm.prank(guardian);
        launcherFactory.upgradeLauncherImplementation(address(launcherImpl));
        require(launcherFactory.beacon().implementation() == address(launcherImpl), "launcher upgraded");
    }

    // ---- F6: rotateOperator auto-vetoes the pending challenge epoch ----
    function test_atk6_rotateOperatorAutoVetoes() public {
        (VeilVault vault, uint256 epochId,,,) = _fundedEpoch(keccak256("autoveto"), 20 ether, 0.2 ether);
        address newOperator = address(0xC0DE07);
        avm.prank(guardian);
        vault.rotateOperator(newOperator);
        (,,,,,,, bool closed) = vault.epochs(epochId);
        require(closed, "pending epoch vetoed in rotate tx");
        require(vault.unallocated() == 20 ether, "reserve returned");
        require(vault.operator() == newOperator, "rotated");
    }

    // ---- F11: cancel after sale deadline rejected (refunds already open) ----
    function test_atk6_cancelAfterDeadlineRejected() public {
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("f11"), 3 ether)))));
        avm.prank(alice);
        launcher.contribute{value: 1 ether}();
        avm.warp(block.timestamp + 1 days + 1);
        avm.prank(creator);
        avm.expectRevert();
        launcher.cancel();
        uint256 before = alice.balance;
        avm.prank(alice);
        launcher.refund();
        require(alice.balance - before == 1 ether, "refund path intact");
    }

    // ---- G1 (BUG-HUNT-7): pending guardian must not become operator ----
    // rotateGuardian proposes X, then rotateOperator(X) + acceptGuardian()
    // would collapse operator==guardian, defeating veto separation.
    function test_atk7_pendingGuardianCannotBecomeOperator() public {
        (VeilVault vault,,,,) = _fundedEpoch(keccak256("g1"), 20 ether, 0.2 ether);
        address pending = address(0xC0DE08);
        avm.prank(guardian);
        vault.rotateGuardian(pending);
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateOperator(pending);
        // Normal path still works: accept, then rotate operator elsewhere.
        avm.prank(pending);
        vault.acceptGuardian();
        require(vault.guardian() == pending && vault.operator() == operator, "separation kept");
    }

    // ---- G2 (BUG-HUNT-7): operator == quoteToken/factory fails at creation ----
    // Previously this only reverted in VeilVault.initialize during launch,
    // after contributors had funded the raise.
    function test_atk7_operatorQuoteOrFactoryRejectedAtCreation() public {
        AtkERC20 quote = new AtkERC20();
        VeilConfig memory c = _config(keccak256("g2a"), 1600 ether);
        c.quoteToken = address(quote);
        c.operator = address(quote);
        avm.prank(creator);
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
        c = _config(keccak256("g2b"), 3 ether);
        c.operator = address(launcherFactory);
        avm.prank(creator);
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
    }

    // ---- BUG-C1: hook quote re-entering contributeQuote must not double-count ----
    function test_atk8_hookQuoteContributeReentryBlocked() public {
        AtkHookQuote quote = new AtkHookQuote();
        VeilConfig memory c = _config(keccak256("c1"), 1600 ether);
        c.quoteToken = address(quote);
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(c))));
        AtkQuoteAttacker attacker = new AtkQuoteAttacker();
        quote.mint(address(attacker), 2000 ether);
        quote.arm(address(attacker));
        attacker.join(launcher, quote, 800 ether);
        require(!attacker.reentrySucceeded(), "reentrant contributeQuote must revert");
        require(launcher.raised() == 800 ether, "raised equals real received");
        require(launcher.contributions(address(attacker)) == 800 ether, "single credit");
        require(quote.balanceOf(address(launcher)) == 800 ether, "balance backs raised");
    }

    // ---- BUG-C2: allocation view is claimable-only (0 after claim) ----
    function test_atk8_allocationZeroAfterClaim() public {
        (VeilLauncher launcher,) = _launch(keccak256("c2"), 3 ether);
        uint256 alloc = launcher.contributorAllocation(alice);
        require(alloc > 0, "allocation before claim");
        avm.prank(alice);
        launcher.claimContributor();
        require(launcher.contributorAllocation(alice) == 0, "no stale allocation after claim");
    }

    // ---- BUG-C3: codeless token empty-return is not a successful transfer ----
    function test_atk8_codelessTokenRefundReverts() public {
        AtkERC20 quote = new AtkERC20();
        VeilConfig memory c = _config(keccak256("c3"), 1600 ether);
        c.quoteToken = address(quote);
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(c))));
        quote.mint(alice, 2000 ether);
        avm.prank(alice);
        quote.approve(address(launcher), 800 ether);
        avm.prank(alice);
        launcher.contributeQuote(800 ether);
        avm.prank(creator);
        launcher.cancel();
        avm.etch(address(quote), "");
        avm.prank(alice);
        avm.expectRevert();
        launcher.refund();
        require(launcher.contributions(alice) == 800 ether, "contribution not consumed by phantom refund");
    }

    // ---- BUG-C4: schema decimals follow quote (6); v9: targetRaise is
    // official amount:BNB with decimals 18 (form enter 5 -> 5e18) ----
    function test_atk8_schemaDecimalsFollowQuote() public {
        AtkERC20 quote = new AtkERC20();
        quote.setDecimals(6);
        VeilConfig memory c = _config(keccak256("c4"), 1600 ether);
        c.quoteToken = address(quote);
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(c))));
        quote.mint(alice, 100000 ether);
        avm.prank(alice);
        quote.approve(address(launcher), 1600 ether);
        avm.prank(alice);
        launcher.contributeQuote(1600 ether);
        require(launcher.launched(), "launched");
        VeilVault vault = VeilVault(payable(portal.lastVault()));
        require(vault.vaultUISchema().methods[1].inputs[2].decimals == 6, "denomination decimals = quote decimals");
        require(launcherFactory.launcherDataSchema().fields[4].decimals == 18, "targetRaise amount:BNB decimals 18");
    }

    // ---- BUG-HUNT-9: factory guardian rotation rotates upgrade authority ----
    function test_atk9_factoryGuardianRotation() public {
        address newG = address(0xC0DE09);
        avm.prank(guardian);
        vaultFactory.rotateGuardian(newG);
        avm.prank(newG);
        vaultFactory.acceptGuardian();
        require(vaultFactory.guardian() == newG, "vault factory guardian rotated");
        // Old guardian can no longer upgrade; new guardian can.
        VeilVault impl = new VeilVault();
        avm.prank(guardian);
        avm.expectRevert();
        vaultFactory.upgradeVaultImplementation(address(impl));
        avm.prank(newG);
        vaultFactory.upgradeVaultImplementation(address(impl));
        // Launcher factory: expired proposal cannot accept; cancel works.
        avm.prank(guardian);
        launcherFactory.rotateGuardian(newG);
        avm.warp(block.timestamp + 7 days + 1);
        avm.prank(newG);
        avm.expectRevert();
        launcherFactory.acceptGuardian();
        avm.prank(guardian);
        launcherFactory.cancelGuardianRotation();
        require(launcherFactory.pendingGuardian() == address(0), "proposal cancelled");
    }

    // ---- BUG-HUNT-9: proxy-as-implementation upgrade rejected ----
    function test_atk9_proxyAsImplRejected() public {
        (, VeilVault vault) = _launch(keccak256("proxyimpl"), 3 ether);
        avm.prank(guardian);
        avm.expectRevert();
        vaultFactory.upgradeVaultImplementation(address(vault));
    }

    // ---- BUG-HUNT-9: rolling window has no boundary burst ----
    function test_atk9_rollingWindowBoundary() public {
        (, VeilVault vault) = _launch(keccak256("rolling"), 3 ether);
        (bool ok,) = address(vault).call{value: 100 ether}("");
        require(ok, "fund");
        // Day 0: budget 25 (25% epoch cap, 50% window cap of base 100).
        (bytes32 root1,,,) = _tree16(vault, 1, 0xB001, 0);
        avm.prank(operator);
        vault.openEpoch(root1, keccak256("l1"), 1 ether, 25);
        // Day 1: budget 25 more; rolling spent = 50 = cap.
        avm.warp(block.timestamp + 1 days + 1);
        (bytes32 root2,,,) = _tree16(vault, 2, 0xB101, 0);
        avm.prank(operator);
        vault.openEpoch(root2, keccak256("l2"), 1 ether, 16);
        // Day 7+ (fixed window would have reset): day-1 budget (16) still
        // inside the rolling 7 days; base = min(100, 59+16)=75, cap 37.5,
        // so another 25 must revert (16+25 > 37.5).
        avm.warp(block.timestamp + 6 days + 1);
        (bytes32 root3,,,) = _tree16(vault, 3, 0xB201, 0);
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(root3, keccak256("l3"), 1 ether, 25);
        avm.prank(operator);
        vault.openEpoch(root3, keccak256("l3"), 0.5 ether, 16);
        require(vault.windowSpent() == 24 ether, "rolling spent 16+8");
    }

    // ---- BUG-HUNT-9: emergency close stops a bad epoch mid-claim ----
    function test_atk9_emergencyClose() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("emerg"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA30);
        vault.claim(epochId, eph[0], stealth, proof, _sig(pks[0], vault, epochId, stealth));
        avm.prank(guardian);
        vault.emergencyCloseEpoch(epochId);
        require(vault.unallocated() == 20 ether - 0.2 ether, "unclaimed reserve returned");
        (, bytes32[] memory proof1,,) = _tree16(vault, epochId, 0xA11CE, 1);
        address stealth2 = address(0x57EA31);
        bytes memory sig1 = _sig(pks[1], vault, epochId, stealth2);
        avm.expectRevert();
        vault.claim(epochId, eph[1], stealth2, proof1, sig1);
        // Non-guardian cannot emergency-close.
        avm.prank(operator);
        avm.expectRevert();
        vault.emergencyCloseEpoch(epochId);
    }

    // ---- BUG-HUNT-9: pending guardian expiry + operator!=creator on rotate ----
    function test_atk9_pendingExpiryAndCreatorSeparation() public {
        (VeilVault vault,,,,) = _fundedEpoch(keccak256("pendexp"), 20 ether, 0.2 ether);
        address newG = address(0xC0DE10);
        avm.prank(guardian);
        vault.rotateGuardian(newG);
        avm.warp(block.timestamp + 7 days + 1);
        avm.prank(newG);
        avm.expectRevert();
        vault.acceptGuardian();
        avm.prank(guardian);
        vault.cancelGuardianRotation();
        require(vault.pendingGuardian() == address(0), "cancelled");
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateOperator(creator);
    }

    // ---- BUG-HUNT-10: weird quote tokens / brake paths ----
    function _directVault(address quote) internal returns (VeilVault vault) {
        VeilVault impl = new VeilVault();
        VeilBeacon beacon = new VeilBeacon(address(impl), address(this), keccak256("VeilVault"));
        bytes memory init = abi.encodeCall(VeilVault.initialize,
            (address(0x7A11), quote, address(0x1A11), operator, guardian, 7 days));
        vault = VeilVault(payable(address(new VeilBeaconProxy(address(beacon), init))));
    }
    function _weirdEpoch(AtkWeirdERC20 q)
        internal returns (VeilVault vault, address[] memory eph, uint256[] memory pks, bytes32[] memory proof)
    {
        vault = _directVault(address(q));
        q.mint(address(vault), 100 ether);
        vault.sync();
        bytes32 root;
        (root, proof, eph, pks) = _tree16(vault, 1, 0xD10, 0);
        avm.prank(operator);
        vault.openEpoch(root, keccak256("l10"), 1 ether, 16);
    }
    function test_atk10_balanceOfRevertDoesNotBrickVeto() public {
        AtkWeirdERC20 q = new AtkWeirdERC20();
        (VeilVault vault,,,) = _weirdEpoch(q);
        q.setBalanceReverts(true);
        avm.prank(guardian);
        vault.vetoEpoch(1); // brake path: best-effort sync, must not revert
        require(vault.unallocated() == 100 ether, "reserve returned despite balanceOf revert");
    }
    function test_atk10_trueNoopClaimRevertsAndRightPreserved() public {
        AtkWeirdERC20 q = new AtkWeirdERC20();
        (VeilVault vault, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) = _weirdEpoch(q);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA40);
        bytes memory sig = _sig(pks[0], vault, 1, stealth);
        q.setMode(1);
        avm.expectRevert();
        vault.claim(1, eph[0], stealth, proof, sig);
        require(!vault.ephemeralClaimed(eph[0]), "right not burned");
        q.setMode(3); // extra-debit also rejected
        avm.expectRevert();
        vault.claim(1, eph[0], stealth, proof, sig);
        q.setMode(0);
        vault.claim(1, eph[0], stealth, proof, sig);
        require(q.balanceOf(stealth) == 1 ether, "paid after token fixed");
    }
    function test_atk10_falseOnSuccessClaimPays() public {
        AtkWeirdERC20 q = new AtkWeirdERC20();
        (VeilVault vault, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) = _weirdEpoch(q);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA41);
        q.setMode(4);
        vault.claim(1, eph[0], stealth, proof, _sig(pks[0], vault, 1, stealth));
        require(q.balanceOf(stealth) == 1 ether, "XAUt-type false return still pays");
    }
    function test_atk10_refundTrueNoopPreservesContribution() public {
        AtkWeirdERC20 q = new AtkWeirdERC20();
        VeilConfig memory c = _config(keccak256("weirdrefund"), 2000 ether);
        c.quoteToken = address(q);
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(c))));
        q.mint(alice, 5 ether);
        avm.prank(alice);
        q.approve(address(launcher), 5 ether);
        avm.prank(alice);
        launcher.contributeQuote(5 ether);
        avm.prank(creator);
        launcher.cancel();
        q.setMode(1);
        avm.prank(alice);
        avm.expectRevert();
        launcher.refund();
        require(launcher.contributions(alice) == 5 ether, "contribution preserved");
        q.setMode(0);
        avm.prank(alice);
        launcher.refund();
        require(q.balanceOf(alice) == 5 ether, "refunded in full");
        // Bad recipients rejected.
        avm.prank(alice);
        avm.expectRevert();
        launcher.refundTo(address(launcher));
    }

    // ---- v9 (LEARN-VERIFY-FLAP-1227 #3): official upgrade name on the
    // launcher factory, Guardian-only, kind pin rejects a vault impl ----
    function test_v9_launcherFactoryOfficialUpgradeName() public {
        require(
            VeilLauncherFactory.upgradeVaultImplementation.selector == bytes4(0x17e4c4d9),
            "official ILauncherFactory selector"
        );
        VeilLauncher impl = new VeilLauncher();
        // Non-guardian reverts under the official name.
        avm.prank(alice);
        avm.expectRevert();
        launcherFactory.upgradeVaultImplementation(address(impl));
        // Guardian feeding a VAULT implementation is rejected by kind pin.
        VeilVault vaultImpl = new VeilVault();
        avm.prank(guardian);
        avm.expectRevert();
        launcherFactory.upgradeVaultImplementation(address(vaultImpl));
        // Guardian upgrades the launcher beacon via the official name.
        avm.prank(guardian);
        launcherFactory.upgradeVaultImplementation(address(impl));
        require(launcherFactory.beacon().implementation() == address(impl), "launcher beacon upgraded");
        // Alias still works for existing tooling.
        VeilLauncher impl2 = new VeilLauncher();
        avm.prank(guardian);
        launcherFactory.upgradeLauncherImplementation(address(impl2));
        require(launcherFactory.beacon().implementation() == address(impl2), "alias upgraded");
    }

    function _strEq(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }

    // ---- v9 (#6/#7 + B8): schema decimals/type and policy口径 ----
    function test_v9_schemasAndPolicies() public {
        // targetRaise: amount:BNB, decimals 18, no "raw units" wording.
        require(_strEq(launcherFactory.launcherDataSchema().fields[4].name, "targetRaise"), "field name");
        require(_strEq(launcherFactory.launcherDataSchema().fields[4].fieldType, "amount:BNB"), "field type");
        require(launcherFactory.launcherDataSchema().fields[4].decimals == 18, "decimals 18");
        // vaultData claimDays: official closed-table select type, not uint256.
        require(_strEq(vaultFactory.vaultDataSchema().fields[2].name, "claimDays"), "vault field name");
        require(
            _strEq(vaultFactory.vaultDataSchema().fields[2].fieldType, "select:uint16:7,14,30,90"),
            "vault field type in closed table"
        );
        // B8: no static quoteToken policy listing only native; ERC20 quote
        // support is live-checked and must not be contradicted by policies.
        require(vaultFactory.tokenCreationPolicies().length == 1, "one policy");
        require(_strEq(vaultFactory.tokenCreationPolicies()[0].target, "vaultSlotBps"), "only slot policy");
        AtkERC20 quote = new AtkERC20();
        require(vaultFactory.isQuoteTokenSupported(address(0)), "native supported");
        require(vaultFactory.isQuoteTokenSupported(address(quote)), "erc20 supported live");
    }

    // ---- v9 (#7): claimDays uint16 layout end to end ----
    function test_v9_claimDaysLayoutEndToEnd() public {
        VeilConfig memory c = _config(keccak256("claimdays14"), 3 ether);
        c.claimDays = 14;
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(c))));
        require(launcher.claimWindow() == 14 days, "launcher window seconds");
        avm.prank(alice);
        launcher.contribute{value: 3 ether}();
        require(launcher.launched(), "launched");
        VeilVault vault = VeilVault(payable(portal.lastVault()));
        require(vault.claimWindow() == 14 days, "vault window = claimDays * 86400");
    }

    function _vaultLaunchParams(address, bytes memory vaultData)
        internal view returns (bytes memory)
    {
        CreateTaxTokenParams memory p;
        p.totalSupply = 1_000_000 ether;
        p.poolToken = 1_000_000 ether;
        p.poolQuote = 1 ether;
        p.creatorBuyQuote = 1 ether;
        p.feeConfigs = new FeeConfig[](1);
        p.feeConfigs[0] = FeeConfig({
            feeType: FeeSlotType.VAULT,
            bps: 9000,
            configData: abi.encode(FeeConfigVault({vaultFactory: address(vaultFactory), vaultData: vaultData}))
        });
        Distribution memory d;
        d.target = DistributionTarget.NONE;
        return abi.encode(p, d);
    }

    // ---- v9 (#7): newVault decodes uint16 days; bounds and old layout ----
    function test_v9_newVaultClaimDaysDecode() public {
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("nvdays"), 3 ether)))));
        address token = address(0x70CE01);
        // Below floor (6 days) and above cap (91 days) revert.
        avm.prank(address(portal));
        avm.expectRevert();
        vaultFactory.newVault(token, address(launcher), 0,
            _vaultLaunchParams(address(launcher), abi.encode(address(launcher), operator, uint16(6), address(0))));
        avm.prank(address(portal));
        avm.expectRevert();
        vaultFactory.newVault(token, address(launcher), 0,
            _vaultLaunchParams(address(launcher), abi.encode(address(launcher), operator, uint16(91), address(0))));
        // Pre-v9 layout (claimWindow seconds as uint256) fails closed.
        avm.prank(address(portal));
        avm.expectRevert();
        vaultFactory.newVault(token, address(launcher), 0,
            _vaultLaunchParams(address(launcher), abi.encode(address(launcher), operator, uint256(7 days), address(0))));
        // Valid 30 days decodes to 30 * 86400 seconds in the vault.
        avm.prank(address(portal));
        address vaultAddr = vaultFactory.newVault(token, address(launcher), 0,
            _vaultLaunchParams(address(launcher), abi.encode(address(launcher), operator, uint16(30), address(0))));
        require(VeilVault(payable(vaultAddr)).claimWindow() == 30 days, "30 days expanded");
    }

    // ---- v9 (#5): vaultUISchema outputs for returning methods ----
    function test_v9_vaultUISchemaOutputs() public {
        (, VeilVault vault) = _launch(keccak256("uioutputs"), 3 ether);
        // claim: void, and truthfully no approval (pays out, pulls nothing).
        require(vault.vaultUISchema().methods[0].outputs.length == 0, "claim void");
        require(vault.vaultUISchema().methods[0].approvals.length == 0, "claim no approve");
        // openEpoch -> epochId uint256.
        require(vault.vaultUISchema().methods[1].outputs.length == 1, "openEpoch output");
        require(_strEq(vault.vaultUISchema().methods[1].outputs[0].name, "epochId"), "epochId name");
        require(_strEq(vault.vaultUISchema().methods[1].outputs[0].fieldType, "uint256"), "epochId type");
        // sync -> delta uint256.
        require(vault.vaultUISchema().methods[4].outputs.length == 1, "sync output");
        require(_strEq(vault.vaultUISchema().methods[4].outputs[0].fieldType, "uint256"), "sync type");
        // claimDigest -> bytes32 (generic UI claim flow needs the digest).
        require(vault.vaultUISchema().methods[5].outputs.length == 1, "claimDigest output");
        require(_strEq(vault.vaultUISchema().methods[5].outputs[0].fieldType, "bytes32"), "digest type");
        // nullifierOf -> bytes32; unallocated -> uint256.
        require(_strEq(vault.vaultUISchema().methods[6].outputs[0].fieldType, "bytes32"), "nullifier type");
        require(_strEq(vault.vaultUISchema().methods[7].outputs[0].fieldType, "uint256"), "unallocated type");
        // No method declares an approval: none performs transferFrom.
        for (uint256 i = 0; i < vault.vaultUISchema().methods.length; ++i) {
            require(vault.vaultUISchema().methods[i].approvals.length == 0, "no approvals anywhere");
        }
    }

    // ---- BUG-HUNT-11B: time / state-machine / boundary slice ----
    function test_atk11_emergencyCloseOnlyAfterChallenge() public {
        (VeilVault vault, uint256 epochId,,,) = _fundedEpoch(keccak256("emerg11"), 20 ether, 0.2 ether);
        (,,,,, uint256 claimStart,,) = vault.epochs(epochId);
        // Spec says emergency brake is after the challenge period; veto is
        // the in-challenge path (quota restore + 12h cooldown). Emergency
        // in-challenge must revert, not silently burn rolling quota.
        avm.prank(guardian);
        avm.expectRevert();
        vault.emergencyCloseEpoch(epochId);
        avm.warp(claimStart); // exactly claimStart: veto closed, emergency open
        avm.prank(guardian);
        avm.expectRevert();
        vault.vetoEpoch(epochId);
        avm.prank(guardian);
        vault.emergencyCloseEpoch(epochId);
        require(vault.unallocated() == 20 ether, "reserve returned at claimStart");
    }

    function test_atk11_launchAfterSaleDeadlineBlocked() public {
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("launch11"), 10 ether)))));
        avm.prank(alice);
        launcher.contribute{value: 1 ether}();
        avm.warp(launcher.saleDeadline()); // exactly deadline: sale closed
        avm.prank(alice);
        avm.expectRevert();
        launcher.contribute{value: 1 ether}();
        avm.prank(creator);
        avm.expectRevert();
        launcher.cancel();
        // Defensive state: raised==target is unreachable today (the
        // completing contribution launches atomically), but if it ever
        // persisted past the deadline, launch() must not deny refunds.
        avm.store(address(launcher), bytes32(uint256(14)), bytes32(uint256(10 ether))); // raised slot
        avm.expectRevert();
        launcher.launch();
        uint256 before = alice.balance;
        avm.prank(alice);
        launcher.refund();
        require(alice.balance == before + 1 ether, "refund at deadline still works");
    }

    function test_atk11_rotateOntoUsedStealthOrEphemeralRejected() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("rotused11"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days);
        address stealth = address(0x57EA11);
        vault.claim(epochId, eph[0], stealth, proof, _sig(pks[0], vault, epochId, stealth));
        // Rotating a public role onto a used stealth/ephemeral retroactively
        // links that claim to the role holder.
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateOperator(stealth);
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateOperator(eph[0]);
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateGuardian(stealth);
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateGuardian(eph[0]);
    }

    function test_atk11_expiredPendingGuardianDoesNotBlockClaim() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("pend11"), 20 ether, 0.2 ether);
        address pending = address(0x57EB11);
        avm.prank(guardian);
        vault.rotateGuardian(pending);
        avm.warp(block.timestamp + 7 days + 1); // expired; epoch deadline is open+8d
        avm.prank(pending);
        avm.expectRevert();
        vault.acceptGuardian();
        // Expired proposal must not keep blocking claims to that address
        // (re-proposal onto a used stealth is rejected separately).
        vault.claim(epochId, eph[0], pending, proof, _sig(pks[0], vault, epochId, pending));
        require(pending.balance == 0.2 ether, "claim to expired pending pays");
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateGuardian(pending); // now a used stealth: cannot become guardian
    }


    function test_atk11_exactBoundaries() public {
        // Pending-guardian accept at exactly expiry succeeds (all four).
        (VeilLauncher launcher, VeilVault vault) = _launch(keccak256("exact11"), 3 ether);
        address newG = address(0xC0DE11);
        avm.prank(guardian); vault.rotateGuardian(newG);
        avm.prank(guardian); launcher.rotateGuardian(newG);
        avm.prank(guardian); launcherFactory.rotateGuardian(newG);
        avm.prank(guardian); vaultFactory.rotateGuardian(newG);
        avm.warp(block.timestamp + 7 days); // exactly expiry
        avm.prank(newG); vault.acceptGuardian();
        avm.prank(newG); launcher.acceptGuardian();
        avm.prank(newG); launcherFactory.acceptGuardian();
        avm.prank(newG); vaultFactory.acceptGuardian();
        require(vault.guardian() == newG && launcher.guardian() == newG, "accept at expiry");
        // Open next epoch at exactly challengeUntil; veto cooldown exact.
        (bool ok,) = address(vault).call{value: 100 ether}("");
        require(ok, "fund");
        (bytes32 root1,,,) = _tree16(vault, 1, 0xB110, 0);
        avm.prank(operator);
        vault.openEpoch(root1, keccak256("l1"), 0.2 ether, 16);
        avm.prank(newG);
        vault.vetoEpoch(1);
        avm.warp(block.timestamp + 12 hours - 1);
        (bytes32 root2,,,) = _tree16(vault, 2, 0xB210, 0);
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(root2, keccak256("l2"), 0.2 ether, 16);
        avm.warp(block.timestamp + 1); // exactly cooldown end
        avm.prank(operator);
        vault.openEpoch(root2, keccak256("l2"), 0.2 ether, 16);
        avm.warp(vault.challengeUntil()); // exactly claimStart of epoch 2
        (bytes32 root3,,,) = _tree16(vault, 3, 0xB310, 0);
        avm.prank(operator);
        vault.openEpoch(root3, keccak256("l3"), 0.2 ether, 16);
    }

    function test_atk11_rollingWindowExactAgeOut() public {
        (, VeilVault vault) = _launch(keccak256("roll11"), 3 ether);
        (bool ok,) = address(vault).call{value: 100 ether}("");
        require(ok, "fund");
        (bytes32 root1,,,) = _tree16(vault, 1, 0xB410, 0);
        avm.prank(operator);
        vault.openEpoch(root1, keccak256("r1"), 1 ether, 25); // budget 25
        // Derive t0 from chain state: via_ir rematerialises a stored
        // block.timestamp after warp, corrupting later arithmetic.
        (,,,,, uint256 cs1,,) = vault.epochs(1);
        uint256 t0 = cs1 - 1 days;
        avm.warp(t0 + 1 days);
        (bytes32 root2,,,) = _tree16(vault, 2, 0xB510, 0);
        avm.prank(operator);
        vault.openEpoch(root2, keccak256("r2"), 1 ether, 16); // budget 16, spent 41 > cap 37.5 next
        (bytes32 root3,,,) = _tree16(vault, 3, 0xB610, 0);
        avm.warp(t0 + 7 days - 1);
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(root3, keccak256("r3"), 0.5 ether, 28);
        avm.warp(t0 + 7 days); // epoch1 exactly aged out
        avm.prank(operator);
        vault.openEpoch(root3, keccak256("r3"), 0.5 ether, 28); // 16+14 <= 37.5
        require(vault.windowSpent() == 30 ether, "exact age-out spent");
    }

    function test_atk11_manyVetoCyclesGasBounded() public {
        (, VeilVault vault) = _launch(keccak256("vetocyc11"), 3 ether);
        (bool ok,) = address(vault).call{value: 100 ether}("");
        require(ok, "fund");
        for (uint256 i = 1; i <= 14; ++i) {
            (bytes32 root,,,) = _tree16(vault, i, 0xB700 + i * 0x100, 0);
            avm.prank(operator);
            vault.openEpoch(root, keccak256("vc"), 0.2 ether, 16);
            avm.prank(guardian);
            vault.vetoEpoch(i);
            avm.warp(vault.challengeUntil()); // exactly cooldown end
        }
        require(vault.epochCount() == 14, "14 veto cycles in 7 days");
        (bytes32 root15,,,) = _tree16(vault, 15, 0xC700, 0);
        uint256 g = gasleft();
        avm.prank(operator);
        vault.openEpoch(root15, keccak256("vc15"), 0.2 ether, 16);
        require(g - gasleft() < 400_000, "openEpoch gas bounded after many epochs");
        require(vault.windowSpent() == 3.2 ether, "vetoed budgets excluded");
    }

    // ---- BUG-HUNT-11A (economic): dust denomination floor ----
    // Pre-fix a 1-wei denomination (a standard tier) opened an epoch whose
    // claims are worth less than claim gas: pure challenge-slot grief.
    function test_atk11_dustDenominationRejected() public {
        (, VeilVault vault) = _launch(keccak256("atk11dust"), 3 ether);
        (bool ok,) = address(vault).call{value: 20 ether}("");
        require(ok, "fund");
        require(vault.minDenomination() == 1e15, "0.001 BNB floor");
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 1, 16);
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 5e14, 16);
        // Exactly at the floor opens (budget 0.016 ether).
        avm.prank(operator);
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 1e15, 16);
        require(vault.epochCount() == 1, "floor epoch opened");
    }

    // ---- BUG-HUNT-11A: dust epoch must not pin the rolling base ----
    // Pre-fix: dust epoch at base 20 pinned minBase for 7 days; after a
    // 100 ether revenue spike the next epoch still hit cap 50%*20=10.
    function test_atk11_dustEpochDoesNotPinRollingBase() public {
        (, VeilVault vault) = _launch(keccak256("atk11pin"), 3 ether);
        (bool ok,) = address(vault).call{value: 20 ether}("");
        require(ok, "fund");
        avm.prank(operator);
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 1e15, 16); // budget 0.016, 0.08% of base
        avm.warp(block.timestamp + 1 days + 1);
        (ok,) = address(vault).call{value: 100 ether}("");
        require(ok, "revenue spike");
        // Budget 25 (denom 1 x 25 leaves): epoch cap 25% of 119.984 = 29.996
        // passes; rolling cap must use current base ~120, not dust base 20.
        avm.prank(operator);
        vault.openEpoch(bytes32(uint256(3)), bytes32(uint256(4)), 1 ether, 25);
        require(vault.epochCount() == 2, "material epoch after spike opened");
    }

    // ---- BUG-HUNT-11A: declared leafCount bounded ----
    function test_atk11_leafCountBounded() public {
        (, VeilVault vault) = _launch(keccak256("atk11leaves"), 3 ether);
        (bool ok,) = address(vault).call{value: 20 ether}("");
        require(ok, "fund");
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 1e15, 65537);
        require(vault.MAX_LEAVES() == 65536, "max leaves");
    }

    // ---- BUG-HUNT-11A documented bound: root-extension fake leaves ----
    // One real leaf folded upward declares 16 leaves: the operator can
    // claim exactly one denomination; the other 15 stay locked until
    // close/emergency-close. Payout is bounded, lockup is the cost, and
    // MAX_LEAVES + guardian leaf-list review bound the lockup scale.
    function test_atk11_rootExtensionPayoutBounded_documented() public {
        (, VeilVault vault) = _launch(keccak256("atk11ext"), 3 ether);
        (bool ok,) = address(vault).call{value: 20 ether}("");
        require(ok, "fund");
        uint256 pk = 0xE5711;
        address eph = avm.addr(pk);
        bytes32 node = vault.leafOf(1, eph);
        bytes32[] memory proof = new bytes32[](4);
        for (uint256 i = 0; i < 4; ++i) {
            proof[i] = bytes32(uint256(0xF00D + i));
            node = _pair(node, proof[i]);
        }
        avm.prank(operator);
        uint256 epochId = vault.openEpoch(node, keccak256("list"), 0.2 ether, 16);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA30);
        vault.claim(epochId, eph, stealth, proof, _sig(pk, vault, epochId, stealth));
        require(stealth.balance == 0.2 ether, "one denomination only");
        require(vault.unallocated() == 20 ether - 3.2 ether, "15/16 reserve locked");
        avm.prank(guardian);
        vault.emergencyCloseEpoch(epochId);
        require(vault.unallocated() == 20 ether - 0.2 ether, "guardian unlocks reserve");
    }

    // ---- BUG-HUNT-11A documented: caps are % of current balance ----
    // A donation before the first epoch of a window raises both caps:
    // pool 16 + donate 48 -> one epoch budget 16 = 100% of the original
    // pool. Net-profitable only over multiple windows (donated funds stay
    // locked except via capped epochs) or if the donation was someone
    // else's mistaken transfer. Disclosed in README economic limits.
    function test_atk11_donationFirstWindowCapIsCurrentBalance_documented() public {
        (, VeilVault vault) = _launch(keccak256("atk11donate"), 3 ether);
        (bool ok,) = address(vault).call{value: 16 ether}("");
        require(ok, "fund");
        (ok,) = address(vault).call{value: 48 ether}("");
        require(ok, "donate");
        avm.prank(operator);
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 1 ether, 16);
        require(vault.unallocated() == 48 ether, "budget 16 reserved from inflated pool");
    }

    // ---- BUG-HUNT-12A: creator-buy slippage floor ----
    // poolQuote == creatorBuyQuote (half/half) into a pool seeded with the
    // whole supply: constant-product output is ~50% of supply before the
    // 10% buy tax, 44.94% live on v10. minOutputAmount was 0 and there was
    // no boughtTokens check, so a shortchanged creator buy (pool/Portal/
    // quote-hook fault) launched anyway and contributor allocations were
    // dust while the raise was gone. Pre-fix this test FAILS: the dust
    // launch succeeds. Post-fix the completing contribution reverts whole,
    // prior contributions stay refundable.
    function test_atk12_creatorBuyDustLaunchRevertsAndRefundPreserved() public {
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("buyfloor12"), 3 ether)))));
        avm.prank(alice);
        launcher.contribute{value: 1 ether}();
        portal.setBoughtOverride(100); // dust: 100 wei of token for half the raise
        avm.prank(alice);
        avm.expectRevert();
        launcher.contribute{value: 2 ether}();
        require(!launcher.launched() && launcher.raised() == 1 ether, "launch rolled back, raise intact");
        // (portal.lastMinOutput also rolls back with the launch tx; the
        // floor value is asserted on the successful launch below.)
        avm.prank(creator);
        launcher.cancel();
        uint256 before = alice.balance;
        avm.prank(alice);
        launcher.refund();
        require(alice.balance - before == 1 ether, "refund preserved after dust launch");
    }

    // ---- BUG-HUNT-12A: vault guardian == creator via factory rotation ----
    // newLauncher rejects creator == guardian at creation, but the vault
    // guardian is the VaultFactory guardian at launch time. Rotating the
    // factory guardian onto a launcher's creator (propose + creator
    // accepts) collapsed cancel+veto+rotateOperator into the creator for
    // that launch; VeilVault.initialize never checked guardian against
    // launcher.creator(). Pre-fix the launch succeeds with
    // vault.guardian() == creator. Post-fix it reverts and refunds stand.
    function test_atk12_vaultGuardianCannotBeCreatorAfterFactoryRotation() public {
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("guardcreator12"), 3 ether)))));
        avm.prank(alice);
        launcher.contribute{value: 1 ether}();
        avm.prank(guardian);
        vaultFactory.rotateGuardian(creator);
        avm.prank(creator);
        vaultFactory.acceptGuardian();
        require(vaultFactory.guardian() == creator, "factory guardian is creator");
        avm.prank(alice);
        avm.expectRevert();
        launcher.contribute{value: 2 ether}();
        require(!launcher.launched() && launcher.raised() == 1 ether, "collapsed launch rolled back");
        avm.prank(creator);
        launcher.cancel();
        uint256 before = alice.balance;
        avm.prank(alice);
        launcher.refund();
        require(alice.balance - before == 1 ether, "refund preserved");
    }

    // ---- BUG-HUNT-12A: operator == beacon bricks epochs at creation ----
    // Role-collision matrix: operator was rejected as hub/factories/quote/
    // creator/guardian/launcher, but not as either beacon. A beacon cannot
    // call openEpoch, so epochs are dead until guardian rotates operator.
    // Pre-fix both creations succeed.
    function test_atk12_operatorCannotBeBeacon() public {
        VeilConfig memory c = _config(keccak256("opbeacon12a"), 3 ether);
        c.operator = address(launcherFactory.beacon());
        avm.prank(creator);
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
        c = _config(keccak256("opbeacon12b"), 3 ether);
        c.operator = address(vaultFactory.beacon());
        avm.prank(creator);
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
    }

    // ---- BUG-HUNT-12A: minDenomination overflow on huge decimals ----
    // decimals() is a uint8; 10 ** (d - 3) panics for d > 80, so
    // minDenomination() and therefore openEpoch always revert with an
    // arithmetic panic instead of the typed DenominationTooSmall. Cap the
    // exponent at 77 (largest power of ten below 2^256).
    function test_atk12_minDenominationHugeDecimalsNoOverflow() public {
        AtkERC20 q = new AtkERC20();
        q.setDecimals(255);
        VeilVault vault = _directVault(address(q));
        require(vault.minDenomination() == 1e77, "capped floor, no panic");
        q.mint(address(vault), 100 ether);
        avm.prank(operator);
        avm.expectRevert();
        vault.openEpoch(bytes32(uint256(1)), bytes32(uint256(2)), 1 ether, 16);
    }

    // ---- BUG-HUNT-12A: accounting conservation across every path ----
    // Invariant: accounted + reserveShortfall == unallocated + reserved,
    // where reserved sums denomination*(leafCount-claimedCount) over
    // non-closed epochs; and accounted == real balance after each sync.
    // Exercised through open/claim/veto/emergency-close/close plus a
    // balance collapse (negative rebase) and recovery. Passes pre- and
    // post-fix: this is the proof the invariant holds, not a bug demo.
    function _assertConservation(VeilVault vault, AtkWeirdERC20 q) internal view {
        uint256 reserved;
        for (uint256 id = 1; id <= vault.epochCount(); ++id) {
            (, , uint256 denom, uint256 leaves, uint256 claimed, , , bool closed) = vault.epochs(id);
            if (!closed) reserved += denom * (leaves - claimed);
        }
        require(vault.accounted() + vault.reserveShortfall() == vault.unallocated() + reserved,
            "accounted+shortfall == unallocated+reserved");
        require(vault.accounted() == q.balanceOf(address(vault)), "accounted == balance");
        require(vault.unallocated() <= vault.accounted(), "unallocated within accounted");
    }
    function test_atk12_conservationInvariantAcrossPaths() public {
        AtkWeirdERC20 q = new AtkWeirdERC20();
        VeilVault vault = _directVault(address(q));
        q.mint(address(vault), 100 ether);
        vault.sync();
        _assertConservation(vault, q);
        (bytes32 root1, bytes32[] memory proof0, address[] memory eph, uint256[] memory pks) =
            _tree16(vault, 1, 0xC12A, 0);
        avm.prank(operator);
        vault.openEpoch(root1, keccak256("c12-1"), 1 ether, 16); // budget 16
        _assertConservation(vault, q);
        (,,,,, uint256 claimStart1, uint256 deadline1,) = vault.epochs(1);
        avm.warp(claimStart1);
        address stealth = address(0x57EC12);
        vault.claim(1, eph[0], stealth, proof0, _sig(pks[0], vault, 1, stealth));
        require(q.balanceOf(stealth) == 1 ether && vault.totalClaimed() == 1 ether, "claim paid");
        _assertConservation(vault, q);
        avm.prank(operator);
        vault.openEpoch(bytes32(uint256(2)), keccak256("c12-2"), 1 ether, 16);
        _assertConservation(vault, q);
        avm.prank(guardian);
        vault.vetoEpoch(2); // reserve returns, quota restored
        _assertConservation(vault, q);
        avm.warp(vault.challengeUntil()); // veto cooldown end
        avm.prank(operator);
        vault.openEpoch(bytes32(uint256(3)), keccak256("c12-3"), 0.5 ether, 16); // budget 8
        _assertConservation(vault, q);
        // Collapse: balance 99 -> 9 (negative rebase / confiscation).
        q.burn(address(vault), 90 ether);
        vault.sync();
        require(vault.unallocated() == 0 && vault.reserveShortfall() == 14 ether, "shortfall booked");
        _assertConservation(vault, q);
        (,,,,, uint256 claimStart3,,) = vault.epochs(3);
        avm.warp(claimStart3);
        avm.prank(guardian);
        vault.emergencyCloseEpoch(3); // returned 8 absorbed by shortfall 14 -> 6
        require(vault.reserveShortfall() == 6 ether && vault.unallocated() == 0, "emergency absorption");
        _assertConservation(vault, q);
        // Recovery: +50, shortfall offset first, remainder to unallocated.
        q.mint(address(vault), 50 ether);
        vault.sync();
        require(vault.reserveShortfall() == 0 && vault.unallocated() == 44 ether, "recovery offsets first");
        _assertConservation(vault, q);
        avm.warp(deadline1 + 1);
        vault.closeEpoch(1); // unclaimed 15 returns
        require(vault.unallocated() == 59 ether, "close returns reserve");
        _assertConservation(vault, q);
        require(q.balanceOf(address(vault)) == 59 ether, "100-1 claim-90 burn+50 recovery");
    }

    // ---- BUG-HUNT-12A: claim replay across vault / epoch / chain ----
    // Leaf, nullifier and claim digest are domain-separated by
    // (chainid, vault, epoch). Replaying proof+signature verbatim into
    // another vault/epoch/chain must fail; a fresh per-vault authorization
    // for the same ephemeral in a second vault still succeeds (separate
    // eligibility, privacy link if keys are reused -- documented residual,
    // no shared registry exists to prevent it).
    function test_atk12_claimReplayCrossVaultEpoch() public {
        (, VeilVault vaultA) = _launch(keccak256("replay12a"), 3 ether);
        (, VeilVault vaultB) = _launch(keccak256("replay12b"), 3 ether);
        (bool okA,) = address(vaultA).call{value: 20 ether}("");
        (bool okB,) = address(vaultB).call{value: 20 ether}("");
        require(okA && okB, "fund both");
        (bytes32 rootA, bytes32[] memory proofA, address[] memory eph, uint256[] memory pks) =
            _tree16(vaultA, 1, 0x12E9, 0);
        (bytes32 rootB, bytes32[] memory proofB,,) = _tree16(vaultB, 1, 0x12E9, 0);
        (, bytes32[] memory proofB1,,) = _tree16(vaultB, 1, 0x12E9, 1);
        require(rootA != rootB, "vault domain separates roots");
        avm.prank(operator);
        vaultA.openEpoch(rootA, keccak256("ra"), 0.2 ether, 16);
        avm.prank(operator);
        vaultB.openEpoch(rootB, keccak256("rb"), 0.2 ether, 16);
        (,,,,, uint256 claimStartA,,) = vaultA.epochs(1);
        avm.warp(claimStartA);
        address stealth1 = address(0x57ED01);
        bytes memory sigA = _sig(pks[0], vaultA, 1, stealth1);
        vaultA.claim(1, eph[0], stealth1, proofA, sigA);
        require(stealth1.balance == 0.2 ether, "vault A claim paid");
        // Verbatim replay into vault B: proof domain mismatch.
        avm.expectRevert();
        vaultB.claim(1, eph[0], stealth1, proofA, sigA);
        // Fresh authorization in vault B for the same ephemeral: allowed
        // (documented cross-vault key-reuse privacy residual).
        address stealth2 = address(0x57ED02);
        vaultB.claim(1, eph[0], stealth2, proofB, _sig(pks[0], vaultB, 1, stealth2));
        require(stealth2.balance == 0.2 ether, "fresh per-vault claim paid");
        // Cross-epoch replay in vault A: epoch-1 signature in epoch 2.
        (bytes32 rootA2, bytes32[] memory proofA2,,) = _tree16(vaultA, 2, 0x12E9, 0);
        avm.prank(operator);
        vaultA.openEpoch(rootA2, keccak256("ra2"), 0.2 ether, 16);
        (,,,,, uint256 claimStartA2,,) = vaultA.epochs(2);
        avm.warp(claimStartA2);
        address stealth3 = address(0x57ED03);
        avm.expectRevert();
        vaultA.claim(2, eph[0], stealth3, proofA2, sigA);
        // Even a fresh epoch-2 signature is blocked: ephemeral one-time use.
        bytes memory sigA2 = _sig(pks[0], vaultA, 2, stealth3);
        avm.expectRevert();
        vaultA.claim(2, eph[0], stealth3, proofA2, sigA2);
        // proofB1 is exercised by the cross-chain test below (separate
        // test: via_ir stack depth with both vaults' trees in one frame).
        require(proofB1.length == 4, "proof depth");
    }

    function test_atk12_claimReplayCrossChain() public {
        (, VeilVault vault) = _launch(keccak256("replay12c"), 3 ether);
        (bool ok,) = address(vault).call{value: 20 ether}("");
        require(ok, "fund");
        (bytes32 root, bytes32[] memory proof, address[] memory eph, uint256[] memory pks) =
            _tree16(vault, 1, 0x12E9, 1);
        avm.prank(operator);
        vault.openEpoch(root, keccak256("rc"), 0.2 ether, 16);
        (,,,,, uint256 claimStart,,) = vault.epochs(1);
        avm.warp(claimStart);
        address stealth = address(0x57ED04);
        bytes memory sig = _sig(pks[1], vault, 1, stealth);
        // Literal, not a stored block.chainid: via_ir rematerialises it
        // after the chainId cheatcode (same trap as block.timestamp, 11B).
        require(block.chainid == 31337, "forge home chain");
        avm.chainId(999999);
        avm.expectRevert();
        vault.claim(1, eph[1], stealth, proof, sig);
        avm.chainId(31337);
        vault.claim(1, eph[1], stealth, proof, sig);
        require(stealth.balance == 0.2 ether, "home-chain claim paid");
    }

    // ---- BUG-HUNT-12A documented bound: contributor rounding dust ----
    // Pro-rata floor division: sum of allocations <= boughtTokens and the
    // locked remainder is < contributor count in token-wei. No sweep (a
    // sweep recipient would be a new trust surface for <n wei).
    function test_atk12_contributorRoundingDustBounded_documented() public {
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("round12"), 3 ether)))));
        avm.prank(alice);
        launcher.contribute{value: 1 ether}();
        avm.prank(creator);
        launcher.contribute{value: 1 ether}();
        avm.prank(operator);
        launcher.contribute{value: 1 ether}(); // completes -> launch
        require(launcher.launched(), "launched");
        require(portal.lastMinOutput() == 400_000 ether, "minOutput floor sent to Portal");
        uint256 bought = launcher.boughtTokens();
        require(bought == 449_000 ether, "mock creator buy 44.9% of supply");
        uint256 allocSum = launcher.contributorAllocation(alice)
            + launcher.contributorAllocation(creator)
            + launcher.contributorAllocation(operator);
        require(allocSum <= bought && bought - allocSum < 3, "dust < contributor count (wei)");
        avm.prank(alice);
        launcher.claimContributor();
        avm.prank(creator);
        launcher.claimContributor();
        avm.prank(operator);
        launcher.claimContributor();
        require(AtkERC20(launcher.token()).balanceOf(address(launcher)) == bought - allocSum,
            "only rounding dust remains custodied");
    }

    // ---- BUG-HUNT-12A documented: factory rotation != instance rotation ----
    // Rotating both factories leaves existing launcher/vault guardians on
    // the old key (snapshot at creation). This is the runbook's missed-
    // registry hazard, quantified: the new factory guardian cannot veto
    // an existing vault's epoch; the old guardian still can.
    function test_atk12_factoryRotationDoesNotRotateExistingInstances_documented() public {
        (VeilLauncher launcher, VeilVault vault, uint256 epochId,,,) =
            _fundedEpochWithLauncher(keccak256("rotfleet12"));
        address newG = address(0xC0DE12);
        avm.prank(guardian);
        vaultFactory.rotateGuardian(newG);
        avm.prank(newG);
        vaultFactory.acceptGuardian();
        avm.prank(guardian);
        launcherFactory.rotateGuardian(newG);
        avm.prank(newG);
        launcherFactory.acceptGuardian();
        require(vaultFactory.guardian() == newG && launcherFactory.guardian() == newG, "factories rotated");
        require(vault.guardian() == guardian && launcher.guardian() == guardian,
            "existing instances keep old guardian");
        avm.prank(newG);
        avm.expectRevert();
        vault.vetoEpoch(epochId);
        avm.prank(guardian);
        vault.vetoEpoch(epochId); // old key still holds instance power
    }
    function _fundedEpochWithLauncher(bytes32 salt)
        internal returns (VeilLauncher launcher, VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof0)
    {
        (launcher, vault) = _launch(salt, 3 ether);
        (bool ok,) = address(vault).call{value: 20 ether}("");
        require(ok, "fund");
        epochId = 1;
        bytes32 root;
        (root, proof0, eph, pks) = _tree16(vault, epochId, 0xA11CE, 0);
        avm.prank(operator);
        vault.openEpoch(root, keccak256("leaf-list"), 0.2 ether, 16);
    }

    // ---- BUG-HUNT-13B: code-bearing stealth (contract / EIP-7702 sweeper) ----
    // A stealth recipient with code executes that code on native payout:
    // a sweeper delegate forwards the denomination to an attacker in the
    // same tx, and the nullifier is burned. Fresh stealth = plain EOA.
    function test_atk13_codeBearingStealthRejected() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("atk13sweeper"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days + 1);
        AtkSweeper sweeper = new AtkSweeper(address(0xBAD13));
        bytes memory sig = _sig(pks[0], vault, epochId, address(sweeper));
        avm.expectRevert();
        vault.claim(epochId, eph[0], address(sweeper), proof, sig);
        require(address(0xBAD13).balance == 0, "sweeper got nothing");
        require(!vault.stealthClaimed(address(sweeper)), "stealth not burned");
        // Same ephemeral re-signs to a plain EOA stealth and claims.
        address stealth = address(0x57EA13);
        vault.claim(epochId, eph[0], stealth, proof, _sig(pks[0], vault, epochId, stealth));
        require(stealth.balance == 0.2 ether, "EOA stealth paid");
    }
    function test_atk13_delegatedStealthDesignatorRejected() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("atk13-7702"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days + 1);
        AtkSweeper sweeper = new AtkSweeper(address(0xBAD14));
        address stealth = address(0x57EA14);
        // EIP-7702 delegation designator: 0xef0100 || delegate (23 bytes).
        avm.etch(stealth, abi.encodePacked(bytes3(0xef0100), address(sweeper)));
        require(stealth.code.length == 23, "designator etched");
        bytes memory sig = _sig(pks[0], vault, epochId, stealth);
        avm.expectRevert();
        vault.claim(epochId, eph[0], stealth, proof, sig);
        require(address(0xBAD14).balance == 0, "delegate swept nothing");
        // Clearing the delegation restores claimability with the same sig.
        avm.etch(stealth, "");
        vault.claim(epochId, eph[0], stealth, proof, sig);
        require(stealth.balance == 0.2 ether, "undelegated stealth paid");
    }
    function test_atk13_codeBearingEphemeralRejected() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("atk13ephcode"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days + 1);
        AtkSweeper sweeper = new AtkSweeper(address(0xBAD15));
        avm.etch(eph[0], abi.encodePacked(bytes3(0xef0100), address(sweeper)));
        address stealth = address(0x57EA15);
        bytes memory sig = _sig(pks[0], vault, epochId, stealth);
        avm.expectRevert();
        vault.claim(epochId, eph[0], stealth, proof, sig);
        avm.etch(eph[0], "");
        vault.claim(epochId, eph[0], stealth, proof, sig);
        require(stealth.balance == 0.2 ether, "plain ephemeral paid");
    }
    // Documented: 1-wei dust marking cannot be stopped on-chain without
    // converting marking into claim DoS (front-run dust -> balance check
    // reverts). Tooling must check stealth history before signing instead.
    function test_atk13_dustMarkedStealthStillClaims_documented() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("atk13dust"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA16);
        avm.deal(address(0xBAD16), 1 ether);
        avm.prank(address(0xBAD16));
        (bool ok,) = stealth.call{value: 1}("");
        require(ok && stealth.balance == 1, "dust landed");
        vault.claim(epochId, eph[0], stealth, proof, _sig(pks[0], vault, epochId, stealth));
        require(stealth.balance == 0.2 ether + 1, "marked stealth still paid");
    }
    // Documented: anyone may relay (by design); a stranger front-running
    // the mempool claim forces its timing but cannot redirect payment.
    function test_atk13_frontRunRelayCannotRedirect_documented() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("atk13relay"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA17);
        bytes memory sig = _sig(pks[0], vault, epochId, stealth);
        avm.prank(address(0xBAD17));
        vault.claim(epochId, eph[0], stealth, proof, sig);
        require(stealth.balance == 0.2 ether, "stealth paid, not relayer");
        require(address(0xBAD17).balance == 0, "relayer gained nothing");
    }

    // ---- BUG-HUNT-13C: beacon upgrade storage-layout fingerprint ----
    function test_atk13_shiftedLayoutUpgradeRejected() public {
        (, VeilVault vault) = _launch(keccak256("atk13layout"), 3 ether);
        AtkShiftedVaultImpl shifted = new AtkShiftedVaultImpl();
        avm.prank(guardian);
        avm.expectRevert();
        vaultFactory.upgradeVaultImplementation(address(shifted));
        require(vault.operator() == operator, "operator slot intact");
        AtkShiftedLauncherImpl shiftedL = new AtkShiftedLauncherImpl();
        avm.prank(guardian);
        avm.expectRevert();
        launcherFactory.upgradeLauncherImplementation(address(shiftedL));
    }
    function test_atk13_layoutlessImplUpgradeRejected() public {
        AtkLayoutlessVaultImpl impl = new AtkLayoutlessVaultImpl();
        avm.prank(guardian);
        avm.expectRevert();
        vaultFactory.upgradeVaultImplementation(address(impl));
    }
    function test_atk13_upgradePreservesState() public {
        (VeilVault vault, uint256 epochId,,,) = _fundedEpoch(keccak256("atk13upstate"), 20 ether, 0.2 ether);
        VeilVault impl = new VeilVault();
        avm.prank(guardian);
        vaultFactory.upgradeVaultImplementation(address(impl));
        require(vault.operator() == operator && vault.guardian() == guardian, "roles preserved");
        require(vault.epochCount() == epochId && vault.unallocated() == 20 ether - 3.2 ether, "epoch state preserved");
        VeilLauncher limpl = new VeilLauncher();
        avm.prank(guardian);
        launcherFactory.upgradeLauncherImplementation(address(limpl));
    }

    // ---- BUG-HUNT-13C: EIP-712 claim digest (typed-data, domain-bound) ----
    function test_atk13_eip712DigestDomainBound() public {
        (VeilVault vault, uint256 epochId, address[] memory eph, uint256[] memory pks, bytes32[] memory proof) =
            _fundedEpoch(keccak256("atk13eip712"), 20 ether, 0.2 ether);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA18);
        bytes32 domainSeparator = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256(bytes("VeilVault")), keccak256(bytes("1")), block.chainid, address(vault)));
        bytes32 structHash = keccak256(abi.encode(
            keccak256("Claim(uint256 epochId,address stealthRecipient)"), epochId, stealth));
        bytes32 expected = keccak256(abi.encodePacked(bytes2(0x1901), domainSeparator, structHash));
        require(vault.claimDigest(epochId, stealth) == expected, "EIP-712 digest");
        // Legacy personal_sign digest signature must no longer verify.
        bytes32 legacyInner = keccak256(abi.encode(address(vault), block.chainid, epochId, stealth));
        bytes32 legacyDigest = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", legacyInner));
        (uint8 v, bytes32 r, bytes32 s) = avm.sign(pks[0], legacyDigest);
        avm.expectRevert();
        vault.claim(epochId, eph[0], stealth, proof, abi.encodePacked(r, s, v));
        // Typed-data digest signature pays.
        vault.claim(epochId, eph[0], stealth, proof, _sig(pks[0], vault, epochId, stealth));
        require(stealth.balance == 0.2 ether, "EIP-712 claim paid");
    }
    // ---- BUG-HUNT-14A: gas/DoS cost surface ----
    // A quote whose balanceOf burns all forwarded gas (or return-bombs)
    // must not brick the guardian brake: _syncBestEffort exists for
    // exactly that, but an uncapped staticcall forwards 63/64 of the
    // tx gas and Solidity copies all returndata, so the brake OOGs.
    function _gasEpoch(AtkGasERC20 q) internal returns (VeilVault vault) {
        vault = _directVault(address(q));
        q.mint(address(vault), 100 ether);
        vault.sync();
        (bytes32 root,,,) = _tree16(vault, 1, 0xE14, 0);
        avm.prank(operator);
        vault.openEpoch(root, keccak256("g14"), 1 ether, 16);
    }
    function test_atk14_balanceOfGasBurnDoesNotBrickVeto() public {
        AtkGasERC20 q = new AtkGasERC20();
        VeilVault vault = _gasEpoch(q);
        q.setBalanceMode(1); // burn all forwarded gas
        avm.prank(guardian);
        (bool ok,) = address(vault).call{gas: 600_000}(abi.encodeCall(VeilVault.vetoEpoch, (1)));
        require(ok, "veto survives gas-burning balanceOf");
        require(vault.unallocated() == 100 ether, "reserve returned");
    }
    function test_atk14_balanceOfReturnBombDoesNotBrickBrakes() public {
        AtkGasERC20 q = new AtkGasERC20();
        VeilVault vault = _gasEpoch(q);
        q.setBalanceMode(2); // return 1MiB of returndata
        avm.warp(block.timestamp + 1 days + 1);
        avm.prank(guardian);
        (bool ok,) = address(vault).call{gas: 600_000}(abi.encodeCall(VeilVault.emergencyCloseEpoch, (1)));
        require(ok, "emergencyClose survives return-bomb balanceOf");
        require(vault.unallocated() == 100 ether, "reserve returned");
    }
    function test_atk14_decimalsGasBurnDoesNotBrickOpenEpoch() public {
        AtkGasERC20 q = new AtkGasERC20();
        VeilVault vault = _directVault(address(q));
        q.mint(address(vault), 100 ether);
        vault.sync();
        q.setDecimalsBurn(true);
        (bytes32 root,,,) = _tree16(vault, 1, 0xE17, 0);
        // Uncapped try decimals() forwards 63/64 of the tx gas to the
        // burner; the 1/64 left cannot finish openEpoch's writes.
        avm.prank(operator);
        (bool ok,) = address(vault).call{gas: 800_000}(
            abi.encodeCall(VeilVault.openEpoch, (root, keccak256("g14d"), 1 ether, 16)));
        require(ok, "openEpoch survives gas-burning decimals");
        require(vault.epochCount() == 1, "epoch opened");
    }
    function test_atk14_launcherRoleGasBurnDoesNotBrickClaim() public {
        AtkGasLauncher gl = new AtkGasLauncher();
        VeilVault impl = new VeilVault();
        VeilBeacon beacon = new VeilBeacon(address(impl), address(this), keccak256("VeilVault"));
        bytes memory init = abi.encodeCall(VeilVault.initialize,
            (address(0x7A11), address(0), address(gl), operator, guardian, 7 days));
        VeilVault vault = VeilVault(payable(address(new VeilBeaconProxy(address(beacon), init))));
        (bool fundOk,) = address(vault).call{value: 20 ether}("");
        require(fundOk, "fund");
        (bytes32 root, bytes32[] memory proof, address[] memory eph, uint256[] memory pks) =
            _tree16(vault, 1, 0xE15, 0);
        avm.prank(operator);
        vault.openEpoch(root, keccak256("g14b"), 0.2 ether, 16);
        avm.warp(block.timestamp + 1 days + 1);
        gl.setBurn(true); // upgraded/broken launcher role getters burn gas
        address stealth = address(0x57EA19);
        bytes memory sig = _sig(pks[0], vault, 1, stealth);
        (bool ok,) = address(vault).call{gas: 900_000}(
            abi.encodeCall(VeilVault.claim, (1, eph[0], stealth, proof, sig)));
        require(ok, "claim survives gas-burning launcher role getters");
        require(stealth.balance == 0.2 ether, "stealth paid");
    }
    // BUG-HUNT-14C: UIs must anchor phase display to chain time, not the
    // viewer's clock. chainNow() is that anchor (low-level call so this
    // test compiles and FAILs on the pre-fix source).
    function test_atk14_chainNowAnchorsPhase() public {
        (, VeilVault vault) = _launch(keccak256("atk14now"), 3 ether);
        avm.warp(1_800_000_000);
        (bool ok, bytes memory ret) =
            address(vault).call(abi.encodeWithSignature("chainNow()"));
        require(ok && ret.length == 32, "chainNow exists");
        require(abi.decode(ret, (uint256)) == 1_800_000_000, "chainNow == block.timestamp");
    }
    // Documented gas bounds (pass both ways): worst-case claim proof
    // depth (65536 leaves) and openEpoch after 40 epochs stay far below
    // any BSC block gas limit (35M-80M across recent forks).
    function test_atk14_gasBoundsDepth16AndManyEpochs_documented() public {
        VeilVault vault = _directVault(address(0));
        avm.deal(address(vault), 60_000 ether);
        uint256 pk = 0xE16;
        address eph = avm.addr(pk);
        bytes32 node = vault.leafOf(1, eph);
        bytes32[] memory proof = new bytes32[](16);
        for (uint256 i = 0; i < 16; ++i) {
            proof[i] = keccak256(abi.encode("sib14", i));
            node = _pair(node, proof[i]);
        }
        avm.prank(operator);
        vault.openEpoch(node, keccak256("g14c"), 0.2 ether, 65536);
        avm.warp(block.timestamp + 1 days + 1);
        address stealth = address(0x57EA1A);
        uint256 g0 = gasleft();
        vault.claim(1, eph, stealth, proof, _sig(pk, vault, 1, stealth));
        uint256 claimGas = g0 - gasleft();
        require(stealth.balance == 0.2 ether, "depth-16 claim paid");
        require(claimGas < 500_000, "depth-16 claim gas bound");
        // 40 open/veto cycles, then measure the 41st openEpoch
        // (rolling-window scan is capped at the last 32 epochs).
        VeilVault v2 = _directVault(address(0));
        avm.deal(address(v2), 1000 ether);
        for (uint256 i = 0; i < 40; ++i) {
            avm.prank(operator);
            v2.openEpoch(keccak256(abi.encode("r14", i)), keccak256("d14"), 0.2 ether, 16);
            avm.prank(guardian);
            v2.vetoEpoch(i + 1);
            avm.warp(v2.challengeUntil() + 1);
        }
        avm.prank(operator);
        uint256 g1 = gasleft();
        v2.openEpoch(keccak256("r14-final"), keccak256("d14"), 0.2 ether, 16);
        uint256 openGas = g1 - gasleft();
        require(openGas < 350_000, "openEpoch gas bound after 40 epochs");
    }

    // ---- BUG-HUNT-15A: chain evolution / precompile-range role addresses ----
    // BSC Jenner (2026-12-08) added a millisecond-timestamp precompile at
    // 0x70; Hooke (Chapel 2026-12-21) adds ML-DSA/SLH-DSA verify at
    // 0x71/0x72. EIP-1352 reserves 0x00-0xff for precompiles/system: no
    // key controls them and they cannot originate calls, so a guardian
    // there can never veto/rotate/upgrade (factory guardian = upgrade
    // authority bricked forever), an operator there can never open an
    // epoch, and a one-step rotateOperator there kills epochs until the
    // guardian notices. Stealth/refund recipients already reject
    // <0x100; role addresses did not.
    function test_atk15_precompileGuardianFactoryRejected() public {
        avm.expectRevert();
        new VeilVaultFactory(address(portal), address(0x70), address(launcherFactory));
        avm.expectRevert();
        new VeilLauncherFactory(address(portal), address(0x71), address(vaultFactory));
    }
    function test_atk15_precompileOperatorAndCreatorRejected() public {
        VeilConfig memory c = _config(keccak256("atk15op"), 3 ether);
        c.operator = address(0x72);
        avm.prank(creator);
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
        avm.deal(address(0x70), 1 ether);
        avm.prank(address(0x70));
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("atk15cr"), 3 ether)));
    }
    function test_atk15_precompileRoleRotationRejected() public {
        (VeilLauncher launcher, VeilVault vault) = _launch(keccak256("atk15rot"), 3 ether);
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateOperator(address(0x70));
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateGuardian(address(0x71));
        avm.prank(guardian);
        avm.expectRevert();
        launcher.rotateGuardian(address(0x72));
        avm.prank(guardian);
        avm.expectRevert();
        vaultFactory.rotateGuardian(address(0x70));
        avm.prank(guardian);
        avm.expectRevert();
        launcherFactory.rotateGuardian(address(0x71));
        require(vault.operator() == operator && vault.guardian() == guardian, "roles unchanged");
    }

    // ---- BUG-HUNT-16A: event-log completeness / indexer reconstruction ----
    // An indexer that only consumes logs (the standard subgraph model)
    // could not reconstruct initial roles/config: neither initialize()
    // emitted anything (OpenZeppelin Initializable emits Initialized),
    // and a balance shortfall emitted RevenueSynced(0, unallocated) --
    // the shortfall amount and reserveShortfall were unrecoverable from
    // logs, so accounted/unallocated/reserve diverged silently.
    function _hasTopic(AtkLog[] memory logs, bytes32 topic, address emitter) internal pure returns (bool) {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == topic) return true;
        }
        return false;
    }
    function test_atk16_initializeEventsForIndexer() public {
        avm.recordLogs();
        (VeilLauncher launcher, VeilVault vault) = _launch(keccak256("atk16init"), 3 ether);
        AtkLog[] memory logs = avm.getRecordedLogs();
        require(_hasTopic(logs,
            keccak256("LauncherInitialized(address,address,address,address,address,address,uint256,uint256,uint256,bytes32,string,string,bytes32)"),
            address(launcher)), "LauncherInitialized log missing");
        require(_hasTopic(logs,
            keccak256("VaultInitialized(address,address,address,address,address,uint256)"),
            address(vault)), "VaultInitialized log missing");
    }
    function test_atk16_revenueShortfallEventCarriesAmount() public {
        AtkERC20 q = new AtkERC20();
        VeilVault vault = _directVault(address(q));
        q.mint(address(vault), 100 ether);
        vault.sync();
        // Issuer clawback / rebase down: balance drops below accounted.
        avm.prank(address(vault));
        q.transfer(address(0xBEEF), 30 ether);
        avm.recordLogs();
        vault.sync();
        AtkLog[] memory logs = avm.getRecordedLogs();
        require(vault.unallocated() == 70 ether, "shortfall absorbed by unallocated");
        require(_hasTopic(logs,
            keccak256("RevenueShortfall(uint256,uint256,uint256)"),
            address(vault)), "RevenueShortfall log missing");
        // The ambiguous RevenueSynced(0, ...) must not be the shortfall signal.
        require(!_hasTopic(logs, keccak256("RevenueSynced(uint256,uint256)"), address(vault)),
            "shortfall must not emit RevenueSynced(0)");
    }

    // ---- BUG-HUNT-17A: unbounded identity strings / fee-config array ----
    // name/symbol/meta had no length bound: a creator could store
    // kilobyte-scale strings that every description() reader, indexer
    // (LauncherInitialized carries name/symbol) and the Portal token
    // creation must then copy forever; description() was already
    // asserted <4KB for the demo config but nothing enforced it for
    // arbitrary creators. Likewise newVault scanned an unbounded
    // feeConfigs array. Bounds must reject at creation, not after raise.
    function _repeat(uint256 n) internal pure returns (string memory) {
        bytes memory b = new bytes(n);
        for (uint256 i = 0; i < n; ++i) b[i] = "A";
        return string(b);
    }
    function test_atk17_oversizedNameRejected() public {
        VeilConfig memory c = _config(keccak256("atk17name"), 3 ether);
        c.name = _repeat(4096);
        avm.prank(creator);
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
    }
    function test_atk17_oversizedSymbolRejected() public {
        VeilConfig memory c = _config(keccak256("atk17sym"), 3 ether);
        c.symbol = _repeat(1024);
        avm.prank(creator);
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
    }
    function test_atk17_oversizedMetaRejected() public {
        VeilConfig memory c = _config(keccak256("atk17meta"), 3 ether);
        c.meta = _repeat(8192);
        avm.prank(creator);
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
    }
    function test_atk17_boundaryStringsAccepted() public {
        VeilConfig memory c = _config(keccak256("atk17ok"), 3 ether);
        c.name = _repeat(128); c.symbol = _repeat(64); c.meta = _repeat(512);
        avm.prank(creator);
        address launcher = portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
        require(bytes(VeilLauncher(payable(launcher)).description()).length < 4096,
            "description bounded at max strings");
    }
    function test_atk17_feeConfigArrayBounded() public {
        (VeilLauncher launcher,) = _launch(keccak256("atk17fee"), 3 ether);
        CreateTaxTokenParams memory p;
        p.totalSupply = 1_000_000 ether; p.poolToken = p.totalSupply;
        p.poolQuote = 1 ether; p.creatorBuyQuote = 1 ether;
        p.feeConfigs = new FeeConfig[](64);
        bytes memory vaultData = abi.encode(address(launcher), operator, uint16(7), address(0));
        p.feeConfigs[0] = FeeConfig({feeType: FeeSlotType.VAULT, bps: 9000,
            configData: abi.encode(FeeConfigVault({vaultFactory: address(vaultFactory), vaultData: vaultData}))});
        for (uint256 i = 1; i < 64; ++i) {
            p.feeConfigs[i] = FeeConfig({feeType: FeeSlotType.NONE, bps: 0, configData: ""});
        }
        Distribution memory d;
        avm.prank(address(portal));
        avm.expectRevert();
        vaultFactory.newVault(address(0x7A17), address(launcher), 0, abi.encode(p, d));
    }

    // ---- FINAL-A: beacon born pointing at a proxy / frozen owner ----
    function test_atk18_beaconBornPointingAtProxyRejected() public {
        (, VeilVault vault) = _launch(keccak256("atk18beacon"), 3 ether);
        // Pre-fix the constructor accepted a live proxy as the initial
        // implementation (kind/layout/initialized all forward), letting
        // the inner beacon's owner upgrade this fleet past the outer
        // beacon's owner + layout pin.
        try new VeilBeacon(address(vault), address(this), keccak256("VeilVault")) {
            revert("beacon born pointing at proxy must revert");
        } catch {}
        VeilVault impl = new VeilVault();
        try new VeilBeacon(address(impl), address(impl), keccak256("VeilVault")) {
            revert("beacon owner==impl must revert");
        } catch {}
        // A fresh implementation with a real owner still constructs.
        VeilBeacon b = new VeilBeacon(address(impl), address(this), keccak256("VeilVault"));
        require(b.implementation() == address(impl) && b.owner() == address(this), "beacon born sane");
        require(b.expectedKind() == keccak256("VeilVault"), "kind pinned");
        require(b.expectedLayout() == impl.veilStorageLayout(), "layout pinned");
        // Direct upgradeTo by a non-owner reverts (factory is the owner
        // of the production beacons; guardian acts through it).
        VeilBeacon prodBeacon = vaultFactory.beacon();
        avm.prank(alice);
        avm.expectRevert();
        prodBeacon.upgradeTo(address(impl));
    }

    // ---- FINAL-A: vault quote == tax token rejected at initialize ----
    function test_atk18_vaultTaxEqualsQuoteRejected() public {
        (VeilLauncher launcher,) = _launch(keccak256("atk18taxquote"), 3 ether);
        address token = launcher.token();
        bytes memory init = abi.encodeCall(VeilVault.initialize,
            (token, token, address(launcher), operator, guardian, 7 days));
        address beaconAddr = address(vaultFactory.beacon());
        try new VeilBeaconProxy(beaconAddr, init) {
            revert("tax==quote vault must revert");
        } catch {}
    }

    // ---- FINAL-A: clone launcher bounds/separation in initialize ----
    function test_atk18_cloneLauncherBoundsAndSeparation() public {
        VeilConfig memory c = _config(keccak256("atk18clone1"), 3 ether);
        c.claimDays = 1; // factory rejects; clone init must too
        address beaconAddr = address(launcherFactory.beacon());
        bytes memory init = abi.encodeCall(VeilLauncher.initialize,
            (address(portal), creator, guardian, address(vaultFactory), c));
        try new VeilBeaconProxy{value: 0.005 ether}(beaconAddr, init) {
            revert("clone claimDays=1 must revert");
        } catch {}
        c = _config(keccak256("atk18clone2"), 3 ether);
        c.saleDays = 31;
        init = abi.encodeCall(VeilLauncher.initialize,
            (address(portal), creator, guardian, address(vaultFactory), c));
        try new VeilBeaconProxy{value: 0.005 ether}(beaconAddr, init) {
            revert("clone saleDays=31 must revert");
        } catch {}
        c = _config(keccak256("atk18clone3"), 3 ether);
        init = abi.encodeCall(VeilLauncher.initialize,
            (address(portal), creator, address(portal), address(vaultFactory), c));
        try new VeilBeaconProxy{value: 0.005 ether}(beaconAddr, init) {
            revert("clone guardian=hub must revert");
        } catch {}
    }

    // ---- FINAL-A: invalid UTF-8 identity strings rejected ----
    function test_atk18_invalidUtf8IdentityRejected() public {
        string[4] memory bad = [
            string(bytes(hex"fffe")),        // invalid lead bytes
            string(bytes(hex"c080")),        // overlong NUL
            string(bytes(hex"eda080")),      // surrogate U+D800
            string(bytes(hex"e99a"))         // truncated sequence
        ];
        for (uint256 i = 0; i < bad.length; ++i) {
            VeilConfig memory c = _config(keccak256(abi.encode("atk18utf", i)), 3 ether);
            c.name = bad[i];
            avm.prank(creator);
            avm.expectRevert();
            portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
        }
        // Legit multibyte (CJK + emoji) still creates.
        VeilConfig memory ok = _config(keccak256("atk18utfok"), 3 ether);
        ok.name = unicode"Veil 隐私 🦊";
        ok.symbol = unicode"隐私";
        avm.prank(creator);
        address launcher = portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(ok));
        require(VeilLauncher(payable(launcher)).initialized(), "multibyte launcher created");
    }

    // ---- FINAL-A: launcher token reads are gas-capped / bomb-proof ----
    function test_atk18_launcherBalanceOfGasBurnBounded() public {
        AtkGasQuoteERC20 q = new AtkGasQuoteERC20();
        VeilConfig memory c = _config(keccak256("atk18gasquote"), 1600 ether);
        c.quoteToken = address(q);
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(c))));
        q.mint(alice, 2000 ether);
        avm.prank(alice);
        q.approve(address(launcher), 2000 ether);
        avm.prank(alice);
        launcher.contributeQuote(1 ether);
        avm.prank(creator);
        launcher.cancel();
        // Armed balanceOf burns all forwarded gas / return-bombs.
        // Pre-fix the interface call consumed the whole stipend;
        // post-fix the capped read fails fast and the refund right
        // is preserved for a later retry.
        for (uint8 mode = 1; mode <= 2; ++mode) {
            q.setBalanceMode(mode);
            uint256 g0 = gasleft();
            avm.prank(alice);
            (bool ok,) = address(launcher).call{gas: 1_000_000}(
                abi.encodeWithSelector(VeilLauncher.refund.selector));
            uint256 used = g0 - gasleft();
            require(!ok, "refund against broken quote reverts");
            require(used < 400_000, "refund gas bounded despite burning balanceOf");
            require(launcher.contributions(alice) == 1 ether, "contribution preserved");
        }
        q.setBalanceMode(0);
        avm.prank(alice);
        launcher.refund();
        require(q.balanceOf(alice) == 2000 ether, "refund lands after quote recovers");
    }

    // ---- FINAL-A: factory creator/operator separation completion ----
    function test_atk18_factoryCreatorOperatorSeparation() public {
        avm.deal(address(portal), 10 ether);
        VeilConfig memory c = _config(keccak256("atk18creatorhub"), 3 ether);
        avm.prank(address(portal));
        avm.expectRevert();
        launcherFactory.newLauncher{value: 0.005 ether}(address(portal), abi.encode(c));
        avm.prank(address(portal));
        avm.expectRevert();
        launcherFactory.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
    }
    function test_atk18_vaultFactoryOperatorSeparation() public {
        avm.deal(address(portal), 10 ether);
        (VeilLauncher launcher,) = _launch(keccak256("atk18opsep"), 3 ether);
        CreateTaxTokenParams memory p;
        p.totalSupply = 1_000_000 ether; p.poolToken = p.totalSupply;
        p.poolQuote = 1 ether; p.creatorBuyQuote = 1 ether;
        p.feeConfigs = new FeeConfig[](1);
        bytes memory vaultData = abi.encode(address(launcher), address(launcherFactory), uint16(7), address(0));
        p.feeConfigs[0] = FeeConfig({feeType: FeeSlotType.VAULT, bps: 9000,
            configData: abi.encode(FeeConfigVault({vaultFactory: address(vaultFactory), vaultData: vaultData}))});
        Distribution memory d;
        avm.prank(address(portal));
        avm.expectRevert();
        vaultFactory.newVault(address(0x7A18), address(launcher), 0, abi.encode(p, d));
    }

    // ---- FINAL-A: zero pool from Portal is not a launch ----
    function test_atk18_zeroPoolLaunchReverts() public {
        portal.setZeroPool(true);
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("atk18zeropool"), 3 ether)))));
        avm.prank(alice);
        avm.expectRevert();
        launcher.contribute{value: 3 ether}();
        require(!launcher.launched() && launcher.raised() == 0, "zero-pool launch rolled back");
        portal.setZeroPool(false);
    }

    // ---- FINAL-A: launcher guardian cannot rotate onto the token ----
    function test_atk18_launcherGuardianRotationToTokenRejected() public {
        (VeilLauncher launcher,) = _launch(keccak256("atk18gtoken"), 3 ether);
        address tokenAddr = launcher.token();
        avm.prank(guardian);
        avm.expectRevert();
        launcher.rotateGuardian(tokenAddr);
        avm.prank(guardian);
        avm.expectRevert();
        launcher.cancelGuardianRotation(); // no pending proposal
    }

    // ---- FINAL-A: entry-point coverage (views, guards, getters) ----
    function test_atk18_entryCoverageViews() public {
        (VeilLauncher launcher, VeilVault vault) = _launch(keccak256("atk18views"), 3 ether);
        require(launcher.poolQuoteAmount() == 1.5 ether, "pool half");
        require(launcher.creatorBuyAmount() == 1.5 ether, "buy half");
        require(launcher.initialized() && vault.initialized(), "initialized true");
        require(launcher.veilKind() == keccak256("VeilLauncher"), "launcher kind");
        require(vault.veilKind() == keccak256("VeilVault"), "vault kind");
        require(vault.veilStorageLayout() == vaultFactory.beacon().expectedLayout(), "vault layout pin");
        require(launcher.veilStorageLayout() == launcherFactory.beacon().expectedLayout(), "launcher layout pin");
        bytes32 ds = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256(bytes("VeilVault")), keccak256(bytes("1")), block.chainid, address(vault)));
        require(vault.domainSeparator() == ds, "domain separator recomputes");
        require(vault.nullifierOf(1, alice) ==
            keccak256(abi.encode(address(vault), block.chainid, uint256(1), alice)), "nullifier recomputes");
        require(vault.leafOf(1, alice) ==
            keccak256(abi.encode(block.chainid, address(vault), uint256(1), alice)), "leaf recomputes");
        require(vault.isStandardDenomination(5) && !vault.isStandardDenomination(3)
            && !vault.isStandardDenomination(0), "denomination table");
        require(VeilBeaconProxy(payable(address(vault))).beacon() == address(vaultFactory.beacon()),
            "proxy beacon getter");
        require(vaultFactory.hub() == address(portal) && vaultFactory.guardian() == guardian
            && vaultFactory.launcherFactory() == address(launcherFactory), "vault factory getters");
        require(launcherFactory.hub() == address(portal)
            && launcherFactory.pairedVaultFactory() == address(vaultFactory), "launcher factory getters");
        // Native-quote launcher: clearHubAllowance is ERC20-only.
        avm.expectRevert();
        launcher.clearHubAllowance();
        // Plain BNB to a launcher reverts (no receive); to the vault it
        // is revenue recognised by sync.
        (bool okL,) = address(launcher).call{value: 0.1 ether}("");
        require(!okL, "launcher rejects plain BNB");
        uint256 before = vault.unallocated();
        (bool okV,) = address(vault).call{value: 0.25 ether}("");
        require(okV, "vault receives native revenue");
        vault.sync();
        require(vault.unallocated() == before + 0.25 ether, "sync credits native delta");
        // Wrong-mode contributions revert.
        avm.prank(alice);
        avm.expectRevert();
        launcher.contributeQuote(1 ether);
        // Factory cancel with no pending proposal reverts (both).
        avm.prank(guardian);
        avm.expectRevert();
        vaultFactory.cancelGuardianRotation();
        avm.prank(guardian);
        avm.expectRevert();
        launcherFactory.cancelGuardianRotation();
    }

    function test_atk18_entryCoverageRecipientGuards() public {
        avm.prank(creator);
        VeilLauncher launcher = VeilLauncher(payable(portal.newLauncher{value: 0.005 ether}(
            address(launcherFactory), abi.encode(_config(keccak256("atk18recip"), 4 ether)))));
        avm.prank(alice);
        launcher.contribute{value: 1 ether}();
        // contribute() is the native path; it works pre-cancel, and
        // refundTo refuses zero/precompile/hub/self recipients.
        avm.prank(creator);
        launcher.cancel();
        address[4] memory bad = [address(0), address(0x42), address(portal), address(launcher)];
        for (uint256 i = 0; i < bad.length; ++i) {
            avm.prank(alice);
            avm.expectRevert();
            launcher.refundTo(bad[i]);
        }
        avm.prank(alice);
        launcher.refundTo(address(0xBEEF18));
        require(address(0xBEEF18).balance == 1 ether, "refund to chosen recipient");
        // Contributor-claim recipient guard on a launched launcher.
        (VeilLauncher launchedLauncher,) = _launch(keccak256("atk18recip2"), 3 ether);
        avm.prank(alice);
        avm.expectRevert();
        launchedLauncher.claimContributorTo(address(0x42));
        avm.prank(alice);
        launchedLauncher.claimContributorTo(address(0xBEEF19));
        require(AtkERC20(launchedLauncher.token()).balanceOf(address(0xBEEF19)) > 0,
            "contributor allocation to chosen recipient");
    }

    // ---- C1 (VERIFY, v18): quoteToken must not equal any role/system
    // address. Pre-fix guardian/creator == quote created a launcher whose
    // launch always reverted in VeilVault.initialize, locking the raise
    // until saleDeadline (up to 30 days).
    function test_atk19_quoteEqualsGuardianRejected() public {
        AtkERC20 q = new AtkERC20();
        AtkPortal p2 = new AtkPortal();
        (, VeilLauncherFactory lf2) = new AtkFactoryHelper().deploy(address(p2), address(q));
        VeilConfig memory c = _config(keccak256("atk19qguard"), 1600 ether);
        c.quoteToken = address(q);
        avm.prank(creator);
        avm.expectRevert();
        p2.newLauncher{value: 0.005 ether}(address(lf2), abi.encode(c));
    }
    function test_atk19_quoteEqualsCreatorRejected() public {
        AtkERC20 q = new AtkERC20();
        avm.deal(address(q), 1 ether);
        VeilConfig memory c = _config(keccak256("atk19qcreator"), 1600 ether);
        c.quoteToken = address(q);
        avm.prank(address(q));
        avm.expectRevert();
        portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
    }
    function test_atk19_quoteEqualsSystemRejected() public {
        address[5] memory bad = [address(portal), address(vaultFactory),
            address(launcherFactory), address(launcherFactory.beacon()),
            address(vaultFactory.beacon())];
        for (uint256 i = 0; i < bad.length; ++i) {
            VeilConfig memory c = _config(keccak256(abi.encode("atk19qsys", i)), 1600 ether);
            c.quoteToken = bad[i];
            avm.prank(creator);
            avm.expectRevert();
            portal.newLauncher{value: 0.005 ether}(address(launcherFactory), abi.encode(c));
        }
    }
    function test_atk19_vaultQuoteEqualsLauncherOrCreatorRejected() public {
        (VeilLauncher launcher,) = _launch(keccak256("atk19vaultq"), 3 ether);
        AtkERC20 tax = new AtkERC20();
        address[4] memory bad = [address(launcher), creator, address(portal), address(vaultFactory)];
        address beaconAddr = address(vaultFactory.beacon());
        for (uint256 i = 0; i < bad.length; ++i) {
            bytes memory init = abi.encodeCall(VeilVault.initialize,
                (address(tax), bad[i], address(launcher), operator, guardian, 7 days));
            avm.expectRevert();
            new VeilBeaconProxy(beaconAddr, init);
        }
    }

    // ---- DEEP (2026-12-30): role-matrix completion + state combos ----
    function test_atk20_factoryGuardianRotationToPairedBeaconRejected() public {
        address vb = address(vaultFactory.beacon());
        address lb = address(launcherFactory.beacon());
        avm.prank(guardian);
        avm.expectRevert();
        launcherFactory.rotateGuardian(vb);
        avm.prank(guardian);
        avm.expectRevert();
        vaultFactory.rotateGuardian(lb);
        (VeilLauncher launcher, VeilVault vault) = _launch(keccak256("atk20rot"), 3 ether);
        avm.prank(guardian);
        avm.expectRevert();
        launcher.rotateGuardian(vb);
        avm.prank(guardian);
        avm.expectRevert();
        launcher.rotateGuardian(lb);
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateGuardian(lb);
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateGuardian(vb);
        avm.prank(guardian);
        avm.expectRevert();
        vault.rotateGuardian(address(launcherFactory));
    }
    function test_atk20_vaultTaxEqualsCreatorOrHubOrFactoryRejected() public {
        (VeilLauncher launcher,) = _launch(keccak256("atk20tax"), 3 ether);
        AtkERC20 q = new AtkERC20();
        address[3] memory bad = [creator, address(portal), address(vaultFactory)];
        address beaconAddr = address(vaultFactory.beacon());
        for (uint256 i = 0; i < bad.length; ++i) {
            bytes memory init = abi.encodeCall(VeilVault.initialize,
                (bad[i], address(q), address(launcher), operator, guardian, 7 days));
            avm.expectRevert();
            new VeilBeaconProxy(beaconAddr, init);
        }
    }
    function test_atk20_openEpochHugeDenominationCleanRevert() public {
        (, VeilVault vault) = _launch(keccak256("atk20huge"), 3 ether);
        (bool ok,) = address(vault).call{value: 100 ether}("");
        require(ok, "fund");
        avm.prank(operator);
        (bool success, bytes memory ret) = address(vault).call(
            abi.encodeCall(VeilVault.openEpoch, (keccak256("r"), keccak256("d"), 10 ** 77, 16)));
        require(!success, "huge denomination must revert");
        require(ret.length >= 4, "revert data present");
        bytes4 sel;
        assembly { sel := mload(add(ret, 32)) }
        require(sel != bytes4(0x4e487b71), "clean error, not arithmetic panic");
    }
    function test_atk20_rotateOperatorVetoesChallengeEpochOnly() public {
        (VeilVault vault, uint256 epoch1, address[] memory eph, uint256[] memory pks, bytes32[] memory proof0) =
            _fundedEpoch(keccak256("atk20combo"), 100 ether, 1 ether);
        avm.warp(block.timestamp + 1 days + 1); // epoch1 claimable
        (bytes32 root2,,,) = _tree16(vault, 2, 0xB0B, 0);
        avm.prank(operator);
        vault.openEpoch(root2, keccak256("leaf-list-2"), 1 ether, 16);
        address newOp = address(0xC0DE09);
        avm.prank(guardian);
        vault.rotateOperator(newOp); // vetoes epoch2 (challenge), not epoch1
        (,,,,,, , bool closed2) = vault.epochs(2);
        require(closed2, "epoch2 vetoed by rotation");
        address stealth = address(0x57EA17);
        vault.claim(epoch1, eph[0], stealth, proof0, _sig(pks[0], vault, epoch1, stealth));
        require(stealth.balance == 1 ether, "epoch1 claim still pays");
        avm.prank(guardian);
        vault.emergencyCloseEpoch(epoch1);
        avm.expectRevert();
        vault.closeEpoch(epoch1);
        avm.prank(guardian);
        avm.expectRevert();
        vault.vetoEpoch(epoch1);
        avm.prank(guardian);
        avm.expectRevert();
        vault.emergencyCloseEpoch(epoch1);
    }

}

/// @dev BUG-HUNT-13B: sweeper delegate/contract stealth recipient.
contract AtkSweeper {
    address public immutable loot;
    constructor(address loot_) { loot = loot_; }
    receive() external payable {
        (bool ok,) = loot.call{value: msg.value}("");
        require(ok, "sweep");
    }
}
/// @dev BUG-HUNT-13C: same kind + disabled initializer, shifted layout.
contract AtkShiftedVaultImpl {
    uint256 public inserted;
    address public taxToken;
    bool internal _initialized = true;
    function initialized() external payable returns (bool) { return _initialized; }
    function veilKind() external pure returns (bytes32) { return keccak256("VeilVault"); }
    function veilStorageLayout() external pure returns (bytes32) { return keccak256("shifted-vault-layout"); }
}
contract AtkShiftedLauncherImpl {
    uint256 public inserted;
    address public hub;
    bool internal _initialized = true;
    function initialized() external payable returns (bool) { return _initialized; }
    function veilKind() external pure returns (bytes32) { return keccak256("VeilLauncher"); }
    function veilStorageLayout() external pure returns (bytes32) { return keccak256("shifted-launcher-layout"); }
}
/// @dev BUG-HUNT-13C: kind + initializer only, no layout fingerprint.
contract AtkLayoutlessVaultImpl {
    bool internal _initialized = true;
    function initialized() external payable returns (bool) { return _initialized; }
    function veilKind() external pure returns (bytes32) { return keccak256("VeilVault"); }
}

/// @dev BUG-HUNT-14A: quote token whose balanceOf/decimals burn gas or
///      return-bomb once armed (broken/paused/upgrade-accident quote).
contract AtkGasERC20 {
    uint8 public balanceMode; // 0 normal, 1 burn, 2 return-bomb
    bool public decimalsBurn;
    mapping(address => uint256) public balanceOfMap;
    function setBalanceMode(uint8 m) external { balanceMode = m; }
    function setDecimalsBurn(bool b) external { decimalsBurn = b; }
    function mint(address to, uint256 amount) external { balanceOfMap[to] += amount; }
    function decimals() external view returns (uint8) {
        if (decimalsBurn) { assembly { for { } 1 { } { } } }
        return 18;
    }
    function balanceOf(address a) external view returns (uint256) {
        if (balanceMode == 1) { assembly { for { } 1 { } { } } }
        if (balanceMode == 2) { assembly { return(0, 1048576) } }
        return balanceOfMap[a];
    }
    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOfMap[msg.sender] >= amount, "bal");
        balanceOfMap[msg.sender] -= amount; balanceOfMap[to] += amount; return true;
    }
}
/// @dev BUG-HUNT-14A: launcher whose role getters burn gas once armed
///      (bad beacon upgrade); claim/rotation separation checks call them.
contract AtkGasLauncher {
    bool public burn;
    function setBurn(bool b) external { burn = b; }
    function _maybeBurn() internal view { if (burn) { assembly { for { } 1 { } { } } } }
    function creator() external view returns (address) { _maybeBurn(); return address(0xC14); }
    function hub() external view returns (address) { _maybeBurn(); return address(0xC15); }
    function vaultFactory() external view returns (address) { _maybeBurn(); return address(0xC16); }
}

/// @dev FINAL-A: ERC20 quote whose balanceOf burns gas / return-bombs
///      once armed; transfer paths stay honest so only the launcher's
///      balance measurements are under attack.
contract AtkGasQuoteERC20 {
    uint8 public balanceMode; // 0 normal, 1 burn, 2 return-bomb
    mapping(address => uint256) public balanceOfMap;
    mapping(address => mapping(address => uint256)) public allowance;
    function setBalanceMode(uint8 m) external { balanceMode = m; }
    function mint(address to, uint256 amount) external { balanceOfMap[to] += amount; }
    function decimals() external pure returns (uint8) { return 18; }
    function balanceOf(address a) external view returns (uint256) {
        if (balanceMode == 1) { assembly { for { } 1 { } { } } }
        if (balanceMode == 2) { assembly { return(0, 1048576) } }
        return balanceOfMap[a];
    }
    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount; return true;
    }
    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOfMap[msg.sender] >= amount, "bal");
        balanceOfMap[msg.sender] -= amount; balanceOfMap[to] += amount; return true;
    }
    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(balanceOfMap[from] >= amount, "bal");
        require(allowance[from][msg.sender] >= amount, "allow");
        allowance[from][msg.sender] -= amount;
        balanceOfMap[from] -= amount; balanceOfMap[to] += amount; return true;
    }
}

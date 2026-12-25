// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {VeilVault} from "../src/VeilVault.sol";
import {VeilLauncher, VeilConfig} from "../src/VeilLauncher.sol";
import {VeilLauncherFactory, VeilVaultFactory} from "../src/VeilFactories.sol";
import {IPortal, IERC20} from "../src/FlapTypes.sol";

interface VmFork {
    function prank(address) external;
    function startPrank(address) external;
    function stopPrank() external;
    function deal(address, uint256) external;
    function warp(uint256) external;
    function sign(uint256, bytes32) external returns (uint8, bytes32, bytes32);
    function addr(uint256) external returns (address);
    function createSelectFork(string calldata) external returns (uint256);
    function envOr(string calldata, string calldata) external returns (string memory);
    function skip(bool) external;
}

VmFork constant vmf = VmFork(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

interface IMockUSD is IERC20 {
    function mint(address to, uint256 amount) external;
}

interface IRouter {
    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;
}

interface ITaxToken {
    function taxProcessor() external view returns (address);
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

interface ITaxProcessor {
    function dispatch() external;
}

/// @notice Live-fork test against the real BNB Testnet Portal (chain 97).
///         Skipped unless BSC_TESTNET_RPC_URL is set. Validates, with no real funds:
///         factory deployment, Portal.newLauncher with an un-enabled factory,
///         launchTaxTokenV2 with a MockUSD quote, tax generation + dispatch into
///         VeilVault, and a full epoch claim.
contract VeilForkTest {
    address constant PORTAL = 0x000042108465206185A077Edc3F3fd2b49060000;
    address constant GUARDIAN = 0x00004d58290854c5E9880F4b5B1993c6Ad8b0000;
    address constant MOCK_USD = 0x190C989D5665a0e404B444b53CAE9AbCfb600157;
    address constant TOKEN_IMPL = 0x7777c57ff7dc441c1715b2e36fa581c48B782222;
    address constant V2_ROUTER = 0xc9D63ddCB9549578057EAB6A83a543DdFEE2b8c3;

    address creator = address(0xC0DE11);
    address trader = address(0xC0DE12);

    function _createAddr(address deployer, uint256 nonce) internal pure returns (address) {
        bytes memory enc = abi.encodePacked(bytes1(0xd6), bytes1(0x94), deployer, bytes1(uint8(nonce)));
        return address(uint160(uint256(keccak256(enc))));
    }

    // Salt is single-use on the live Portal: mine a fresh one
    // (script/mine_salt.py, token ends in 0x7777) and pass VEIL_FORK_SALT_HEX.
    // The v5 salt is consumed; hardcoding it made this test unreproducible.

    function test_fork_fullFlow() public {
        string memory rpc = vmf.envOr("BSC_TESTNET_RPC_URL", "");
        string memory saltHex = vmf.envOr("VEIL_FORK_SALT_HEX", "");
        if (bytes(rpc).length == 0 || bytes(saltHex).length == 0) vmf.skip(true); // SKIPPED, not PASS
        vmf.createSelectFork(rpc);
        require(block.chainid == 97, "chain 97");

        // Factories (circular pairing by CREATE prediction; test contract nonce: 1,2)
        address predictedLauncherFactory = _createAddr(address(this), 2);
        VeilVaultFactory vaultFactory = new VeilVaultFactory(PORTAL, GUARDIAN, predictedLauncherFactory);
        VeilLauncherFactory launcherFactory = new VeilLauncherFactory(PORTAL, GUARDIAN, address(vaultFactory));
        require(address(launcherFactory) == predictedLauncherFactory, "prediction");

        vmf.deal(creator, 10 ether);
        vmf.deal(trader, 10 ether);
        IMockUSD(MOCK_USD).mint(creator, 100_000 ether);
        IMockUSD(MOCK_USD).mint(trader, 100_000 ether);

        VeilConfig memory c;
        c.name = "VeilVault Demo";
        c.symbol = "VEIL";
        c.meta = "bafkreif2frph4nrz3qedihep7q57fzqutwogivp5jigy2jo7b7ietl6hlq";
        c.saltHex = saltHex;
        c.targetRaise = 1600 ether; // half pools: 800 MockUSD clears $750 floor; half contributor buy
        c.saleDays = 1;
        c.claimDays = 7;
        c.quoteToken = MOCK_USD;
        c.operator = address(0x635ecFD441Fd12c28280934A03d79a901088cAB2);

        uint256 fee = IPortal(PORTAL).SALT_LOCK_FEE();
        vmf.prank(creator);
        address launcherAddr = IPortal(PORTAL).newLauncher{value: fee}(address(launcherFactory), abi.encode(c));
        VeilLauncher launcher = VeilLauncher(payable(launcherAddr));
        require(
            IPortal(PORTAL).getLauncher(launcherAddr).launcherFactory == address(launcherFactory), "portal record"
        );

        vmf.startPrank(creator);
        IERC20(MOCK_USD).approve(launcherAddr, 1600 ether);
        launcher.contributeQuote(1600 ether);
        vmf.stopPrank();
        require(launcher.launched(), "launched");
        address token = launcher.token();
        require(token != address(0) && uint16(uint160(token)) == 0x7777, "token vanity");
        (address vaultAddr, address vaultFactoryAddr) = IPortal(PORTAL).getLaunchVault(token);
        require(vaultFactoryAddr == address(vaultFactory), "vault provenance");
        VeilVault vault = VeilVault(payable(vaultAddr));
        require(vault.taxToken() == token, "vault token");
        require(launcher.boughtTokens() > 0, "creator buy custodied in launcher");
        uint256 alloc = launcher.contributorAllocation(creator);
        require(alloc == launcher.boughtTokens(), "sole contributor allocation");
        vmf.prank(creator);
        launcher.claimContributor();
        require(ITaxToken(token).balanceOf(creator) >= alloc, "contributor claimed");

        // Trade to generate tax, then dispatch.
        // No warp: trading inside the anti-farmer window still generates tax (fork-verified).
        address[] memory buyPath = new address[](2);
        buyPath[0] = MOCK_USD;
        buyPath[1] = token;
        address[] memory sellPath = new address[](2);
        sellPath[0] = token;
        sellPath[1] = MOCK_USD;
        vmf.startPrank(trader);
        IERC20(MOCK_USD).approve(V2_ROUTER, type(uint256).max);
        ITaxToken(token).approve(V2_ROUTER, type(uint256).max);
        for (uint256 i = 0; i < 12; ++i) {
            IRouter(V2_ROUTER).swapExactTokensForTokensSupportingFeeOnTransferTokens(
                200 ether, 0, buyPath, trader, block.timestamp + 600
            );
            uint256 bal = ITaxToken(token).balanceOf(trader);
            if (bal > 0) {
                IRouter(V2_ROUTER).swapExactTokensForTokensSupportingFeeOnTransferTokens(
                    bal / 2, 0, sellPath, trader, block.timestamp + 600
                );
            }
        }
        vmf.stopPrank();

        address proc = ITaxToken(token).taxProcessor();
        try ITaxProcessor(proc).dispatch() {} catch {}
        vault.sync();
        uint256 revenue = vault.unallocated();
        require(revenue > 0, "tax revenue reached vault");

        _epochClaim(vault, revenue);
    }

    function _epochClaim(VeilVault vault, uint256 revenue) internal {
        address operator = address(0x635ecFD441Fd12c28280934A03d79a901088cAB2);
        uint256 epochId = vault.epochCount() + 1;
        address[] memory eph = new address[](16);
        bytes32[] memory level = new bytes32[](16);
        for (uint256 i = 0; i < 16; ++i) {
            eph[i] = vmf.addr(0xFEED + i);
            level[i] = vault.leafOf(epochId, eph[i]);
        }
        bytes32[] memory proof = new bytes32[](4);
        uint256 pos = 0;
        for (uint256 depth = 0; depth < 4; ++depth) {
            proof[depth] = level[pos ^ 1];
            bytes32[] memory next = new bytes32[](level.length / 2);
            for (uint256 i = 0; i < next.length; ++i) next[i] = _pair(level[i * 2], level[i * 2 + 1]);
            level = next; pos /= 2;
        }
        // Standard denomination within 25% epoch cap: budget = denom*16 <= revenue/4.
        uint256[6] memory cand = [uint256(5 ether), 2 ether, 1 ether, 0.5 ether, 0.2 ether, 0.1 ether];
        uint256 denomination;
        for (uint256 i = 0; i < 6; ++i) {
            if (cand[i] * 64 <= revenue) { denomination = cand[i]; break; }
        }
        require(denomination > 0, "revenue too small for standard epoch");
        vmf.prank(operator);
        uint256 opened = vault.openEpoch(level[0], keccak256("fork-leaf-list"), denomination, 16);
        require(opened == epochId, "epoch id");
        vmf.warp(block.timestamp + 1 days + 1); // challenge period
        address stealth = address(0x57EA77);
        vault.claim(epochId, eph[0], stealth, proof, _sig(vault, epochId, stealth));
        require(IERC20(MOCK_USD).balanceOf(stealth) == denomination, "stealth claimed");
    }

    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    function _sig(VeilVault vault, uint256 epochId, address stealth) internal returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vmf.sign(0xFEED, vault.claimDigest(epochId, stealth));
        return abi.encodePacked(r, s, v);
    }
}

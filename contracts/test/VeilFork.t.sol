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

    // Salt pre-mined off-chain (script/mine_salt.py): predicted token ends in 0x7777.
    bytes32 constant SALT = 0xc9cb3fada69631b1aa518ebd55c2d85573622ea008adf72d00658f69482dbd8e;

    function test_fork_fullFlow() public {
        string memory rpc = vmf.envOr("BSC_TESTNET_RPC_URL", "");
        if (bytes(rpc).length == 0) vmf.skip(true); // reported SKIPPED, not PASS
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
        c.meta = "bafkrei-veil-demo";
        c.salt = SALT;
        c.targetRaise = 800 ether; // MockUSD, $1 quote price -> clears $750 creation floor
        c.saleDuration = 1 days;
        c.claimWindow = 7 days;
        c.quoteToken = MOCK_USD;

        uint256 fee = IPortal(PORTAL).SALT_LOCK_FEE();
        vmf.prank(creator);
        address launcherAddr = IPortal(PORTAL).newLauncher{value: fee}(address(launcherFactory), abi.encode(c));
        VeilLauncher launcher = VeilLauncher(payable(launcherAddr));
        require(
            IPortal(PORTAL).getLauncher(launcherAddr).launcherFactory == address(launcherFactory), "portal record"
        );

        vmf.startPrank(creator);
        IERC20(MOCK_USD).approve(launcherAddr, 800 ether);
        launcher.contributeQuote(800 ether);
        vmf.stopPrank();
        require(launcher.launched(), "launched");
        address token = launcher.token();
        require(token != address(0) && uint16(uint160(token)) == 0x7777, "token vanity");
        (address vaultAddr, address vaultFactoryAddr) = IPortal(PORTAL).getLaunchVault(token);
        require(vaultFactoryAddr == address(vaultFactory), "vault provenance");
        VeilVault vault = VeilVault(payable(vaultAddr));
        require(vault.taxToken() == token, "vault token");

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
        address[4] memory eph;
        for (uint256 i = 0; i < 4; ++i) eph[i] = vmf.addr(0xFEED + i);
        bytes32 h01 = _pair(_leaf(eph[0]), _leaf(eph[1]));
        bytes32 h23 = _pair(_leaf(eph[2]), _leaf(eph[3]));
        uint256 denomination = revenue / 8;
        require(denomination > 0, "denomination");
        vmf.prank(creator);
        uint256 epochId = vault.openEpoch(_pair(h01, h23), denomination, 4);
        bytes32[] memory proof = new bytes32[](2);
        proof[0] = _leaf(eph[1]);
        proof[1] = h23;
        address stealth = address(0x57EA77);
        vault.claim(epochId, eph[0], stealth, proof, _sig(vault, epochId, stealth));
        require(IERC20(MOCK_USD).balanceOf(stealth) == denomination, "stealth claimed");
    }

    function _leaf(address e) internal pure returns (bytes32) {
        return keccak256(abi.encode(e));
    }

    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    function _sig(VeilVault vault, uint256 epochId, address stealth) internal returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vmf.sign(0xFEED, vault.claimDigest(epochId, stealth));
        return abi.encodePacked(r, s, v);
    }
}

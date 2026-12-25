// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {
    IPortal,
    CreateTaxTokenParams,
    CreatorBuyParams,
    FeeConfig,
    FeeConfigVault,
    FeeSlotType,
    Distribution,
    DistributionTarget,
    Str,
    IERC20
} from "./FlapTypes.sol";

/// @notice Payload passed to Portal.newLauncher(factory, abi.encode(VeilConfig)).
struct VeilConfig {
    string name;
    string symbol;
    string meta;
    bytes32 salt;
    uint256 targetRaise;
    uint256 saleDuration;
    uint256 claimWindow;
    address quoteToken;
}

/// @title VeilLauncher
/// @notice Raises native BNB to a fixed target, then launches a Flap Pool Launch tax
///         token in the same transaction that completes the raise. The whole supply
///         seeds the V2 pool (no reserved remainder); 90% of tax revenue goes to the
///         paired VeilVault (uniform-denomination privacy reward epochs), 10% is
///         burned. If the deadline passes below target, contributors refund in full.
///
///         Portal mechanics honoured here: the Launcher locks its own salt in its
///         constructor (locker must equal the Launcher), launches exactly once, and
///         sends exactly poolQuote as the launch value (no creator buy).
contract VeilLauncher {
    uint256 public constant TOTAL_SUPPLY = 1_000_000 ether;
    uint16 public constant VAULT_SLOT_BPS = 9000;
    uint16 public constant BUY_TAX_BPS = 1000;
    uint16 public constant SELL_TAX_BPS = 1000;

    address public immutable hub;
    address public immutable creator;
    address public immutable vaultFactory;
    address public immutable quoteToken;
    bytes32 public immutable launchSalt;
    uint256 public immutable targetRaise;
    uint256 public immutable saleDeadline;
    uint256 public immutable claimWindow;

    string public name;
    string public symbol;
    string public meta;

    uint256 public raised;
    mapping(address account => uint256 amount) public contributions;

    bool public launched;
    bool public launching;
    address public token;
    address public pool;

    event Contributed(address indexed account, uint256 amount);
    event Launched(address indexed token, address indexed pool);
    event Refunded(address indexed account, uint256 amount);

    error InvalidConfig();
    error SaleClosed();
    error ZeroContribution();
    error TargetExceeded();
    error LaunchInProgress();
    error RefundUnavailable();
    error NothingToRefund();
    error TransferFailed();

    /// @dev msg.value must be exactly the Portal salt-lock fee, forwarded by the
    ///      factory from Portal.newLauncher; the Launcher pays it itself so the
    ///      lock is recorded against this contract.
    constructor(address hub_, address creator_, address vaultFactory_, VeilConfig memory c) payable {
        if (hub_ == address(0) || creator_ == address(0) || vaultFactory_ == address(0)) revert InvalidConfig();
        if (c.salt == bytes32(0) || c.targetRaise == 0 || c.saleDuration == 0 || c.claimWindow == 0) {
            revert InvalidConfig();
        }
        if (bytes(c.name).length == 0 || bytes(c.symbol).length == 0) revert InvalidConfig();

        hub = hub_;
        creator = creator_;
        vaultFactory = vaultFactory_;
        quoteToken = c.quoteToken;
        launchSalt = c.salt;
        targetRaise = c.targetRaise;
        saleDeadline = block.timestamp + c.saleDuration;
        claimWindow = c.claimWindow;
        name = c.name;
        symbol = c.symbol;
        meta = c.meta;

        uint256 fee = IPortal(hub_).SALT_LOCK_FEE();
        if (msg.value != fee) revert InvalidConfig();
        IPortal(hub_).lockSalt{value: fee}(c.salt, 0);
    }

    /// @notice Contribute native BNB (only when quoteToken is native).
    function contribute() external payable {
        if (quoteToken != address(0)) revert InvalidConfig();
        _contribute(msg.value);
    }

    /// @notice Contribute ERC20 quote (approve this contract first).
    function contributeQuote(uint256 amount) external {
        if (quoteToken == address(0)) revert InvalidConfig();
        if (launching) revert LaunchInProgress();
        if (launched || block.timestamp >= saleDeadline) revert SaleClosed();
        if (amount == 0) revert ZeroContribution();
        if (raised + amount > targetRaise) revert TargetExceeded();
        uint256 beforeBal = IERC20(quoteToken).balanceOf(address(this));
        if (!_safeTransferFrom(quoteToken, msg.sender, address(this), amount)) revert TransferFailed();
        uint256 received = IERC20(quoteToken).balanceOf(address(this)) - beforeBal;
        // Credit only what actually arrived (fee-on-transfer safe); a shortfall
        // simply leaves the raise below target instead of over-crediting.
        _contribute(received);
    }

    function _contribute(uint256 amount) private {
        if (launching) revert LaunchInProgress();
        if (launched || block.timestamp >= saleDeadline) revert SaleClosed();
        if (amount == 0) revert ZeroContribution();
        if (raised + amount > targetRaise) revert TargetExceeded();

        raised += amount;
        contributions[msg.sender] += amount;
        emit Contributed(msg.sender, amount);

        if (raised == targetRaise) _launch();
    }

    function refund() external {
        if (launched || raised == targetRaise || block.timestamp < saleDeadline) revert RefundUnavailable();
        uint256 amount = contributions[msg.sender];
        if (amount == 0) revert NothingToRefund();
        contributions[msg.sender] = 0;
        raised -= amount;
        bool ok;
        if (quoteToken == address(0)) {
            (ok,) = msg.sender.call{value: amount}("");
        } else {
            ok = _safeTransfer(quoteToken, msg.sender, amount);
        }
        if (!ok) revert TransferFailed();
        emit Refunded(msg.sender, amount);
    }

    function _launch() private {
        CreateTaxTokenParams memory p;
        p.name = name;
        p.symbol = symbol;
        p.meta = meta;
        p.totalSupply = TOTAL_SUPPLY;
        p.salt = launchSalt;
        p.quoteToken = quoteToken;
        p.dexId = 0;
        p.poolQuote = targetRaise;
        p.poolToken = TOTAL_SUPPLY; // whole supply seeds the pool; no remainder
        p.buyTaxRate = BUY_TAX_BPS;
        p.sellTaxRate = SELL_TAX_BPS;
        p.taxDuration = 30 days;
        p.antiFarmerDuration = 1 days;
        p.feeConfigs = _feeConfigs();
        p.antiSniperMode = 0;
        p.exemptWindow = 0;
        p.exemptAddrs = new address[](0);
        p.creatorBuyQuote = 0;
        // Creator-display extension: show the human creator, not this contract.
        p.extensionID = keccak256("flap.extension.creator.v1");
        p.extensionData = abi.encode(creator);
        p.commissionReceiver = address(0);

        Distribution memory dist;
        dist.target = DistributionTarget.NONE;
        dist.strategy = address(0);
        dist.amount = 0;
        dist.configData = "";

        CreatorBuyParams memory noBuy;

        launching = true;
        uint256 launchValue = 0;
        if (quoteToken == address(0)) {
            launchValue = targetRaise;
        } else {
            // ERC20 quote: Portal pulls poolQuote via transferFrom.
            if (!_safeApprove(quoteToken, hub, targetRaise)) revert TransferFailed();
        }
        (address token_, address pool_) = IPortal(hub).launchTaxTokenV2{value: launchValue}(p, dist, noBuy);
        launching = false;

        launched = true;
        token = token_;
        pool = pool_;
        emit Launched(token_, pool_);
    }

    // Optional-return ERC20 helpers (USDT-style no-return tokens included).
    function _safeCall(address tkn, bytes memory data) private returns (bool) {
        (bool ok, bytes memory ret) = tkn.call(data);
        return ok && (ret.length == 0 || abi.decode(ret, (bool)));
    }
    function _safeTransfer(address tkn, address to, uint256 amount) private returns (bool) {
        return _safeCall(tkn, abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
    }
    function _safeTransferFrom(address tkn, address from, address to, uint256 amount) private returns (bool) {
        return _safeCall(tkn, abi.encodeWithSelector(IERC20.transferFrom.selector, from, to, amount));
    }
    function _safeApprove(address tkn, address spender, uint256 amount) private returns (bool) {
        return _safeCall(tkn, abi.encodeWithSelector(IERC20.approve.selector, spender, amount));
    }

    function _feeConfigs() private view returns (FeeConfig[] memory fees) {
        fees = new FeeConfig[](2);
        fees[0] = FeeConfig({
            feeType: FeeSlotType.VAULT,
            bps: VAULT_SLOT_BPS,
            configData: abi.encode(
                FeeConfigVault({
                    vaultFactory: vaultFactory,
                    vaultData: abi.encode(address(this), creator, claimWindow, quoteToken)
                })
            )
        });
        fees[1] = FeeConfig({feeType: FeeSlotType.DEFLATION, bps: 10000 - VAULT_SLOT_BPS, configData: ""});
    }

    /// @notice Flap v1 launcher description JSON (display only).
    function description() external view returns (string memory) {
        return string.concat(
            '{"v":1,"name":"',
            Str.escapeJson(name),
            '","symbol":"',
            Str.escapeJson(symbol),
            '","quoteToken":"',
            Str.toHex(quoteToken),
            '","targetRaise":"',
            Str.toString(targetRaise),
            '","poolTokenRatio":"1000000000000000000","titleZh":"VeilVault privacy rewards","titleEn":"VeilVault privacy rewards",',
            '"summaryZh":"Tax revenue funds uniform-denomination privacy reward epochs claimed to stealth addresses.",',
            '"summaryEn":"Tax revenue funds uniform-denomination privacy reward epochs claimed to stealth addresses."}'
        );
    }
}

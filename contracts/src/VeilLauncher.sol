// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {
    IPortal, CreateTaxTokenParams, CreatorBuyParams, FeeConfig, FeeConfigVault,
    FeeSlotType, Distribution, DistributionTarget, Str, IERC20
} from "./FlapTypes.sol";

/// @notice Payload passed to Portal.newLauncher(factory, abi.encode(VeilConfig)).
///         Field order/types mirror launcherDataSchema() official field types:
///         string/string/metadata(string)/string(salt hex)/amount:BNB(uint256)/
///         select:uint16(sale days)/select:uint16(claim days)/address/address.
struct VeilConfig {
    string name;
    string symbol;
    string meta;
    string saltHex;
    uint256 targetRaise;
    uint16 saleDays;
    uint16 claimDays;
    address quoteToken;
    address operator;
}

/// @title VeilLauncher
/// @notice Raises quote to a fixed target, then launches a Flap Pool Launch tax
///         token in the completing transaction. The raise splits 50/50:
///         poolQuote seeds the pool, creatorBuyQuote buys in the same launch
///         transaction at the opening price and is custodied here for
///         contributors to claim pro-rata (claimContributor) — contributors
///         are not zero-allocation donors and snipers cannot front-run the
///         contributor allocation (antiSniperMode must be 0 per Flap rules).
///         Buy/sell tax 10%/10% for 30 days; 90% of tax to VeilVault, 10% burned.
///         Missed target or creator/guardian cancellation refunds in full.
contract VeilLauncher {
    uint256 public constant TOTAL_SUPPLY = 1_000_000 ether;
    // BUG-HUNT-12A: creator-buy output floor. poolQuote == creatorBuyQuote
    // (half/half raise) into a pool seeded with the whole supply, so the
    // constant-product output is ~50% of supply before the 10% buy tax and
    // 44.94% live on v10 (449,436.796 / 1,000,000). 40% is an ~11%
    // slippage tolerance under the live figure; below it the launch
    // reverts whole and contributions stay refundable instead of
    // contributors receiving dust allocations for half the raise.
    uint256 public constant MIN_CREATOR_BUY = 400_000 ether;
    uint16 public constant VAULT_SLOT_BPS = 9000;
    uint16 public constant BUY_TAX_BPS = 1000;
    // BUG-HUNT-17A: identity-string bounds. name/symbol/meta were
    // unbounded, so a creator could store kilobyte-scale strings that
    // description() readers, indexers (LauncherInitialized carries
    // name/symbol) and Portal token creation must copy forever --
    // description() <4KB was asserted for the demo config but enforced
    // for nobody. Caps are generous vs real tokens (meta is a CID);
    // at the caps description() stays <4KB (atk17 boundary test).
    uint256 public constant MAX_NAME_BYTES = 128;
    uint256 public constant MAX_SYMBOL_BYTES = 64;
    uint256 public constant MAX_META_BYTES = 512;
    uint16 public constant SELL_TAX_BPS = 1000;

    address public hub;
    address public creator;
    address public guardian;
    address public vaultFactory;
    address public quoteToken;
    address public operator;
    bytes32 public launchSalt;
    uint256 public targetRaise;
    uint256 public saleDeadline;
    uint256 public claimWindow;
    bool internal _initialized;
    /// @dev Payable view: the beacon proxy verifies initialization via
    ///      delegatecall inside its payable constructor, and delegatecall
    ///      inherits msg.value, which a non-payable getter would reject.
    function initialized() external payable returns (bool) { return _initialized; }

    string public name;
    string public symbol;
    string public meta;

    uint256 public raised;
    mapping(address account => uint256 amount) public contributions;
    mapping(address account => bool done) public contributorClaimed;
    uint256 public boughtTokens;

    bool public launched;
    bool public launching;
    bool public cancelled;
    address public token;
    address public pool;
    uint256 private _reentrancyStatus; // 0/1 mutex (BUG-C1)
    // BUG-HUNT-9: launcher guardian (cancel authority) two-step rotation.
    address public pendingGuardian;
    uint256 public pendingGuardianExpiry;
    uint256[47] private __gap; // append-only storage discipline

    event Contributed(address indexed account, uint256 amount, uint256 raisedAfter);
    event Launched(address indexed token, address indexed pool, uint256 boughtTokens);
    event Refunded(address indexed account, uint256 amount);
    event Cancelled(address indexed by);
    event ContributorClaimed(address indexed account, uint256 amount);
    event GuardianRotationProposed(address indexed currentGuardian, address indexed pendingGuardian);
    event GuardianRotated(address indexed oldGuardian, address indexed newGuardian);
    event GuardianRotationCancelled(address indexed currentGuardian, address indexed pendingGuardian);
    // BUG-HUNT-16A: see VeilVault.VaultInitialized -- initial config must
    // be reconstructable from logs alone. meta is hashed (unbounded
    // string); name/symbol are the display identity indexers need.
    event LauncherInitialized(address hub, address indexed creator, address guardian, address vaultFactory, address quoteToken, address indexed operator, uint256 targetRaise, uint256 saleDeadline, uint256 claimWindow, bytes32 launchSalt, string name, string symbol, bytes32 metaHash);

    error InvalidConfig();
    error SaleClosed();
    error ZeroContribution();
    error TargetExceeded();
    error LaunchInProgress();
    error RefundUnavailable();
    error NothingToRefund();
    error TransferFailed();
    error AlreadyInitialized();
    error NotCreatorOrGuardian();
    error NotLaunched();
    error AlreadyClaimed();
    error ReentrantCall();
    error CreatorBuyTooSmall(uint256 bought, uint256 minimum);

    /// @dev Shared-state mutex: hook-bearing quote/tax tokens and Portal
    ///      callbacks must not re-enter any state-changing entry point while
    ///      a balance-delta measurement or payout is in flight (BUG-C1).
    modifier nonReentrant() {
        if (_reentrancyStatus != 0) revert ReentrantCall();
        _reentrancyStatus = 1;
        _;
        _reentrancyStatus = 0;
    }

    constructor() {
        _initialized = true; // disable initializers on implementation
    }

    /// @dev msg.value must be exactly the Portal salt-lock fee, forwarded by the
    ///      factory; the Launcher (proxy) pays it so the lock records against it.
    function initialize(address hub_, address creator_, address guardian_, address vaultFactory_, VeilConfig memory c) external payable {
        if (_initialized) revert AlreadyInitialized();
        if (hub_ == address(0) || creator_ == address(0) || guardian_ == address(0) || vaultFactory_ == address(0)) revert InvalidConfig();
        // Role separation: creator == guardian collapses cancel+veto+upgrade
        // into one party; operator as hub/factory/launcher can never open epochs.
        // BUG-HUNT-15A: precompile/system range (<0x100, EIP-1352; BSC
        // Jenner/Hooke added 0x70-0x72) can never originate a call, so a
        // role there is bricked (guardian) or dead (operator/creator).
        if (
            hub_ < address(0x100) || creator_ < address(0x100) || guardian_ < address(0x100)
                || vaultFactory_ < address(0x100) || c.operator < address(0x100)
                || (c.quoteToken != address(0) && c.quoteToken < address(0x100))
                || c.operator == address(0) || c.operator == creator_ || c.operator == guardian_
                || creator_ == guardian_ || c.operator == hub_ || c.operator == vaultFactory_
                || c.operator == address(this)
                // BUG-HUNT-7: operator == quoteToken only failed in
                // VeilVault.initialize at launch time, after the raise.
                || (c.quoteToken != address(0) && c.operator == c.quoteToken)
                // FINAL-A: guardian/creator as hub/factory/this have
                // dead cancel/rotation authority. The factory path
                // already guarantees separation; a clone proxy pointing
                // at the factory beacon must not initialise a launcher
                // whose brakes are wired to contracts that cannot act.
                || guardian_ == hub_ || guardian_ == vaultFactory_
                || guardian_ == address(this) || creator_ == hub_
                || creator_ == vaultFactory_ || creator_ == address(this)
                // C1 (VERIFY, v18): quote == guardian/creator/hub/
                // vaultFactory/this only failed in VeilVault.initialize
                // at launch, after the raise, locking contributions
                // until saleDeadline. Reject at creation.
                || (c.quoteToken != address(0) && (
                    c.quoteToken == guardian_ || c.quoteToken == creator_
                    || c.quoteToken == hub_ || c.quoteToken == vaultFactory_
                    || c.quoteToken == address(this)))
        ) revert InvalidConfig();
        // FINAL-A: duration bounds lived only in the factory, so a
        // clone launcher could initialise claimDays outside the
        // vault's [7,90] window (launch then reverts after the raise)
        // or a sale window of centuries locking contributions.
        if (c.targetRaise == 0 || c.saleDays == 0 || c.saleDays > 30
            || c.claimDays < 7 || c.claimDays > 90) revert InvalidConfig();
        if (bytes(c.name).length == 0 || bytes(c.symbol).length == 0) revert InvalidConfig();
        if (bytes(c.name).length > MAX_NAME_BYTES || bytes(c.symbol).length > MAX_SYMBOL_BYTES
            || bytes(c.meta).length > MAX_META_BYTES) revert InvalidConfig(); // 17A
        // FINAL-A: name/symbol/meta are Solidity strings rendered into
        // description() JSON and the Portal token identity; invalid
        // UTF-8 breaks strict JSON/ABI string decoders downstream.
        if (!_isUtf8(bytes(c.name)) || !_isUtf8(bytes(c.symbol)) || !_isUtf8(bytes(c.meta))) {
            revert InvalidConfig();
        }
        bytes32 salt = _parseSalt(c.saltHex);
        _initialized = true;
        hub = hub_;
        creator = creator_;
        guardian = guardian_;
        vaultFactory = vaultFactory_;
        quoteToken = c.quoteToken;
        operator = c.operator;
        launchSalt = salt;
        targetRaise = c.targetRaise;
        saleDeadline = block.timestamp + uint256(c.saleDays) * 1 days;
        claimWindow = uint256(c.claimDays) * 1 days;
        name = c.name;
        symbol = c.symbol;
        meta = c.meta;
        uint256 fee = IPortal(hub_).SALT_LOCK_FEE();
        if (msg.value != fee) revert InvalidConfig();
        IPortal(hub_).lockSalt{value: fee}(salt, 0);
        emit LauncherInitialized(hub_, creator_, guardian_, vaultFactory_, c.quoteToken, c.operator,
            c.targetRaise, saleDeadline, claimWindow, salt, c.name, c.symbol, keccak256(bytes(c.meta)));
    }

    function _parseSalt(string memory s) internal pure returns (bytes32) {
        bytes memory b = bytes(s);
        uint256 start = 0;
        if (b.length == 66 && b[0] == "0" && (b[1] == "x" || b[1] == "X")) start = 2;
        else if (b.length != 64) revert InvalidConfig();
        uint256 v;
        for (uint256 i = 0; i < 64; ++i) {
            uint8 ch = uint8(b[start + i]);
            uint256 nib;
            if (ch >= 48 && ch <= 57) nib = ch - 48;
            else if (ch >= 97 && ch <= 102) nib = ch - 87;
            else if (ch >= 65 && ch <= 70) nib = ch - 55;
            else revert InvalidConfig();
            v = (v << 4) | nib;
        }
        if (v == 0) revert InvalidConfig();
        return bytes32(v);
    }

    /// @dev Strict UTF-8 validation (FINAL-A): rejects overlong forms,
    ///      surrogates, codepoints above U+10FFFF and truncated
    ///      sequences. Lengths are already capped (<=512), so the loop
    ///      is bounded. Legit multibyte names (CJK, emoji) pass.
    function _isUtf8(bytes memory b) internal pure returns (bool) {
        uint256 i = 0;
        while (i < b.length) {
            uint8 c = uint8(b[i]);
            if (c < 0x80) { ++i; continue; }
            uint256 extra;
            uint32 cp;
            uint32 minCp;
            if (c >= 0xC2 && c <= 0xDF) { extra = 1; cp = c & 0x1F; minCp = 0x80; }
            else if (c >= 0xE0 && c <= 0xEF) { extra = 2; cp = c & 0x0F; minCp = 0x800; }
            else if (c >= 0xF0 && c <= 0xF4) { extra = 3; cp = c & 0x07; minCp = 0x10000; }
            else return false;
            if (i + extra >= b.length) return false;
            for (uint256 j = 1; j <= extra; ++j) {
                uint8 cc = uint8(b[i + j]);
                if (cc < 0x80 || cc > 0xBF) return false;
                cp = (cp << 6) | (cc & 0x3F);
            }
            if (cp < minCp || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return false;
            i += extra + 1;
        }
        return true;
    }

    function poolQuoteAmount() public view returns (uint256) { return targetRaise / 2; }
    function creatorBuyAmount() public view returns (uint256) { return targetRaise - targetRaise / 2; }

    function contribute() external payable nonReentrant {
        if (quoteToken != address(0)) revert InvalidConfig();
        _contribute(msg.value);
    }

    function contributeQuote(uint256 amount) external nonReentrant {
        if (quoteToken == address(0)) revert InvalidConfig();
        if (launching) revert LaunchInProgress();
        if (launched || cancelled || block.timestamp >= saleDeadline) revert SaleClosed();
        if (amount == 0) revert ZeroContribution();
        if (raised + amount > targetRaise) revert TargetExceeded();
        uint256 beforeBal = _balanceOf(quoteToken, address(this));
        if (!_safeTransferFrom(quoteToken, msg.sender, address(this), amount)) revert TransferFailed();
        uint256 afterBal = _balanceOf(quoteToken, address(this));
        if (afterBal < beforeBal) revert TransferFailed();
        uint256 received = afterBal - beforeBal;
        _contribute(received);
    }

    function _contribute(uint256 amount) private {
        if (launching) revert LaunchInProgress();
        if (launched || cancelled || block.timestamp >= saleDeadline) revert SaleClosed();
        if (amount == 0) revert ZeroContribution();
        if (raised + amount > targetRaise) revert TargetExceeded();
        raised += amount;
        contributions[msg.sender] += amount;
        emit Contributed(msg.sender, amount, raised);
        if (raised == targetRaise) _launch();
    }

    /// @notice Independent launch retry once the target is met.
    function launch() external nonReentrant {
        if (launching) revert LaunchInProgress();
        // BUG-HUNT-11B: after the sale deadline refunds are open; a launch
        // then would deny them. raised==target normally launches atomically
        // in the completing contribution, so this only fences a persisted
        // or upgraded state.
        if (launched || cancelled || raised != targetRaise || block.timestamp >= saleDeadline) {
            revert SaleClosed();
        }
        _launch();
    }

    /// @notice Creator/guardian early cancellation before launch; full refunds.
    function cancel() external nonReentrant {
        if (msg.sender != creator && msg.sender != guardian) revert NotCreatorOrGuardian();
        if (launching) revert LaunchInProgress();
        if (launched || cancelled) revert SaleClosed();
        if (block.timestamp >= saleDeadline) revert SaleClosed(); // refunds already open; cancel is pure griefing
        cancelled = true;
        emit Cancelled(msg.sender);
    }

    function refund() external nonReentrant { _refundTo(msg.sender); }

    /// @notice Refund to a chosen recipient: a contributor that is a contract
    ///         wallet rejecting plain native transfers (or an exchange deposit
    ///         address) would otherwise lock its refund forever. Only the
    ///         contributor chooses the recipient, so this adds no theft path.
    function refundTo(address recipient) external nonReentrant { _refundTo(recipient); }

    /// @dev BUG-HUNT-10 (L1): refund/contributor recipients must not be
    ///      self/precompile/token/hub/factory (self-burn or stranded).
    function _badRecipient(address recipient) private view returns (bool) {
        return recipient == address(0) || recipient == address(this) || recipient < address(0x100)
            || recipient == hub || recipient == vaultFactory
            || (quoteToken != address(0) && recipient == quoteToken)
            || (token != address(0) && recipient == token);
    }

    function _refundTo(address recipient) private {
        if (_badRecipient(recipient)) revert TransferFailed();
        if (launching) revert LaunchInProgress();
        if (launched || (!cancelled && block.timestamp < saleDeadline)) revert RefundUnavailable();
        uint256 amount = contributions[msg.sender];
        if (amount == 0) revert NothingToRefund();
        contributions[msg.sender] = 0;
        raised -= amount;
        bool ok;
        if (quoteToken == address(0)) {
            (ok,) = recipient.call{value: amount}("");
        } else {
            ok = _transferExact(quoteToken, recipient, amount);
        }
        if (!ok) revert TransferFailed();
        emit Refunded(msg.sender, amount);
    }

    /// @notice Claimable pro-rata share of the creator-buy allocation.
    ///         Returns 0 after the account has claimed (BUG-C2: a stale
    ///         full-allocation view invited double-counting by readers/UIs).
    function contributorAllocation(address account) public view returns (uint256) {
        if (!launched || targetRaise == 0 || contributorClaimed[account]) return 0;
        return boughtTokens * contributions[account] / targetRaise;
    }

    function claimContributor() external nonReentrant { _claimContributorTo(msg.sender); }

    /// @notice Same contract-wallet rationale as refundTo (e.g. tax-token
    ///         transfer restrictions on the contributor address itself).
    function claimContributorTo(address recipient) external nonReentrant { _claimContributorTo(recipient); }

    function _claimContributorTo(address recipient) private {
        if (_badRecipient(recipient)) revert TransferFailed();
        if (launching) revert LaunchInProgress();
        if (!launched) revert NotLaunched();
        if (contributorClaimed[msg.sender]) revert AlreadyClaimed();
        uint256 amount = contributorAllocation(msg.sender);
        if (amount == 0) revert NothingToRefund();
        contributorClaimed[msg.sender] = true;
        if (!_transferExact(token, recipient, amount)) revert TransferFailed();
        emit ContributorClaimed(msg.sender, amount);
    }

    function _launch() private {
        if (launching || launched || cancelled) revert LaunchInProgress();
        CreateTaxTokenParams memory p;
        p.name = name;
        p.symbol = symbol;
        p.meta = meta;
        p.totalSupply = TOTAL_SUPPLY;
        p.salt = launchSalt;
        p.quoteToken = quoteToken;
        p.dexId = 0;
        p.poolQuote = poolQuoteAmount();
        p.poolToken = TOTAL_SUPPLY;
        p.buyTaxRate = BUY_TAX_BPS;
        p.sellTaxRate = SELL_TAX_BPS;
        p.taxDuration = 30 days;
        p.antiFarmerDuration = 1 days;
        p.feeConfigs = _feeConfigs();
        p.antiSniperMode = 0; // Flap hard constraint
        p.exemptWindow = 0;
        p.exemptAddrs = new address[](0);
        p.creatorBuyQuote = creatorBuyAmount();
        p.extensionID = keccak256("flap.extension.creator.v1");
        p.extensionData = abi.encode(creator);
        p.commissionReceiver = address(0);

        Distribution memory dist;
        dist.target = DistributionTarget.NONE;
        dist.strategy = address(0);
        dist.amount = 0;
        dist.configData = "";
        CreatorBuyParams memory buy;
        buy.minOutputAmount = MIN_CREATOR_BUY; // BUG-HUNT-12A: was 0 (no slippage floor)
        buy.permitData = "";

        launching = true;
        launched = true;
        uint256 launchValue = 0;
        if (quoteToken == address(0)) {
            launchValue = targetRaise; // poolQuote + creatorBuyQuote exactly
        } else {
            if (!_safeApprove(quoteToken, hub, targetRaise)) revert TransferFailed();
        }
        (address token_, address pool_) = IPortal(hub).launchTaxTokenV2{value: launchValue}(p, dist, buy);
        launching = false;
        // BUG-HUNT-9: no residual allowance to the Portal after launch
        // (classic leftover-approve drain surface if it spent < target).
        if (quoteToken != address(0)) emit HubAllowanceCleared(_safeApprove(quoteToken, hub, 0));
        // FINAL-A: a Portal return of zero token/pool must not be
        // recorded as a successful launch (contributor claims and
        // materials would point at nothing).
        if (token_ == address(0) || pool_ == address(0)) revert TransferFailed();
        token = token_;
        pool = pool_;
        boughtTokens = _balanceOf(token_, address(this));
        // BUG-HUNT-12A: do not rely on the Portal honouring
        // minOutputAmount alone. A shortchanged creator buy reverts the
        // whole launch transaction (token/vault creation included), so
        // contributions remain refundable on cancel/deadline.
        if (boughtTokens < MIN_CREATOR_BUY) revert CreatorBuyTooSmall(boughtTokens, MIN_CREATOR_BUY);
        emit Launched(token_, pool_, boughtTokens);
    }

    /// @dev FINAL-A: gas-capped exact-size staticcall for token reads,
    ///      mirroring VeilVault._staticUint (14A). Interface balanceOf
    ///      calls forwarded 63/64 of the gas and copied all returndata,
    ///      so a gas-burning / return-bomb quote bricked contribute /
    ///      refund / contributor-claim measurements. The vault already
    ///      requires exact-size balanceOf for ERC20-quote claims, so
    ///      this adds no new constraint on a usable quote.
    function _staticUint(address target, bytes memory data, uint256 gasCap)
        private view returns (bool ok, uint256 v)
    {
        assembly {
            ok := staticcall(gasCap, target, add(data, 0x20), mload(data), 0x00, 0x20)
            if iszero(eq(returndatasize(), 0x20)) { ok := 0 }
            v := mload(0x00)
        }
        if (!ok) v = 0;
    }

    function _balanceOf(address tkn, address account) private view returns (uint256) {
        (bool ok, uint256 bal) = _staticUint(
            tkn, abi.encodeWithSelector(IERC20.balanceOf.selector, account), 100_000);
        if (!ok) revert TransferFailed();
        return bal;
    }

    function _safeCall(address tkn, bytes memory data) private returns (bool) {
        // BUG-C3: a codeless address returns empty success; never treat that
        // as a token transfer.
        // BUG-HUNT-10 (M3): return value is advisory only (false-on-success
        // XAUt-type, malformed returns); callers judge by balance delta /
        // allowance readback, so a moved transfer is not bricked here.
        if (tkn.code.length == 0) return false;
        (bool ok,) = tkn.call(data);
        return ok;
    }

    /// @dev BUG-HUNT-10 (M2): outbound transfer must debit exactly amount;
    ///      true-noop/partial/extra-debit tokens revert the whole payout
    ///      so the contributor/refund right is preserved, not burned.
    function _transferExact(address tkn, address to, uint256 amount) private returns (bool) {
        if (tkn.code.length == 0) return false;
        (bool okBefore, uint256 beforeBal) = _staticUint(
            tkn, abi.encodeWithSelector(IERC20.balanceOf.selector, address(this)), 100_000);
        if (!okBefore || beforeBal < amount) return false;
        (bool ok,) = tkn.call(abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
        if (!ok) return false;
        (bool okAfter, uint256 afterBal) = _staticUint(
            tkn, abi.encodeWithSelector(IERC20.balanceOf.selector, address(this)), 100_000);
        return okAfter && afterBal == beforeBal - amount;
    }
    function _safeTransfer(address tkn, address to, uint256 amount) private returns (bool) {
        return _safeCall(tkn, abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
    }
    function _safeTransferFrom(address tkn, address from, address to, uint256 amount) private returns (bool) {
        return _safeCall(tkn, abi.encodeWithSelector(IERC20.transferFrom.selector, from, to, amount));
    }
    function _safeApprove(address tkn, address spender, uint256 amount) private returns (bool) {
        // BUG-HUNT-10 (M3/M4): verify by allowance readback, not return value.
        if (!_safeCall(tkn, abi.encodeWithSelector(IERC20.approve.selector, spender, amount))) return false;
        (bool ok, uint256 a) = _staticUint(
            tkn, abi.encodeWithSelector(IERC20.allowance.selector, address(this), spender), 100_000);
        return ok && a == amount;
    }

    event HubAllowanceCleared(bool cleared);

    /// @notice BUG-HUNT-10 (M4): post-launch allowance cleanup was
    ///         fire-and-forget; if it silently failed (zero-approve-revert
    ///         token, pause/blacklist in the launch tx) the residual
    ///         allowance stayed live forever with no retry path.
    function clearHubAllowance() external nonReentrant {
        if (quoteToken == address(0)) revert InvalidConfig();
        emit HubAllowanceCleared(_safeApprove(quoteToken, hub, 0));
    }

    function _feeConfigs() private view returns (FeeConfig[] memory fees) {
        fees = new FeeConfig[](2);
        fees[0] = FeeConfig({
            feeType: FeeSlotType.VAULT,
            bps: VAULT_SLOT_BPS,
            configData: abi.encode(FeeConfigVault({
                vaultFactory: vaultFactory,
                // Layout mirrors VeilVaultFactory.vaultDataSchema():
                // (launcher, operator, claimDays uint16, quoteToken).
                // claimWindow is always a whole number of days
                // (claimDays * 1 days at initialize), so this is exact,
                // including for proxies initialized before this encoding.
                vaultData: abi.encode(address(this), operator, uint16(claimWindow / 1 days), quoteToken)
            }))
        });
        fees[1] = FeeConfig({feeType: FeeSlotType.DEFLATION, bps: 10000 - VAULT_SLOT_BPS, configData: ""});
    }

    /// @dev DEEP D1: vault factory beacon is a system party; a guardian
    ///      proposed there can never accept.
    function _isVaultBeacon(address a) private view returns (bool) {
        if (vaultFactory.code.length == 0) return false;
        (bool ok, uint256 b) = _staticUint(
            vaultFactory, abi.encodeWithSignature("beacon()"), 30_000);
        if (ok && a == address(uint160(b))) return true;
        (bool okL, uint256 l) = _staticUint(
            vaultFactory, abi.encodeWithSignature("launcherFactory()"), 30_000);
        if (!okL || l == 0) return false;
        if (a == address(uint160(l))) return true;
        if (address(uint160(l)).code.length == 0) return false;
        (bool okLB, uint256 lb) = _staticUint(
            address(uint160(l)), abi.encodeWithSignature("beacon()"), 30_000);
        return okLB && a == address(uint160(lb));
    }

    function rotateGuardian(address newGuardian) external nonReentrant {
        if (msg.sender != guardian) revert NotCreatorOrGuardian();
        if (
            newGuardian < address(0x100) // 15A: pending guardian there can never accept
                || newGuardian == address(0) || newGuardian == guardian || newGuardian == creator
                || newGuardian == operator || newGuardian == hub || newGuardian == vaultFactory
                || newGuardian == address(this) || (quoteToken != address(0) && newGuardian == quoteToken)
                || (token != address(0) && newGuardian == token) // FINAL-A
                || _isVaultBeacon(newGuardian) // DEEP D1
        ) revert InvalidConfig();
        pendingGuardian = newGuardian;
        pendingGuardianExpiry = block.timestamp + 7 days;
        emit GuardianRotationProposed(guardian, newGuardian);
    }

    function cancelGuardianRotation() external nonReentrant {
        if (msg.sender != guardian) revert NotCreatorOrGuardian();
        if (pendingGuardian == address(0)) revert InvalidConfig();
        emit GuardianRotationCancelled(guardian, pendingGuardian);
        pendingGuardian = address(0);
        pendingGuardianExpiry = 0;
    }

    function acceptGuardian() external nonReentrant {
        if (msg.sender != pendingGuardian || pendingGuardian == address(0)) revert NotCreatorOrGuardian();
        if (block.timestamp > pendingGuardianExpiry) revert InvalidConfig();
        if (pendingGuardian < address(0x100) || pendingGuardian == creator || pendingGuardian == operator
            || pendingGuardian == hub || pendingGuardian == vaultFactory
            || pendingGuardian == address(this)
            || (quoteToken != address(0) && pendingGuardian == quoteToken)
            || (token != address(0) && pendingGuardian == token)
            || _isVaultBeacon(pendingGuardian)) revert InvalidConfig(); // 15A/FINAL-A/DEEP-D1 recheck
        emit GuardianRotated(guardian, pendingGuardian);
        guardian = pendingGuardian;
        pendingGuardian = address(0);
        pendingGuardianExpiry = 0;
    }

    function veilKind() external pure returns (bytes32) { return keccak256("VeilLauncher"); }

    /// @notice Chain-time anchor for components (VERIFY low: launcher
    ///         component must not judge expiry by the viewer's clock).
    function chainNow() external view returns (uint256) { return block.timestamp; }

    /// @notice Storage-layout fingerprint; see VeilVault.veilStorageLayout.
    function veilStorageLayout() external pure returns (bytes32) {
        return keccak256("VeilLauncher.storage.v1:"
            "0:address:hub;1:address:creator;2:address:guardian;3:address:vaultFactory;"
            "4:address:quoteToken;5:address:operator;6:bytes32:launchSalt;7:uint256:targetRaise;"
            "8:uint256:saleDeadline;9:uint256:claimWindow;10:bool:_initialized;11:string:name;"
            "12:string:symbol;13:string:meta;14:uint256:raised;15:mapping:contributions;"
            "16:mapping:contributorClaimed;17:uint256:boughtTokens;18:bool:launched;"
            "18.1:bool:launching;18.2:bool:cancelled;18.3:address:token;19:address:pool;"
            "20:uint256:_reentrancyStatus;21:address:pendingGuardian;22:uint256:pendingGuardianExpiry;"
            "23:uint256[47]:__gap");
    }

    /// @dev DEEP4 F3: the Launcher description spec renders targetRaise
    ///      as an 18-decimal fixed-point string. targetRaise is stored
    ///      in quote smallest units, so scale by the quote's actual
    ///      decimals (native = 18). A quote without a readable
    ///      decimals() falls back to the raw value (display-only;
    ///      such a quote cannot pass the vault's denomination floor
    ///      reads either). Scaling up saturates at the raw value on
    ///      overflow rather than reverting a display read.
    function _targetRaise18() internal view returns (uint256) {
        if (quoteToken == address(0)) return targetRaise;
        (bool ok, uint256 d) = _staticUint(
            quoteToken, abi.encodeWithSelector(IERC20.decimals.selector), 50_000);
        if (!ok || d == 18) return targetRaise;
        if (d < 18) {
            uint256 factor = 10 ** (18 - d);
            if (targetRaise > type(uint256).max / factor) return targetRaise;
            return targetRaise * factor;
        }
        if (d > 77) return 0;
        return targetRaise / (10 ** (d - 18));
    }

    function description() external view returns (string memory) {
        return string.concat(
            '{"v":1,"name":"', Str.escapeJson(name),
            '","symbol":"', Str.escapeJson(symbol),
            '","quoteToken":"', Str.toHex(quoteToken),
            '","targetRaise":"', Str.toString(_targetRaise18()),
            unicode'","poolTokenRatio":"1000000000000000000","titleZh":"VeilVault 隐私奖励","titleEn":"VeilVault privacy rewards",',
            unicode'"summaryZh":"募资一半入池一半同交易代买按贡献分配；90% 税费进金库做统一面额隐私奖励 epoch，10% 销毁；买/卖税各 10% 共 30 天；未达标或取消全额退款。",',
            '"summaryEn":"Half the raise seeds the pool, half buys in the launch tx for pro-rata contributor claims; 90% of tax funds uniform-denomination privacy reward epochs, 10% burned; 10%/10% tax for 30 days; missed target or cancellation refunds in full."}'
        );
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {VaultUISchema, VaultMethodSchema, FieldDescriptor, ApproveAction, Str, IERC20} from "./FlapTypes.sol";

interface IVeilLauncherRoles {
    function creator() external view returns (address);
    function hub() external view returns (address);
    function vaultFactory() external view returns (address);
}

/// @title VeilVault
/// @notice Privacy-preserving rewards vault for a Flap Pool Launch tax token.
///         90% of tax revenue routes here (10% burned); the operator opens
///         uniform-denomination reward epochs over Merkle eligibility leaves.
///         This is pseudonymous claiming, NOT anonymous claiming and NOT ZK:
///         the snapshot builder knows which holder submitted which ephemeral
///         key, claim calldata carries the ephemeral in clear, and the claim
///         transaction/stealth recipient/denomination are public. What an
///         outside observer cannot see from chain data alone is the
///         ephemeral-to-holder mapping (if keys are never reused and gas is
///         funded unlinkably). Operator power is bounded on-chain: minimum
///         anonymity set, per-epoch and rolling-window caps, standard
///         denominations, a public challenge delay with guardian veto, and a
///         dataHash pinning the published leaf list. Guardian cannot open
///         epochs. Accounting is balance-delta based.
contract VeilVault {
    uint256 public constant MIN_LEAVES = 16;
    // BUG-HUNT-11A: bound declared leafCount (proof depth <= 16). An
    // unbounded leafCount lets a compromised operator reserve the full
    // 25% epoch cap behind a root with a handful of real leaves
    // (root-extension: fold a 16-leaf root upward, declare 2^k leaves),
    // locking the reserve for the whole claim window at ~zero payout.
    // Larger holder sets split across epochs at the same denomination.
    uint256 public constant MAX_LEAVES = 65536;
    uint256 public constant MAX_EPOCH_BPS = 2500; // single epoch <= 25% of unallocated
    uint256 public constant MAX_WINDOW_BPS = 5000; // rolling 7d <= 50% of window base
    uint256 public constant WINDOW = 7 days;
    uint256 public constant CHALLENGE_PERIOD = 1 days;

    address public taxToken;
    address public quoteToken; // address(0) = native BNB
    address public launcher;
    address public operator;
    address public guardian;
    uint256 public claimWindow;
    bool internal _initialized;
    /// @dev Payable view: the beacon proxy verifies initialization via
    ///      delegatecall inside its payable constructor, and delegatecall
    ///      inherits msg.value, which a non-payable getter would reject.
    function initialized() external payable returns (bool) { return _initialized; }

    uint256 public accounted;
    uint256 public unallocated;
    uint256 public totalClaimed;
    uint256 public reserveShortfall;
    uint256 public epochCount;
    uint256 public windowStart;
    uint256 public windowBase;
    uint256 public windowSpent;

    struct Epoch {
        bytes32 root;
        bytes32 dataHash;
        uint256 denomination;
        uint256 leafCount;
        uint256 claimedCount;
        uint256 claimStart;
        uint256 deadline;
        bool closed;
    }

    mapping(uint256 epochId => Epoch) public epochs;
    mapping(bytes32 nullifier => bool used) public nullifierUsed;
    bool private _locked;
    // Appended storage (BUG-HUNT-5): one-time-use registries + challenge
    // serialisation. Fresh deploys start empty; an upgraded live proxy does
    // not backfill pre-upgrade claim history.
    mapping(address ephemeral => bool used) public ephemeralClaimed;
    mapping(address stealth => bool used) public stealthClaimed;
    uint256 public challengeUntil;
    address public pendingGuardian; // BUG-HUNT-6: two-step guardian rotation
    // BUG-HUNT-9 (external-case round): exact rolling-window accounting,
    // veto marking, pending-guardian expiry. Appended; upgraded proxies
    // read 0 for pre-upgrade epochs (treated as non-vetoed, base skipped).
    mapping(uint256 epochId => bool vetoed) public epochVetoed;
    mapping(uint256 epochId => uint256 base) public epochWindowBase;
    uint256 public pendingGuardianExpiry;
    uint256[46] private __gap; // append-only storage discipline

    event RevenueSynced(uint256 delta, uint256 unallocated);
    event EpochOpened(uint256 indexed epochId, bytes32 root, bytes32 dataHash, uint256 denomination, uint256 leafCount, uint256 claimStart, uint256 deadline);
    event EpochVetoed(uint256 indexed epochId, uint256 returnedToUnallocated);
    event EpochClosed(uint256 indexed epochId, uint256 returnedToUnallocated);
    event Claimed(uint256 indexed epochId, address stealthRecipient, uint256 denomination);
    event OperatorRotated(address indexed oldOperator, address indexed newOperator);
    event GuardianRotated(address indexed oldGuardian, address indexed newGuardian);
    event GuardianRotationProposed(address indexed currentGuardian, address indexed pendingGuardian);
    event GuardianRotationCancelled(address indexed currentGuardian, address indexed pendingGuardian);
    event EpochEmergencyClosed(uint256 indexed epochId, uint256 returnedToUnallocated);
    event SyncSkipped(); // BUG-HUNT-10: quote balanceOf unavailable on brake paths
    // BUG-HUNT-16A: log-only indexers (subgraph model) must be able to
    // reconstruct initial roles/config and shortfall accounting.
    // initialize() previously emitted nothing, and a balance shortfall
    // emitted RevenueSynced(0, unallocated), losing the shortfall amount
    // and reserveShortfall. RevenueSynced now means delta > 0 only.
    event VaultInitialized(address indexed taxToken, address quoteToken, address indexed launcher, address indexed operator, address guardian, uint256 claimWindow);
    event RevenueShortfall(uint256 shortfall, uint256 unallocated, uint256 reserveShortfall);

    error NotOperator();
    error NotGuardian();
    error ZeroAddress();
    error InvalidEpochParams();
    error AnonymitySetTooSmall(uint256 leafCount);
    error NonStandardDenomination(uint256 denomination);
    error DenominationTooSmall(uint256 denomination, uint256 minimum);
    error TooManyLeaves(uint256 leafCount);
    error EpochTooLarge(uint256 budget, uint256 cap);
    error WindowCapExceeded(uint256 spent, uint256 cap);
    error InsufficientUnallocated(uint256 need, uint256 have);
    error EpochNotOpen(uint256 epochId);
    error EpochStillOpen(uint256 epochId);
    error EpochInChallenge(uint256 epochId, uint256 claimStart);
    error EpochExhausted(uint256 epochId);
    error NullifierUsed();
    error InvalidProof();
    error InvalidSignature();
    error TransferFailed();
    error Reentrant();
    error AlreadyInitialized();
    error EphemeralReused();
    error StealthReused();
    error StealthNotFresh();

    modifier nonReentrant() {
        if (_locked) revert Reentrant();
        _locked = true;
        _;
        _locked = false;
    }

    /// @dev Implementation constructor disables initializers on itself;
    ///      beacon proxies initialize their own storage once.
    constructor() {
        _initialized = true;
    }

    function initialize(address taxToken_, address quoteToken_, address launcher_, address operator_, address guardian_, uint256 claimWindow_) external {
        if (_initialized) revert AlreadyInitialized();
        if (taxToken_ == address(0) || launcher_ == address(0) || operator_ == address(0) || guardian_ == address(0)) revert ZeroAddress();
        // Veto check must be a different party, and no role may be a contract
        // in this system that cannot act: guardian == launcher/vault means
        // veto+rotation can never be called (launcher has no such function),
        // operator == vault/token means epochs can never open.
        // BUG-HUNT-15A: precompile/system range (<0x100, EIP-1352; BSC
        // Jenner/Hooke added 0x70-0x72) can never originate a call, so a
        // role there is bricked (guardian) or dead (operator/creator).
        if (
            operator_ < address(0x100) || guardian_ < address(0x100)
                || launcher_ < address(0x100) || taxToken_ < address(0x100)
                || (quoteToken_ != address(0) && quoteToken_ < address(0x100))
                || operator_ == guardian_ || operator_ == launcher_ || guardian_ == launcher_
                || operator_ == address(this) || guardian_ == address(this)
                || operator_ == taxToken_ || operator_ == quoteToken_
                || guardian_ == taxToken_ || guardian_ == quoteToken_
                // FINAL-A: quote == tax token makes dispatch/claim
                // accounting self-referential (revenue paid in the
                // taxed asset itself); the Portal launch path can
                // never produce it, a clone/direct init could.
                || (quoteToken_ != address(0) && taxToken_ == quoteToken_)
                // C1 (VERIFY, v18): quote/tax as launcher or the vault
                // itself is self-referential accounting (clone path).
                || quoteToken_ == launcher_ || quoteToken_ == address(this)
                || taxToken_ == launcher_ || taxToken_ == address(this)
        ) revert InvalidEpochParams();
        // BUG-HUNT-9: 1-day claim windows let an operator time an epoch so
        // rights expire during an outage/freeze (deadline never pauses);
        // 7 days is the floor.
        if (claimWindow_ < 7 days || claimWindow_ > 90 days) revert InvalidEpochParams();
        _initialized = true;
        taxToken = taxToken_;
        quoteToken = quoteToken_;
        launcher = launcher_;
        operator = operator_;
        guardian = guardian_;
        claimWindow = claimWindow_;
        // BUG-HUNT-12A: the vault guardian is the VaultFactory guardian at
        // launch time, which may have rotated since the launcher was
        // created. Reject operator/guardian colliding with the launcher's
        // creator/hub/vaultFactory (guardian == creator collapses
        // cancel+veto+rotateOperator into the creator). Reverting here
        // rolls back the whole launch; contributions stay refundable.
        if (_isSeparatedParty(operator_) || _isSeparatedParty(guardian_)) revert InvalidEpochParams();
        // C1 (VERIFY, v18): quote as the launcher's creator/hub/
        // vaultFactory (clone launcher could wire quote to a role).
        if (quoteToken_ != address(0) && _isSeparatedPartyExQuote(quoteToken_)) {
            revert InvalidEpochParams();
        }
        // DEEP D3 (2026-12-30): tax token as the launcher's creator/hub/
        // vaultFactory (clone path) makes dispatch accounting name a
        // system party as the taxed asset; reject like quote.
        if (_isSeparatedPartyExTax(taxToken_)) revert InvalidEpochParams();
        emit VaultInitialized(taxToken_, quoteToken_, launcher_, operator_, guardian_, claimWindow_);
    }

    receive() external payable {}

    /// @dev BUG-HUNT-14A: gas-capped staticcall returning one word.
    ///      An uncapped call forwards 63/64 of the tx gas, so a quote /
    ///      launcher getter that burns gas (paused, broken or bad-upgrade
    ///      contract) OOGs the caller even on the best-effort brake
    ///      paths, and `bytes memory ret` copies all returndata, so a
    ///      return-bomb balanceOf memory-expands the caller to death.
    ///      Cap the gas and check returndatasize before touching it.
    function _staticUint(address target, bytes memory data, uint256 gasCap)
        internal view returns (bool ok, uint256 v)
    {
        assembly {
            ok := staticcall(gasCap, target, add(data, 0x20), mload(data), 0x00, 0x20)
            if iszero(eq(returndatasize(), 0x20)) { ok := 0 }
            v := mload(0x00)
        }
        if (!ok) v = 0;
    }

    function _quoteBalance() internal view returns (uint256) {
        if (quoteToken == address(0)) return address(this).balance;
        // BUG-HUNT-10: exact returndata size; a reverting / return-bomb
        // balanceOf must fail closed here, and the brake paths below use
        // the best-effort variant instead. BUG-HUNT-14A: gas-capped
        // (100k is far above any legit balanceOf, incl. proxies).
        (bool ok, uint256 bal) = _staticUint(
            quoteToken, abi.encodeWithSelector(IERC20.balanceOf.selector, address(this)), 100_000);
        if (!ok) revert TransferFailed();
        return bal;
    }

    function sync() public nonReentrant returns (uint256 delta) { return _sync(); }

    function _sync() internal returns (uint256 delta) { return _syncWith(_quoteBalance()); }

    /// @dev BUG-HUNT-10 (M1): veto/close/emergency/rotate are the brake;
    ///      a quote whose balanceOf reverts (pause/upgrade accident, or a
    ///      creator+operator-chosen controllable quote) must not brick
    ///      them during the challenge period. Skip sync, keep accounted.
    function _syncBestEffort() internal {
        if (quoteToken == address(0)) { _sync(); return; }
        (bool ok, uint256 bal) = _staticUint(
            quoteToken, abi.encodeWithSelector(IERC20.balanceOf.selector, address(this)), 100_000);
        if (!ok) { emit SyncSkipped(); return; }
        _syncWith(bal);
    }

    function _syncWith(uint256 bal) internal returns (uint256 delta) {
        if (bal > accounted) {
            delta = bal - accounted;
            accounted = bal;
            // Recovery first offsets any reserve shortfall: crediting the
            // full delta to unallocated while reserveShortfall is still
            // outstanding double-counts the recovered balance (phantom
            // unallocated > accounted, inflating the % caps) and the later
            // close/veto absorption would then write it off a second time.
            uint256 absorbed = delta < reserveShortfall ? delta : reserveShortfall;
            reserveShortfall -= absorbed;
            unallocated += delta - absorbed;
            emit RevenueSynced(delta, unallocated);
        } else if (bal < accounted) {
            uint256 shortfall = accounted - bal;
            accounted = bal;
            if (shortfall >= unallocated) {
                reserveShortfall += shortfall - unallocated;
                unallocated = 0;
            } else {
                unallocated -= shortfall;
            }
            emit RevenueShortfall(shortfall, unallocated, reserveShortfall);
        }
    }

    /// @notice Standard denominations {1,2,5}x10^k: no tail-number fingerprint,
    ///         no operator watermarking via denomination low digits.
    function isStandardDenomination(uint256 d) public pure returns (bool) {
        if (d == 0) return false;
        while (d % 10 == 0) d /= 10;
        return d == 1 || d == 2 || d == 5;
    }

    /// @notice BUG-HUNT-11A: denomination floor of 0.001 quote units.
    ///         A 1-wei denomination is a standard tier, so without a floor
    ///         an operator could open dust epochs whose claims are worth
    ///         less than claim gas (nobody rationally claims), occupying
    ///         the serialised challenge slot and pinning the rolling-window
    ///         base at a low balance (see _rollingWindow). The floor is
    ///         deliberately tiny: it kills pure-grief dust, it does not
    ///         price the reward (denomination vs sybil cost / gas is an
    ///         operator policy choice, disclosed in the README).
    function minDenomination() public view returns (uint256) {
        if (quoteToken == address(0)) return 1e15; // 0.001 BNB (18 decimals)
        // BUG-HUNT-14A: capped low-level read; an uncapped try/catch
        // forwards 63/64 of openEpoch's gas to a gas-burning decimals()
        // and the 1/64 left cannot finish the epoch writes.
        (bool ok, uint256 d) = _staticUint(
            quoteToken, abi.encodeWithSelector(IERC20.decimals.selector), 50_000);
        if (!ok) return 1; // nonstandard/broken quote: raw units
        // BUG-HUNT-12A: 10 ** (d - 3) panics for d > 80; cap at 10^77
        // (largest power of ten below 2^256); above that no standard
        // denomination can meet the floor anyway.
        if (d < 3) return 1;
        uint256 exp = d - 3;
        return 10 ** (exp > 77 ? 77 : exp);
    }

    /// @notice Open an epoch. Operator only (guardian vetoes, never opens).
    ///         Leaves = leafOf(epochId, ephemeral); dataHash pins the published
    ///         sorted leaf list + snapshot block + rule version off-chain.
    function openEpoch(bytes32 root, bytes32 dataHash, uint256 denomination, uint256 leafCount)
        external
        nonReentrant
        returns (uint256 epochId)
    {
        if (msg.sender != operator) revert NotOperator();
        // One epoch in challenge at a time: the guardian reviews a single
        // leaf list per challenge period, so a compromised/griefing
        // operator cannot flood vetoes or hide a rug epoch in a batch.
        if (block.timestamp < challengeUntil) revert EpochInChallenge(epochCount, challengeUntil);
        if (root == bytes32(0) || dataHash == bytes32(0)) revert InvalidEpochParams();
        if (leafCount < MIN_LEAVES) revert AnonymitySetTooSmall(leafCount);
        if (leafCount > MAX_LEAVES) revert TooManyLeaves(leafCount);
        if (!isStandardDenomination(denomination)) revert NonStandardDenomination(denomination);
        uint256 minDenom = minDenomination();
        if (denomination < minDenom) revert DenominationTooSmall(denomination, minDenom);
        _sync();
        uint256 cap = unallocated * MAX_EPOCH_BPS / 10000;
        // DEEP D2: denomination * leafCount overflowed into an arithmetic
        // panic for huge standard denominations; compare division-first
        // so the operator gets the clean EpochTooLarge error.
        if (denomination > cap / leafCount) revert EpochTooLarge(denomination, cap);
        uint256 budget = denomination * leafCount;
        // BUG-HUNT-9: exact rolling window, not a fixed window. A fixed
        // 7-day counter resets at the boundary, so budgets opened either
        // side of the seam could reach ~75% of the pool inside one real
        // 7-day span despite the advertised "50% rolling" cap (classic
        // fixed-window boundary burst). Sum the budgets of non-vetoed
        // epochs opened inside the last WINDOW; the cap base is the
        // smallest pool base recorded by those epochs (and the current
        // pool), so a mid-window donation/revenue spike cannot raise
        // the cap, only age out with the epochs that pinned it.
        (uint256 recentSpent, uint256 rollingBase) = _rollingWindow();
        uint256 currentBase = unallocated + recentSpent;
        if (rollingBase == 0 || currentBase < rollingBase) rollingBase = currentBase;
        uint256 windowCap = rollingBase * MAX_WINDOW_BPS / 10000;
        if (recentSpent + budget > windowCap) revert WindowCapExceeded(recentSpent + budget, windowCap);
        windowStart = block.timestamp;
        windowBase = rollingBase;
        windowSpent = recentSpent + budget;
        unallocated -= budget;
        epochId = ++epochCount;
        epochWindowBase[epochId] = currentBase;
        uint256 claimStart = block.timestamp + CHALLENGE_PERIOD;
        uint256 deadline = claimStart + claimWindow;
        epochs[epochId] = Epoch(root, dataHash, denomination, leafCount, 0, claimStart, deadline, false);
        challengeUntil = claimStart;
        emit EpochOpened(epochId, root, dataHash, denomination, leafCount, claimStart, deadline);
    }

    /// @dev Budgets of non-vetoed epochs opened within the last WINDOW and
    ///      the smallest pool base they recorded (0 if none). Challenge
    ///      serialisation bounds opens to >=12h apart, so at most ~15
    ///      epochs can sit inside 7 days; scanning the last 32 is exact
    ///      with margin and keeps openEpoch gas bounded forever.
    function _rollingWindow() internal view returns (uint256 spent, uint256 minBase) {
        uint256 n = epochCount;
        uint256 floor_ = n > 32 ? n - 32 : 0;
        for (uint256 id = n; id > floor_; --id) {
            Epoch storage e = epochs[id];
            uint256 openedAt = e.claimStart - CHALLENGE_PERIOD;
            if (block.timestamp >= openedAt + WINDOW) break;
            if (epochVetoed[id]) continue;
            uint256 epochBudget = e.denomination * e.leafCount;
            spent += epochBudget;
            uint256 b = epochWindowBase[id];
            // BUG-HUNT-11A: only material epochs pin the rolling base.
            // A dust epoch opened at a low balance otherwise pins
            // minBase for 7 days, so a later legitimate revenue spike
            // cannot fund a normal epoch (cap = 50% of the dust-era
            // base) -- base-pinning grief at near-zero budget. Dust
            // budgets still count in `spent`; they just do not set the
            // base. Material = budget >= 1% of its recorded base; the
            // anti-donation property for real epochs is unchanged.
            if (b != 0 && epochBudget * 100 >= b && (minBase == 0 || b < minBase)) minBase = b;
        }
    }

    /// @notice Guardian veto during the challenge period only; reserve returns.
    function vetoEpoch(uint256 epochId) external nonReentrant {
        if (msg.sender != guardian) revert NotGuardian();
        _vetoEpoch(epochId);
    }

    function _vetoEpoch(uint256 epochId) internal {
        Epoch storage e = epochs[epochId];
        if (e.root == bytes32(0) || e.closed) revert EpochNotOpen(epochId);
        if (block.timestamp >= e.claimStart) revert EpochStillOpen(epochId);
        _syncBestEffort();
        e.closed = true;
        epochVetoed[epochId] = true; // rolling window excludes vetoed budgets
        // Cooldown, not instant refill: open->veto->open loops would let a
        // compromised operator burn guardian gas/attention every block and
        // hide a rug epoch in the flood. 12h still allows a corrected epoch.
        if (e.claimStart == challengeUntil) challengeUntil = block.timestamp + 12 hours;
        uint256 returned = e.denomination * e.leafCount;
        // A vetoed epoch paid nobody: restore its rolling-window quota so a
        // corrected epoch can re-open, but only if this epoch's budget was
        // counted in the still-current window (opened at/after windowStart).
        uint256 openedAt = e.claimStart - CHALLENGE_PERIOD;
        if (openedAt >= windowStart && block.timestamp < windowStart + WINDOW) {
            windowSpent -= returned;
        }
        uint256 absorbed = returned < reserveShortfall ? returned : reserveShortfall;
        reserveShortfall -= absorbed;
        returned -= absorbed;
        unallocated += returned;
        emit EpochVetoed(epochId, returned);
    }

    function closeEpoch(uint256 epochId) external nonReentrant {
        Epoch storage e = epochs[epochId];
        if (e.root == bytes32(0) || e.closed) revert EpochNotOpen(epochId);
        if (block.timestamp <= e.deadline) revert EpochStillOpen(epochId);
        _syncBestEffort();
        e.closed = true;
        uint256 returned = e.denomination * (e.leafCount - e.claimedCount);
        uint256 absorbed = returned < reserveShortfall ? returned : reserveShortfall;
        reserveShortfall -= absorbed;
        returned -= absorbed;
        unallocated += returned;
        emit EpochClosed(epochId, returned);
    }

    /// @notice Guardian emergency brake after the challenge period
    ///         (BUG-HUNT-9): a bad root / compromised operator discovered
    ///         mid-claim previously left beacon upgrade as the only brake.
    ///         Unclaimed reserve returns to unallocated; paid claims stand;
    ///         the budget still counts in the rolling window (no quota
    ///         laundering via open->emergency-close cycles). Guardian is
    ///         already the trust root (veto + upgrade), so this adds no
    ///         new trust, only a bounded, auditable stop.
    function emergencyCloseEpoch(uint256 epochId) external nonReentrant {
        if (msg.sender != guardian) revert NotGuardian();
        Epoch storage e = epochs[epochId];
        if (e.root == bytes32(0) || e.closed) revert EpochNotOpen(epochId);
        // BUG-HUNT-11B: in-challenge the brake is vetoEpoch (quota restore
        // + 12h cooldown); emergency-close there silently burned the
        // rolling-window quota for 7 days and left challengeUntil at the
        // original claimStart. Match the documented state machine.
        if (block.timestamp < e.claimStart) revert EpochInChallenge(epochId, e.claimStart);
        _syncBestEffort();
        e.closed = true;
        uint256 returned = e.denomination * (e.leafCount - e.claimedCount);
        uint256 absorbed = returned < reserveShortfall ? returned : reserveShortfall;
        reserveShortfall -= absorbed;
        returned -= absorbed;
        unallocated += returned;
        emit EpochEmergencyClosed(epochId, returned);
    }

    /// @notice EIP-712 domain separator, computed dynamically so a chain
    ///         fork / different vault proxy can never reuse a signature
    ///         (BUG-HUNT-13C: the legacy personal_sign digest showed the
    ///         signer only opaque hex -- blind signing -- and carried no
    ///         protocol name/version domain).
    function domainSeparator() public view returns (bytes32) {
        return keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256(bytes("VeilVault")), keccak256(bytes("1")), block.chainid, address(this)));
    }

    /// @notice EIP-712 typed-data digest for Claim(epochId, stealthRecipient):
    ///         wallets render the fields (eth_signTypedData_v4) instead of
    ///         a bare hash. Legacy personal_sign signatures do not verify.
    function claimDigest(uint256 epochId, address stealthRecipient) public view returns (bytes32) {
        bytes32 structHash = keccak256(abi.encode(
            keccak256("Claim(uint256 epochId,address stealthRecipient)"), epochId, stealthRecipient));
        return keccak256(abi.encodePacked(bytes2(0x1901), domainSeparator(), structHash));
    }

    function nullifierOf(uint256 epochId, address ephemeral) public view returns (bytes32) {
        return keccak256(abi.encode(address(this), block.chainid, epochId, ephemeral));
    }

    /// @notice Domain-separated leaf: same ephemeral cannot be linked across
    ///         vaults/chains/epochs by leaf hash alone.
    function leafOf(uint256 epochId, address ephemeral) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), epochId, ephemeral));
    }

    function claim(
        uint256 epochId,
        address ephemeral,
        address stealthRecipient,
        bytes32[] calldata proof,
        bytes calldata signature
    ) external nonReentrant {
        if (ephemeral == address(0) || stealthRecipient == address(0)) revert ZeroAddress();
        Epoch storage e = epochs[epochId];
        if (e.root == bytes32(0) || e.closed || block.timestamp > e.deadline) revert EpochNotOpen(epochId);
        if (block.timestamp < e.claimStart) revert EpochInChallenge(epochId, e.claimStart);
        if (e.claimedCount >= e.leafCount) revert EpochExhausted(epochId);
        _sync();
        bytes32 nullifier = nullifierOf(epochId, ephemeral);
        if (nullifierUsed[nullifier]) revert NullifierUsed();
        // BUG-HUNT-9: proof depth must match the declared leafCount
        // (duplicate-last tree: depth = ceil(log2(leafCount))). A 1-leaf
        // root declared as 16 (fake anonymity set) or a 100-leaf root
        // declared as 16 (first-come race for a 16-share budget) now
        // fails every claim in the challenge period's aftermath instead
        // of paying the operator's leaves first.
        if (proof.length != _proofDepth(e.leafCount)) revert InvalidProof();
        if (!_verifyProof(e.root, leafOf(epochId, ephemeral), proof)) revert InvalidProof();
        if (_recover(claimDigest(epochId, stealthRecipient), signature) != ephemeral) revert InvalidSignature();
        // One-time-use enforcement (privacy is the product): claim calldata
        // reveals the ephemeral in clear, so reusing an ephemeral across
        // epochs or paying a previously paid stealth address links claims
        // with certainty. Paying the ephemeral/operator/guardian/launcher/
        // vault itself is never a fresh stealth recipient.
        if (ephemeralClaimed[ephemeral]) revert EphemeralReused();
        if (stealthClaimed[stealthRecipient]) revert StealthReused();
        // BUG-HUNT-10 (L1): reuse the full separation set (creator/hub/
        // vaultFactory included) plus pendingGuardian; paying creator/hub/
        // factory links the claim and strands funds.
        if (
            stealthRecipient == ephemeral || stealthRecipient == operator || stealthRecipient == guardian
                || _isActivePendingGuardian(stealthRecipient) || _isSeparatedParty(stealthRecipient)
                || stealthRecipient < address(0x100) // precompiles/system: native call succeeds, funds vanish
                // BUG-HUNT-13B: code-bearing stealth executes code on native
                // payout (contract receive / EIP-7702 delegation designator,
                // live on BSC since Pascal/BEP-441): a sweeper delegate
                // forwards the denomination to an attacker in the claim tx
                // itself. Fresh stealth is a plain EOA; undelegate first.
                // Nobody else can put code at a generated EOA address
                // (7702 needs its key), so this creates no griefing DoS --
                // unlike a balance check, which 1-wei dust front-running
                // would weaponise (see atk13 dust test).
                || stealthRecipient.code.length != 0
        ) revert StealthNotFresh();
        // An ephemeral that IS a known role/token address names that party in
        // claim calldata with certainty (builder laziness or key recycling).
        if (
            ephemeral < address(0x100) // 15A: precompile ephemeral can never sign
                || ephemeral == operator || ephemeral == guardian || _isActivePendingGuardian(ephemeral)
                || _isSeparatedParty(ephemeral)
                || ephemeral.code.length != 0 // 13B: delegated/contract ephemeral is a known smart account, not a one-time key
        ) revert StealthNotFresh();
        if (_quoteBalance() < e.denomination) revert InsufficientUnallocated(e.denomination, _quoteBalance());
        nullifierUsed[nullifier] = true;
        ephemeralClaimed[ephemeral] = true;
        stealthClaimed[stealthRecipient] = true;
        e.claimedCount += 1;
        totalClaimed += e.denomination;
        accounted -= e.denomination;
        bool ok;
        if (quoteToken == address(0)) {
            (ok,) = stealthRecipient.call{value: e.denomination}("");
        } else {
            // BUG-C3: empty return from a codeless address is not payment.
            if (quoteToken.code.length == 0) revert TransferFailed();
            // BUG-HUNT-10 (M2/M3): judge by sender balance delta, not the
            // return value. True-but-noop / partial-cap tokens would burn
            // the nullifier unpaid; extra-debit tokens would eat reserves;
            // false-on-success (XAUt-type) / malformed returns must not
            // brick a transfer that actually moved exactly denomination.
            uint256 beforeBal = _quoteBalance();
            (bool callOk,) =
                quoteToken.call(abi.encodeWithSelector(IERC20.transfer.selector, stealthRecipient, e.denomination));
            ok = callOk && beforeBal >= e.denomination && _quoteBalance() == beforeBal - e.denomination;
        }
        if (!ok) revert TransferFailed();
        emit Claimed(epochId, stealthRecipient, e.denomination);
    }

    function _proofDepth(uint256 leafCount) internal pure returns (uint256 depth) {
        uint256 n = 1;
        while (n < leafCount) {
            n <<= 1;
            ++depth;
        }
    }

    function _verifyProof(bytes32 root, bytes32 leaf, bytes32[] calldata proof) internal pure returns (bool) {
        bytes32 node = leaf;
        for (uint256 i = 0; i < proof.length; ++i) {
            bytes32 sib = proof[i];
            node = node < sib ? keccak256(abi.encodePacked(node, sib)) : keccak256(abi.encodePacked(sib, node));
        }
        return node == root;
    }

    function _recover(bytes32 digest, bytes calldata sig) internal pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(sig.offset)
            s := calldataload(add(sig.offset, 32))
            v := byte(0, calldataload(add(sig.offset, 64)))
        }
        if (v != 27 && v != 28) return address(0);
        if (uint256(s) > 0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0) return address(0);
        return ecrecover(digest, v, r, s);
    }

    /// @notice Guardian rotates a lost/compromised operator. Guardian is
    ///         already the trust root (veto + beacon upgrade), so this adds
    ///         no new trust; without it a lost operator key locks all tax
    ///         revenue forever (guardian cannot open epochs by design).
    /// @dev BUG-HUNT-9: rotation blacklists must cover every party that
    ///      cannot act or must stay separated (creator/hub/factories),
    ///      not only the roles stored in this vault.
    function _isSeparatedParty(address a) internal view returns (bool) {
        return _isSeparatedPartyMode(a, true, true);
    }
    /// @dev Same set minus quoteToken itself, for checking the quote.
    function _isSeparatedPartyExQuote(address a) internal view returns (bool) {
        return _isSeparatedPartyMode(a, false, true);
    }
    /// @dev Same set minus taxToken itself, for checking the tax token.
    function _isSeparatedPartyExTax(address a) internal view returns (bool) {
        return _isSeparatedPartyMode(a, true, false);
    }
    function _isSeparatedPartyMode(address a, bool includeQuote, bool includeTax) internal view returns (bool) {
        if (
            a == address(0) || a == launcher || a == address(this)
                || (includeTax && a == taxToken)
                || (includeQuote && a == quoteToken)
        ) return true;
        // BUG-HUNT-10: try/catch does NOT catch Solidity's extcodesize
        // revert on a codeless launcher (found by atk10 direct-vault test).
        if (launcher.code.length == 0) return false;
        // BUG-HUNT-14A: capped reads (30k each); a bad launcher upgrade
        // whose role getters burn gas must not brick claim/rotation.
        // A getter that fails the cap is treated as unreadable, same as
        // the previous try/catch.
        (bool okC, uint256 c) = _staticUint(
            launcher, abi.encodeWithSelector(IVeilLauncherRoles.creator.selector), 30_000);
        if (okC && a == address(uint160(c))) return true;
        (bool okH, uint256 h) = _staticUint(
            launcher, abi.encodeWithSelector(IVeilLauncherRoles.hub.selector), 30_000);
        if (okH && a == address(uint160(h))) return true;
        (bool okF, uint256 f) = _staticUint(
            launcher, abi.encodeWithSelector(IVeilLauncherRoles.vaultFactory.selector), 30_000);
        if (okF && a == address(uint160(f))) return true;
        // DEEP D1: the vault factory's beacon and the paired launcher
        // factory (and its beacon) are system parties too: rotating a
        // guardian/operator onto them proposes a role that can never act.
        if (okF && f != 0) {
            address vf = address(uint160(f));
            if (vf.code.length != 0) {
                (bool okB, uint256 b) = _staticUint(
                    vf, abi.encodeWithSignature("beacon()"), 30_000);
                if (okB && a == address(uint160(b))) return true;
                (bool okL, uint256 l) = _staticUint(
                    vf, abi.encodeWithSignature("launcherFactory()"), 30_000);
                if (okL && a == address(uint160(l))) return true;
                if (okL && l != 0 && address(uint160(l)).code.length != 0) {
                    (bool okLB, uint256 lb) = _staticUint(
                        address(uint160(l)), abi.encodeWithSignature("beacon()"), 30_000);
                    if (okLB && a == address(uint160(lb))) return true;
                }
            }
        }
        return false;
    }

    /// @dev BUG-HUNT-11B: an expired guardian proposal is dead; it must not
    ///      keep blocking claims/rotations to that address forever.
    ///      Re-proposing it after it was used as stealth/ephemeral is
    ///      rejected in rotateGuardian/rotateOperator, so expiry cannot
    ///      launder a claim link into a role.
    function _isActivePendingGuardian(address a) internal view returns (bool) {
        return pendingGuardian != address(0) && a == pendingGuardian
            && block.timestamp <= pendingGuardianExpiry;
    }

    function rotateOperator(address newOperator) external nonReentrant {
        if (msg.sender != guardian) revert NotGuardian();
        if (
            newOperator < address(0x100) // 15A: one-step rotation to a precompile kills epochs
                || newOperator == guardian || newOperator == operator || _isSeparatedParty(newOperator)
                // BUG-HUNT-7: rotating operator onto the pending guardian would
                // let acceptGuardian() collapse operator==guardian afterwards.
                || _isActivePendingGuardian(newOperator)
                // BUG-HUNT-11B: a public role on a used stealth/ephemeral
                // retroactively links that claim to the role holder.
                || stealthClaimed[newOperator] || ephemeralClaimed[newOperator]
        ) {
            revert InvalidEpochParams();
        }
        // Incident response must stop the bleeding in the same tx: a rug
        // epoch opened by a compromised operator is vetoed here, not left
        // for a second guardian tx that may be forgotten.
        if (epochCount > 0 && block.timestamp < epochs[epochCount].claimStart && !epochs[epochCount].closed) {
            _vetoEpoch(epochCount);
        }
        emit OperatorRotated(operator, newOperator);
        operator = newOperator;
    }

    /// @notice Guardian rotation is two-step: propose here, the pending
    ///         guardian must acceptGuardian(). A one-step typo/dead-address
    ///         rotation irreversibly kills veto+rotation+upgrade at once;
    ///         accept proves the new guardian controls its key and is alive.
    function rotateGuardian(address newGuardian) external nonReentrant {
        if (msg.sender != guardian) revert NotGuardian();
        if (
            newGuardian < address(0x100) // 15A: pending guardian there can never accept
                || newGuardian == operator || newGuardian == guardian || _isSeparatedParty(newGuardian)
                || stealthClaimed[newGuardian] || ephemeralClaimed[newGuardian] // BUG-HUNT-11B
        ) {
            revert InvalidEpochParams();
        }
        pendingGuardian = newGuardian;
        // BUG-HUNT-9: proposals expire (Ronin un-revoked allowlist); a
        // leaked pending key must not accept forever.
        pendingGuardianExpiry = block.timestamp + 7 days;
        emit GuardianRotationProposed(guardian, newGuardian);
    }

    function cancelGuardianRotation() external nonReentrant {
        if (msg.sender != guardian) revert NotGuardian();
        if (pendingGuardian == address(0)) revert InvalidEpochParams();
        emit GuardianRotationCancelled(guardian, pendingGuardian);
        pendingGuardian = address(0);
        pendingGuardianExpiry = 0;
    }

    function acceptGuardian() external nonReentrant {
        if (msg.sender != pendingGuardian || pendingGuardian == address(0)) revert NotGuardian();
        if (block.timestamp > pendingGuardianExpiry) revert InvalidEpochParams();
        // Recheck at accept time: roles may have rotated since the proposal
        // (BUG-HUNT-7 operator==guardian collapse via pending guardian).
        if (
            pendingGuardian < address(0x100) // 15A: recheck (pre-upgrade proposal)
                || pendingGuardian == operator || _isSeparatedParty(pendingGuardian)
                || stealthClaimed[pendingGuardian] || ephemeralClaimed[pendingGuardian] // BUG-HUNT-11B
        ) {
            revert InvalidEpochParams();
        }
        emit GuardianRotated(guardian, pendingGuardian);
        guardian = pendingGuardian;
        pendingGuardian = address(0);
        pendingGuardianExpiry = 0;
    }

    function veilKind() external pure returns (bytes32) { return keccak256("VeilVault"); }

    /// @notice BUG-HUNT-14C: chain-time anchor for UIs. Phase display /
    ///         claim-button gating must not use the viewer's local
    ///         clock: a fast clock enables claim during the challenge
    ///         period (revert + gas burn), a slow clock hides an open
    ///         window or enables claim after the deadline. UIs read
    ///         chainNow() with the epoch and tick locally from there.
    function chainNow() external view returns (uint256) { return block.timestamp; }

    /// @notice Storage-layout fingerprint (BUG-HUNT-13C): hash of the
    ///         canonical slot assignment below. The beacon pins the
    ///         fingerprint of its first implementation and refuses an
    ///         upgrade whose fingerprint differs, so a same-kind
    ///         implementation compiled with an inserted/reordered
    ///         variable (every later slot shifted, roles/balances
    ///         reinterpreted) cannot be pasted in by mistake. Appending
    ///         into __gap keeps this prefix fingerprint unchanged.
    ///         Forgeable by a malicious guardian like veilKind: this is
    ///         mistake-proofing, not a security boundary.
    function veilStorageLayout() external pure returns (bytes32) {
        return keccak256("VeilVault.storage.v1:"
            "0:address:taxToken;1:address:quoteToken;2:address:launcher;3:address:operator;"
            "4:address:guardian;5:uint256:claimWindow;6:bool:_initialized;7:uint256:accounted;"
            "8:uint256:unallocated;9:uint256:totalClaimed;10:uint256:reserveShortfall;"
            "11:uint256:epochCount;12:uint256:windowStart;13:uint256:windowBase;14:uint256:windowSpent;"
            "15:mapping:epochs;16:mapping:nullifierUsed;17:bool:_locked;18:mapping:ephemeralClaimed;"
            "19:mapping:stealthClaimed;20:uint256:challengeUntil;21:address:pendingGuardian;"
            "22:mapping:epochVetoed;23:mapping:epochWindowBase;24:uint256:pendingGuardianExpiry;"
            "25:uint256[46]:__gap");
    }

    function description() external view returns (string memory) {
        return string.concat(
            "VeilVault: 90% of tax revenue routes here (10% burned); all of it funds uniform-denomination ",
            "privacy reward epochs, no fee and no commission. Recipients: eligible holders claiming one ",
            "standard denomination per epoch to a fresh stealth address (Merkle eligibility + nullifier; ",
            "pseudonymous claiming, not anonymous, not ZK, not ERC-5564; operator ",
            Str.toHex(operator),
            " publishes epoch roots under on-chain caps, guardian ",
            Str.toHex(guardian),
            " may veto during the 1-day challenge period, claim window ",
            Str.toString(claimWindow),
            "s. Revenue recognised: ",
            Str.toString(accounted),
            "; unallocated: ",
            Str.toString(unallocated),
            "; claimed: ",
            Str.toString(totalClaimed),
            " across ",
            Str.toString(epochCount),
            " epoch(s)."
        );
    }

    function vaultUISchema() external view returns (VaultUISchema memory schema) {
        // BUG-C4: denomination display scaling follows the actual quote
        // token (native quote = 18); a nonstandard quote without decimals()
        // falls back to raw units (0) instead of a wrong 18.
        uint8 quoteDecimals = 18;
        if (quoteToken != address(0)) {
            (bool ok, uint256 d) = _staticUint(
                quoteToken, abi.encodeWithSelector(IERC20.decimals.selector), 50_000);
            quoteDecimals = ok && d <= 255 ? uint8(d) : 0;
        }
        schema.vaultType = "VeilVault";
        // DEEP4 F2/F4 disclosure in-schema: openEpoch is operator-only
        // (Guardian cannot openEpoch -- deliberate deviation from the
        // Flap checklist "every permissioned function must also accept
        // the Guardian"; the guardian vetoes/emergency-closes/rotates
        // instead, so one compromised key cannot both publish and
        // approve an epoch), and the stealth recipient is a fresh
        // one-time address, not ERC-5564 (no meta-address/announcer;
        // the operator knows the ephemeral-to-holder mapping).
        schema.description =
            "Uniform-denomination privacy reward epochs (Merkle + ephemeral signature). Pseudonymous, not anonymous/ZK, not ERC-5564 (operator knows mapping). Guardian cannot openEpoch (checklist deviation; veto/close/rotate only).";
        // DEEP4 F1: list every user/keeper-facing method (all write
        // methods plus the views a claimant/keeper needs). Pure state
        // getters/constants are ABI reads, not UI panel methods --
        // listing all 51 external/public entry points pushed the
        // implementation past the EIP-170 24,576-byte limit (30,752
        // bytes, factory creation reverts on chain 97), so the schema
        // covers the 25 panel methods and the component/App read the
        // remaining getters via VaultABI.
        schema.methods = new VaultMethodSchema[](25);
        VaultMethodSchema memory m;
        m.name = "claim"; m.description = "Claim denomination to stealth recipient.";
        m.inputs = new FieldDescriptor[](5);
        m.inputs[0] = FieldDescriptor("epochId", "uint256", "Epoch id", 0);
        m.inputs[1] = FieldDescriptor("ephemeral", "address", "One-time eligibility key", 0);
        m.inputs[2] = FieldDescriptor("stealthRecipient", "address", "Fresh stealth recipient", 0);
        m.inputs[3] = FieldDescriptor("proof", "bytes32[]", "Merkle proof", 0);
        m.inputs[4] = FieldDescriptor("signature", "bytes", "EIP-712 Claim signature (VeilVault/1)", 0);
        // claim pays out of the vault; it pulls nothing from the caller, so
        // approvals is truthfully empty (likewise every method below: none
        // of the 25 performs a transferFrom). Void methods keep empty
        // outputs; methods with return values declare them.
        m.outputs = new FieldDescriptor[](0); m.approvals = new ApproveAction[](0); m.isWriteMethod = true;
        schema.methods[0] = m;
        m = _simple("openEpoch", "Operator: publish root+dataHash, fix denomination.", true, 4);
        m.inputs[0] = FieldDescriptor("root", "bytes32", "Merkle root", 0);
        m.inputs[1] = FieldDescriptor("dataHash", "bytes32", "Published leaf list hash", 0);
        m.inputs[2] = FieldDescriptor("denomination", "uint256", "{1,2,5}x10^k, min 0.001, leaves 16..65536; transfer fee borne by recipient; issuer pause does not extend window", quoteDecimals);
        m.inputs[3] = FieldDescriptor("leafCount", "uint256", "Eligible leaves (>=16)", 0);
        m.outputs = new FieldDescriptor[](1);
        m.outputs[0] = FieldDescriptor("epochId", "uint256", "New epoch id", 0);
        schema.methods[1] = m;
        m = _simple("vetoEpoch", "Guardian veto (challenge period).", true, 1);
        m.inputs[0] = FieldDescriptor("epochId", "uint256", "Epoch id", 0);
        schema.methods[2] = m;
        m = _simple("closeEpoch", "Return unclaimed reserve after deadline.", true, 1);
        m.inputs[0] = FieldDescriptor("epochId", "uint256", "Epoch id", 0);
        schema.methods[3] = m;
        m = _simple("sync", "Recognise arrived revenue.", true, 0);
        m.outputs = new FieldDescriptor[](1);
        m.outputs[0] = FieldDescriptor("delta", "uint256", "New revenue", quoteDecimals);
        schema.methods[4] = m;
        m = _simple("claimDigest", "EIP-712 digest to sign (VeilVault/1).", false, 2);
        m.inputs[0] = FieldDescriptor("epochId", "uint256", "Epoch id", 0);
        m.inputs[1] = FieldDescriptor("stealthRecipient", "address", "Stealth recipient", 0);
        m.outputs = new FieldDescriptor[](1);
        m.outputs[0] = FieldDescriptor("digest", "bytes32", "Digest", 0);
        schema.methods[5] = m;
        m = _simple("nullifierOf", "Nullifier for ephemeral.", false, 2);
        m.inputs[0] = FieldDescriptor("epochId", "uint256", "Epoch id", 0);
        m.inputs[1] = FieldDescriptor("ephemeral", "address", "Ephemeral key", 0);
        m.outputs = new FieldDescriptor[](1);
        m.outputs[0] = FieldDescriptor("nullifier", "bytes32", "Nullifier", 0);
        schema.methods[6] = m;
        m = _simple("unallocated", "Unreserved revenue.", false, 0);
        m.outputs = new FieldDescriptor[](1);
        m.outputs[0] = FieldDescriptor("unallocated", "uint256", "Unallocated", quoteDecimals);
        schema.methods[7] = m;
        m = _simple("rotateOperator", "Guardian: rotate operator.", true, 1);
        m.inputs[0] = FieldDescriptor("newOperator", "address", "New operator", 0);
        schema.methods[8] = m;
        m = _simple("rotateGuardian", "Guardian: propose rotation.", true, 1);
        m.inputs[0] = FieldDescriptor("newGuardian", "address", "New guardian", 0);
        schema.methods[9] = m;
        schema.methods[10] = _simple("acceptGuardian", "Pending guardian: accept (7-day expiry).", true, 0);
        m = _simple("emergencyCloseEpoch", "Guardian: emergency-close epoch.", true, 1);
        m.inputs[0] = FieldDescriptor("epochId", "uint256", "Epoch id", 0);
        schema.methods[11] = m;
        schema.methods[12] = _simple("cancelGuardianRotation", "Guardian: cancel rotation.", true, 0);
        m = _simple("leafOf", "Merkle leaf for ephemeral.", false, 2);
        m.inputs[0] = FieldDescriptor("epochId", "uint256", "Epoch id", 0);
        m.inputs[1] = FieldDescriptor("ephemeral", "address", "One-time eligibility key", 0);
        m.outputs = new FieldDescriptor[](1);
        m.outputs[0] = FieldDescriptor("leaf", "bytes32", "Leaf hash", 0);
        schema.methods[13] = m;
        schema.methods[14] = _view("domainSeparator", "EIP-712 domain separator.", "domainSeparator", "bytes32", 0);
        schema.methods[15] = _view("chainNow", "Chain timestamp anchor.", "timestamp", "uint256", 0);
        schema.methods[16] = _view("description", "Fee/recipients/roles/totals.", "description", "string", 0);
        m = _simple("isStandardDenomination", "Is standard tier?", false, 1);
        m.inputs[0] = FieldDescriptor("denomination", "uint256", "Denomination", quoteDecimals);
        m.outputs = new FieldDescriptor[](1);
        m.outputs[0] = FieldDescriptor("standard", "bool", "Is standard", 0);
        schema.methods[17] = m;
        schema.methods[18] = _view("minDenomination", "Minimum denomination.", "minDenomination", "uint256", quoteDecimals);
        m = _simple("epochs", "Epoch record by id.", false, 1);
        m.inputs[0] = FieldDescriptor("epochId", "uint256", "Epoch id", 0);
        m.outputs = new FieldDescriptor[](8);
        m.outputs[0] = FieldDescriptor("root", "bytes32", "Root", 0);
        m.outputs[1] = FieldDescriptor("dataHash", "bytes32", "Leaf list hash", 0);
        m.outputs[2] = FieldDescriptor("denomination", "uint256", "Denomination", quoteDecimals);
        m.outputs[3] = FieldDescriptor("leafCount", "uint256", "Leaves", 0);
        m.outputs[4] = FieldDescriptor("claimedCount", "uint256", "Claimed", 0);
        m.outputs[5] = FieldDescriptor("claimStart", "uint256", "Claim start", 0);
        m.outputs[6] = FieldDescriptor("deadline", "uint256", "Deadline", 0);
        m.outputs[7] = FieldDescriptor("closed", "bool", "Closed", 0);
        schema.methods[19] = m;
        schema.methods[20] = _view("operator", "Epoch operator (knows mapping).", "operator", "address", 0);
        schema.methods[21] = _view("guardian", "Guardian (veto/close/rotate).", "guardian", "address", 0);
        schema.methods[22] = _view("epochCount", "Epochs opened.", "epochCount", "uint256", 0);
        schema.methods[23] = _view("accounted", "Recognised revenue.", "accounted", "uint256", quoteDecimals);
        schema.methods[24] = _view("totalClaimed", "Total claimed.", "totalClaimed", "uint256", quoteDecimals);
    }

    function _view(string memory name, string memory desc, string memory outName, string memory outType, uint8 decimals)
        internal pure returns (VaultMethodSchema memory m)
    {
        m = _simple(name, desc, false, 0);
        m.outputs = new FieldDescriptor[](1);
        m.outputs[0] = FieldDescriptor(outName, outType, desc, decimals);
    }


    function _simple(string memory name, string memory desc, bool write, uint256 nInputs)
        internal pure returns (VaultMethodSchema memory m)
    {
        m.name = name;
        m.description = desc;
        m.inputs = new FieldDescriptor[](nInputs);
        m.outputs = new FieldDescriptor[](0);
        m.approvals = new ApproveAction[](0);
        m.isWriteMethod = write;
    }
}

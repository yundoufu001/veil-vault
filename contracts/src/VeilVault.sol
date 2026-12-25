// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {VaultUISchema, VaultMethodSchema, FieldDescriptor, ApproveAction, Str, IERC20} from "./FlapTypes.sol";

/// @title VeilVault
/// @notice Privacy-preserving rewards vault for a Flap Pool Launch tax token.
///
///         Tax revenue (native BNB) accrues to this vault through the launch's VAULT
///         fee slot. The operator periodically opens an *epoch*: it publishes a Merkle
///         root over one-time eligibility keys ("ephemeral" addresses that eligible
///         holders generated off-chain and handed to the snapshot builder through a
///         private channel, shuffled) and fixes a uniform denomination. Every leaf
///         may claim exactly one denomination, exactly once, to a fresh stealth
///         recipient address, authorised by a signature from the ephemeral key.
///
///         What an on-chain observer sees: an epoch root, a set of uniform claims to
///         fresh addresses. What they do not see from this contract: which holder a
///         claim belongs to, or any amount differences between claimants (there are
///         none). Honest limits: the snapshot builder knows the leaf set it built;
///         the claim transaction itself is public; unlinkability of the stealth
///         address also depends on the claimant funding its gas without linking it
///         to their main wallet (relayer / fresh funding). This is not a ZK system
///         and does not claim to be one.
///
///         Accounting is balance-delta based: revenue is recognised by comparing the
///         live balance against `accounted`, never by trusting msg.value, so both
///         native transfers and zero-value pings are handled. Every outflow lowers
///         `accounted` by the same amount, keeping
///         `balance == accounted == unallocated + sum(open epoch reserves) + dust`
///         as the conservation invariant (dust only from rounding-free integer ops:
///         in practice zero; force-sent BNB is swept into `unallocated` by sync()).
contract VeilVault {
    address public immutable taxToken;
    /// @notice Quote currency revenue arrives in; address(0) = native BNB.
    address public immutable quoteToken;
    address public immutable launcher;
    address public immutable operator;
    address public immutable guardian;
    uint256 public immutable claimWindow;

    /// @notice Balance already recognised by the accounting below.
    uint256 public accounted;
    /// @notice Recognised revenue not reserved for any epoch.
    uint256 public unallocated;
    /// @notice Total paid out to claimants, all epochs.
    uint256 public totalClaimed;
    /// @notice Reserve shortfall after quote shrinkage beyond unallocated:
    ///         accounted == unallocated + open reserves - reserveShortfall.
    uint256 public reserveShortfall;
    uint256 public epochCount;

    struct Epoch {
        bytes32 root;
        uint256 denomination;
        uint256 leafCount;
        uint256 claimedCount;
        uint256 deadline;
        bool closed;
    }

    mapping(uint256 epochId => Epoch) public epochs;
    mapping(bytes32 nullifier => bool used) public nullifierUsed;

    bool private _locked;

    event RevenueSynced(uint256 delta, uint256 unallocated);
    event EpochOpened(
        uint256 indexed epochId, bytes32 root, uint256 denomination, uint256 leafCount, uint256 deadline
    );
    event EpochClosed(uint256 indexed epochId, uint256 returnedToUnallocated);
    /// @notice Deliberately carries no leaf/ephemeral identifier: only the epoch and
    ///         the stealth recipient (already public as the transfer target).
    event Claimed(uint256 indexed epochId, address indexed stealthRecipient, uint256 denomination);

    error NotOperator();
    error ZeroAddress();
    error InvalidEpochParams();
    error InsufficientUnallocated(uint256 need, uint256 have);
    error EpochNotOpen(uint256 epochId);
    error EpochStillOpen(uint256 epochId);
    error EpochExhausted(uint256 epochId);
    error NullifierUsed();
    error InvalidProof();
    error InvalidSignature();
    error TransferFailed();
    error Reentrant();

    modifier nonReentrant() {
        if (_locked) revert Reentrant();
        _locked = true;
        _;
        _locked = false;
    }

    constructor(address taxToken_, address quoteToken_, address launcher_, address operator_, address guardian_, uint256 claimWindow_) {
        if (taxToken_ == address(0) || launcher_ == address(0) || operator_ == address(0) || guardian_ == address(0)) revert ZeroAddress();
        if (claimWindow_ == 0) revert InvalidEpochParams();
        taxToken = taxToken_;
        quoteToken = quoteToken_;
        launcher = launcher_;
        operator = operator_;
        guardian = guardian_;
        claimWindow = claimWindow_;
    }

    /// @notice Tax revenue lands here. Keep it light and non-reverting; recognition
    ///         happens lazily in sync()/openEpoch()/claim() via balance delta.
    receive() external payable {}

    /// @notice Recognise any revenue that arrived since the last sync.
    function _quoteBalance() internal view returns (uint256) {
        return quoteToken == address(0) ? address(this).balance : IERC20(quoteToken).balanceOf(address(this));
    }

    function sync() public nonReentrant returns (uint256 delta) { return _sync(); }

    function _sync() internal returns (uint256 delta) {
        uint256 bal = _quoteBalance();
        if (bal > accounted) {
            delta = bal - accounted;
            accounted = bal;
            unallocated += delta;
            emit RevenueSynced(delta, unallocated);
        } else if (bal < accounted) {
            // Deflationary/rebasing quote shrank under us: write the shortfall
            // off unallocated first so openEpoch never reserves phantom funds.
            uint256 shortfall = accounted - bal;
            accounted = bal;
            if (shortfall >= unallocated) {
                reserveShortfall += shortfall - unallocated;
                unallocated = 0;
            } else {
                unallocated -= shortfall;
            }
            emit RevenueSynced(0, unallocated);
        }
    }

    /// @notice Open an epoch over `root` (leaves = keccak256(abi.encode(ephemeral))).
    ///         Reserves denomination * leafCount from unallocated revenue.
    function openEpoch(bytes32 root, uint256 denomination, uint256 leafCount)
        external
        nonReentrant
        returns (uint256 epochId)
    {
        if (msg.sender != operator && msg.sender != guardian) revert NotOperator();
        if (root == bytes32(0) || denomination == 0 || leafCount == 0) revert InvalidEpochParams();
        _sync();
        uint256 budget = denomination * leafCount;
        if (budget > unallocated) revert InsufficientUnallocated(budget, unallocated);
        unallocated -= budget;
        epochId = ++epochCount;
        uint256 deadline = block.timestamp + claimWindow;
        epochs[epochId] = Epoch({
            root: root,
            denomination: denomination,
            leafCount: leafCount,
            claimedCount: 0,
            deadline: deadline,
            closed: false
        });
        emit EpochOpened(epochId, root, denomination, leafCount, deadline);
    }

    /// @notice After the deadline, return the unclaimed reserve to unallocated.
    function closeEpoch(uint256 epochId) external nonReentrant {
        Epoch storage e = epochs[epochId];
        if (e.root == bytes32(0) || e.closed) revert EpochNotOpen(epochId);
        if (block.timestamp <= e.deadline) revert EpochStillOpen(epochId);
        e.closed = true;
        uint256 returned = e.denomination * (e.leafCount - e.claimedCount);
        uint256 absorbed = returned < reserveShortfall ? returned : reserveShortfall;
        reserveShortfall -= absorbed;
        returned -= absorbed;
        unallocated += returned;
        emit EpochClosed(epochId, returned);
    }

    /// @notice The message an ephemeral key signs to authorise a claim. Binding the
    ///         stealth recipient stops front-runners redirecting the payout; binding
    ///         chain + vault + epoch stops cross-context replay.
    function claimDigest(uint256 epochId, address stealthRecipient) public view returns (bytes32) {
        bytes32 inner = keccak256(abi.encode(address(this), block.chainid, epochId, stealthRecipient));
        return keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", inner));
    }

    function nullifierOf(uint256 epochId, address ephemeral) public view returns (bytes32) {
        return keccak256(abi.encode(address(this), epochId, ephemeral));
    }

    function leafOf(address ephemeral) public pure returns (bytes32) {
        return keccak256(abi.encode(ephemeral));
    }

    /// @notice Claim one uniform denomination to `stealthRecipient`.
    /// @param ephemeral One-time eligibility key whose leaf is in the epoch root.
    /// @param proof Merkle siblings, bottom-up, sorted-pair hashing.
    /// @param signature 65-byte signature by `ephemeral` over claimDigest(epochId, stealthRecipient).
    ///        Anyone may relay this call; the payout can only go to the signed recipient.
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
        if (e.claimedCount >= e.leafCount) revert EpochExhausted(epochId);
        _sync();

        bytes32 nullifier = nullifierOf(epochId, ephemeral);
        if (nullifierUsed[nullifier]) revert NullifierUsed();
        if (!_verifyProof(e.root, leafOf(ephemeral), proof)) revert InvalidProof();
        if (_recover(claimDigest(epochId, stealthRecipient), signature) != ephemeral) revert InvalidSignature();

        if (_quoteBalance() < e.denomination) revert InsufficientUnallocated(e.denomination, _quoteBalance());
        nullifierUsed[nullifier] = true;
        e.claimedCount += 1;
        totalClaimed += e.denomination;
        accounted -= e.denomination;

        bool ok;
        if (quoteToken == address(0)) {
            (ok,) = stealthRecipient.call{value: e.denomination}("");
        } else {
            (bool callOk, bytes memory ret) =
                quoteToken.call(abi.encodeWithSelector(IERC20.transfer.selector, stealthRecipient, e.denomination));
            ok = callOk && (ret.length == 0 || abi.decode(ret, (bool)));
        }
        if (!ok) revert TransferFailed();
        emit Claimed(epochId, stealthRecipient, e.denomination);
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
        // Reject malleable high-s signatures.
        if (uint256(s) > 0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0) return address(0);
        return ecrecover(digest, v, r, s);
    }

    /// @notice Flap vault surface: dynamic status + full fee/recipient disclosure.
    function description() external view returns (string memory) {
        return string.concat(
            "VeilVault: 100% of this vault's tax revenue (quote token) funds uniform-denomination privacy reward epochs; ",
            "no fee and no commission; the only recipients are eligible holders claiming one denomination per epoch ",
            "to a fresh stealth address (Merkle eligibility + nullifier, operator ",
            Str.toHex(operator),
            " publishes epoch roots). Revenue recognised: ",
            Str.toString(accounted),
            " wei; unallocated: ",
            Str.toString(unallocated),
            " wei; claimed so far: ",
            Str.toString(totalClaimed),
            " wei across ",
            Str.toString(epochCount),
            " epoch(s)."
        );
    }

    function vaultUISchema() external pure returns (VaultUISchema memory schema) {
        schema.vaultType = "VeilVault";
        schema.description =
            "Privacy reward epochs: claim a uniform denomination to a fresh stealth address with a Merkle proof and an ephemeral-key signature.";
        schema.methods = new VaultMethodSchema[](4);

        VaultMethodSchema memory m0;
        m0.name = "claim";
        m0.description = "Claim one epoch denomination to a stealth recipient (relayer-friendly).";
        m0.inputs = new FieldDescriptor[](5);
        m0.inputs[0] = FieldDescriptor("epochId", "uint256", "Epoch id", 0);
        m0.inputs[1] = FieldDescriptor("ephemeral", "address", "One-time eligibility key address", 0);
        m0.inputs[2] = FieldDescriptor("stealthRecipient", "address", "Fresh stealth recipient", 0);
        m0.inputs[3] = FieldDescriptor("proof", "bytes", "Merkle proof (bytes32[])", 0);
        m0.inputs[4] = FieldDescriptor("signature", "bytes", "Ephemeral-key signature over claimDigest", 0);
        m0.outputs = new FieldDescriptor[](0);
        m0.approvals = new ApproveAction[](0);
        m0.isWriteMethod = true;
        schema.methods[0] = m0;

        VaultMethodSchema memory m1;
        m1.name = "openEpoch";
        m1.description = "Operator: publish an eligibility Merkle root and fix the uniform denomination.";
        m1.inputs = new FieldDescriptor[](3);
        m1.inputs[0] = FieldDescriptor("root", "bytes32", "Merkle root over ephemeral keys", 0);
        m1.inputs[1] = FieldDescriptor("denomination", "uint256", "Uniform claim amount (wei)", 18);
        m1.inputs[2] = FieldDescriptor("leafCount", "uint256", "Number of eligible leaves", 0);
        m1.outputs = new FieldDescriptor[](0);
        m1.approvals = new ApproveAction[](0);
        m1.isWriteMethod = true;
        schema.methods[1] = m1;

        VaultMethodSchema memory m2;
        m2.name = "unallocated";
        m2.description = "Recognised revenue not reserved for an epoch (wei).";
        m2.inputs = new FieldDescriptor[](0);
        m2.outputs = new FieldDescriptor[](1);
        m2.outputs[0] = FieldDescriptor("unallocated", "uint256", "Wei", 18);
        m2.approvals = new ApproveAction[](0);
        schema.methods[2] = m2;

        VaultMethodSchema memory m3;
        m3.name = "totalClaimed";
        m3.description = "Total paid to claimants across all epochs (wei).";
        m3.inputs = new FieldDescriptor[](0);
        m3.outputs = new FieldDescriptor[](1);
        m3.outputs[0] = FieldDescriptor("totalClaimed", "uint256", "Wei", 18);
        m3.approvals = new ApproveAction[](0);
        schema.methods[3] = m3;
    }
}

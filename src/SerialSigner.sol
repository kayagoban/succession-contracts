// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
  ============================================================================
  SERIAL SIGNER — the message-key protocol, abstract

  The signature half of the two-protocol family: message keys that die
  by block. The base wallet (SerialWallet/SuccessionWallet) stays pure —
  this surface lives beside it, never inside it (the 1271-wiring OOG
  incident is the receipt).

  Abstract by design: this contract has data (schedule, inscribed root)
  and knowledge (window math, digest binding, inclusion proof) but NO
  authority — it has no concept of who inscribes, folds, or wields
  anything. It cannot be deployed alone; an inheriting contract is
  responsible for contributing the authority (in this family: the succession signer)
  and the birth wiring.

  The schedule: at birth one MMR root is inscribed, committing to
  the merkle-leaf hash of every message key the wallet will ever have.
  Leaf i is the key for schedule window i, where window index i =
  (height - birthHeight) / validityWindow — each key's signature stays
  valid for validityWindow blocks, then dies.
  Windows, not instants: the dapp owns the whole clock (it names
  the height, judges it, bears the window). validityWindow keeps the window wide
  enough for a human to confirm on a device. Non-normative: the window
  (in wall-clock time) should exceed the device's sign-to-verify latency;
  ≈50 seconds is the durable wall-clock target — ≈4 was the mainnet-12s
  reading of it, and the block-equivalent shifts with block cadence.

  Verification is view-only and writes nothing, ever:

    index   = (block.number - birthHeight) / validityWindow   (the window asked for)
    node    = MMR.hashLeaf(nodeIndexOfWindow, keccak(serialKey))
    valid   = MMR.inclusionProof(node, root...) over the inscribed root

  The height travels inside the signed digest, so a blob stolen from
  block N cannot be replayed at block N+k (replay dead by physics).

  Root renewal rides grafting: rollUp(oldRoot, ..., newKeys) — the new
  tree of further-off keys is grafted onto the old one; the previous root
  is overwritten, not replaced. Updates are piggybacked inside transact()
  by the heir's wallet; the plugin throttles (>1 year of authorization
  left = don't bother mining).

  Identity-not-authority: these signatures attest identity only. Spending
  authority lives exclusively in transact() under the succession schedule.
  ============================================================================
*/

import {ECDSA} from "openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
import {MMR} from "solidity-mmr/MMR.sol";

abstract contract SerialSigner {
    using MMR for MMR.Tree;

    // ------------------------------------------------------------------
    // Storage — written once at deployment except the root (grafting)
    // ------------------------------------------------------------------

    /// @notice Chain height the schedule is anchored to: window 0 starts here.
    uint64 public immutable birthHeight;
    /// @notice Signature validity span: how many blocks one schedule
    ///         key's signature remains usable, counted from its window's
    ///         opening height. A longer window relaxes dapp timing pressure.
    ///         Announced parameter, no blessed value.
    uint64 public immutable validityWindow;
    /// @notice The break-glass ceiling: how many blocks ahead of the
    ///         current block a signed message may name its height.
    ///         Read by the verifier at every verification, so a change
    ///         applies to every blob presented afterward. Set at
    ///         deployment by the constructor; changeable only through
    ///         setMaxHeightAhead, whose authority check the inheriting
    ///         wallet supplies (SerialSigner contributes knowledge,
    ///         never authority). 0 is legal and strictest: only heights
    ///         at or behind the current block verify.
    uint64 public maxHeightAhead;
    /// @notice The inscribed MMR root: commits to every message key address.
    bytes32 public serialRoot;
    /// @notice Leaf-count of the tree the inscribed root commits to.
    ///         Proofs are width-coupled (width rides the blob and
    ///         self-checks via width-in-root), and the next off-chain
    ///         graft needs the current width as its input — so the
    ///         width lives beside the root, updated with it.
    uint256 public scheduleWidth;

    error ZeroValidityWindow();
    error BadBlobFormat();

    /// @notice The break-glass: lower (or raise) the ceiling on how far
    ///         ahead of the current block a message may name its height.
    ///         Declared here, implemented by the inheriting wallet: the
    ///         authority check is the spender's door, which SerialSigner
    ///         does not own. Single value, single act — the whole change.
    function setMaxHeightAhead(uint64 newMax) external virtual;

    constructor(
        uint64 birthHeight_, // chain height the schedule is anchored to
        uint64 validityWindow_, // blocks a signature stays valid — the
                               // window in wall-clock time should
                               // exceed sign-to-verify latency; ≈50s is
                               // the durable target, ≈4 blocks its 12s-
                               // cadence reading (both non-normative)
        bytes32 serialRoot_,  // MMR root over hashLeaf(nodeOf(window i), keccak(key_i))
        uint64 maxHeightAhead_ // break-glass default: how far ahead of
                               // the current block a message may name
                               // its height (blocks). Chosen at
                               // deployment; changeable by the owner.
    ) {
        if (validityWindow_ == 0) revert ZeroValidityWindow();
        birthHeight = birthHeight_;
        validityWindow = validityWindow_;
        serialRoot = serialRoot_;
        maxHeightAhead = maxHeightAhead_;
    }

    // ------------------------------------------------------------------
    // Window arithmetic
    // ------------------------------------------------------------------

    /// @notice Which schedule window covers a given chain height (pure
    ///         math, no clock).
    /// @dev uint64 division truncates — whole windows only, and truncation
    ///      is exactly the window semantics (window i owns
    ///      [start, start+validityWindow)).
    function windowOf(uint64 height) public view returns (uint64) {
        return (height - birthHeight) / validityWindow;
    }

    /// @notice First block height of window i (the window's open).
    function windowStart(uint64 window) public view returns (uint64) {
        return birthHeight + window * validityWindow;
    }

    // ------------------------------------------------------------------
    // Serial signature verification — view, zero writes
    // ------------------------------------------------------------------

    /// @dev Serial blob ABI-packed (canonical encoding; the malleability
    ///      surface): index (tree leaf position), the serial key address,
    ///      height the challenge named (bound inside the digest), the
    ///      signature, and the MMR proof (siblings + peaks).
    struct SerialBlob {
        uint64 height;         // the height the dapp's challenge named
        address serialKey;     // the leaf key that signed
        bytes signature;       // ECDSA (r,s,v) over digest below
        uint256 leafNode;      // tree node position of this window's leaf
        uint256 width;         // leaf-count of the tree the proof was built on
        bytes32[] siblings;    // MMR proof: siblings up the mountain
        bytes32[] peaks;       // MMR proof: peak bagging for the root
    }

    /// @notice Digest bound to the schedule: domain tag + height + message.
    /// @dev CONSENSUS-CRITICAL SPEC (normative ERC clause): implementations
    ///      in any language MUST construct the digest exactly as
    ///      keccak256(abi.encode(TAG, height, message)) where TAG is the
    ///      32-byte right-padded ASCII of "SerialSigner". abi.encode (not
    ///      packed) is the recipe because all three fields are fixed-size:
    ///      every field occupies exactly one 32-byte slot, so the encoding
    ///      is injective by construction — two different (height, message)
    ///      pairs can never produce the same bytes, and the argument is
    ///      provable from the field types alone, with no padding rules to
    ///      reason about. Device firmware and this verifier agree
    ///      bit-for-bit; there is no second chance after adoption.
    function serialDigest(uint64 height, bytes32 message) public pure returns (bytes32) {
        return keccak256(abi.encode("SerialSigner", height, message));
    }

    /**
     * @notice Verify a message signature against the block-clock schedule.
     * Revert-on-invalid (mirrors the library's contract); view; zero writes.
     * The signature is over serialDigest(blob.height, message); the
     * window derived from blob.height is checked against the CURRENT
     * window at execution.
     */
    function isValidSerialSignature(
        bytes32 message,
        SerialBlob calldata blob
    ) public view returns (bool) {
        uint64 now_ = uint64(block.number);
        if (windowOf(blob.height) != windowOf(now_)) revert BadBlobFormat(); // window mismatch

        // The break-glass ceiling: the named height may not sit further
        // than maxHeightAhead blocks ahead of the current block. Read at
        // verification time, so a change binds every blob presented after.
        if (blob.height > now_ + maxHeightAhead) revert BadBlobFormat();

        // ecrecover on the bound digest — the height is inside the signature
        bytes32 digest = serialDigest(blob.height, message);
        if (ECDSA.recover(digest, blob.signature) != blob.serialKey) {
            revert BadBlobFormat();
        }

        // The leaf must be THIS window's leaf, not merely a leaf of the
        // tree. Membership alone admits any schedule key — including a
        // long-expired window's key whose private half was recovered from
        // a harvested signature — letting it sign fresh digests at the
        // current height forever. The window binding is what makes a
        // recovered key's life end with its window: the leaf index for
        // window i is getLeafIndex(i + 1) (the library's leaf ordinals
        // are 1-BASED: ordinal n lives at node getLeafIndex(n)).
        if (blob.leafNode != MMR.getLeafIndex(windowOf(blob.height) + 1)) {
            revert BadBlobFormat();
        }

        // Merkle membership. The library's contract: the root is derivable
        // purely from (width, peaks); the proof climbs the leaf to its
        // mountain's peak and bag to that same root. No stored state read.
        // The width lives in the blob (the prover knows the tree it proved
        // against; the contract only knows the root — width-in-root makes
        // this self-checking: peakBagging mixes size into the root).
        return MMR.inclusionProof(
            serialRoot,
            blob.width,
            blob.leafNode,
            abi.encode(blob.serialKey),
            blob.peaks,
            blob.siblings
        );
    }

}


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
  and the deployment wiring.

  The schedule: at deployment one VANILLA MERKLE root is inscribed,
  committing to the double-keccak leaf hash of every message key the
  wallet will ever have. Leaf i is the key for schedule window i, where
  window index i = (height - deployHeight) / validityWindow — each key's
  signature stays valid for validityWindow blocks, then dies.
  Windows, not instants: the dapp owns the whole clock (it names
  the height, judges it, bears the window). validityWindow keeps the window wide
  enough for a human to confirm on a device. Non-normative: the window
  (in wall-clock time) should exceed the device's sign-to-verify latency;
  ≈50 seconds is the durable wall-clock target — ≈4 was the mainnet-12s
  reading of it, and the block-equivalent shifts with block cadence.

  THE VANILLA TREE (the MMR is retired, Dec 28 2026):
    leaf hash   = keccak256( keccak256( abi.encode(["address"], [addr]) ) )
                  (the OZ StandardMerkleTree standardLeafHash — a DOUBLE keccak)
    branch hash = keccak256( concat( sorted(a, b) ) )
                  (the OZ standardNodeHash — the pair is ordered by value)
    root        = the single top hash of the fixed-order level fold
  A schedule's width is a POWER OF TWO (ruling 1); its root is one value
  (no peaks). The blob's leaf index is 0-BASED (ruling 2): window ordinal
  w (1-based) is leafIndex w-1.

  Verification is view-only and writes nothing, ever:

    index   = (block.number - deployHeight) / validityWindow   (the window asked for)
    leaf    = keccak256(keccak256(abi.encode(serialKey)))
    valid   = MerkleProof.verify(siblings, serialRoot, leaf)
              AND blob.leafIndex == windowOf(blob.height) - 1
              AND blob.leafIndex < width   (width rides the blob, self-checked
              by the root)

  The height travels inside the signed digest, so a blob stolen from
  block N cannot be replayed at block N+k (replay dead by physics).

  Root renewal rides grafting: transactWithGraftedRoot installs the new
  root (a freshly mined schedule, re-mined whole — there is no incremental
  path, ruling 4; a longer schedule is replaced, never extended).

  Identity-not-authority: these signatures attest identity only. Spending
  authority lives exclusively in transact() under the succession schedule.
  ============================================================================
*/

import {ECDSA} from "openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
import {MerkleProof} from "openzeppelin-contracts/contracts/utils/cryptography/MerkleProof.sol";

abstract contract SerialSigner {
    // ------------------------------------------------------------------
    // Storage — written once at deployment except the root (grafting)
    // ------------------------------------------------------------------

    /// @notice Chain height the schedule is anchored to: window 0 starts here.
    uint64 public immutable deployHeight;
    /// @notice Signature validity span: how many blocks one schedule
    ///         key's signature remains usable, counted from its window's
    ///         opening height. A longer window relaxes dapp timing pressure.
    ///         Announced parameter, no blessed value.
    uint64 public immutable validityWindow;
    /// @notice The message-height ceiling: how many blocks ahead of the
    ///         current block a signed message may name its height.
    ///         Read by the verifier at every verification, so a change
    ///         applies to every blob presented afterward. Set at
    ///         deployment by the constructor; changeable only through
    ///         setMaxHeightAhead, whose authority check the inheriting
    ///         wallet supplies (SerialSigner contributes knowledge,
    ///         never authority). 0 is legal and strictest: only heights
    ///         at or behind the current block verify.
    uint64 public maxHeightAhead;
    /// @notice The inscribed vanilla Merkle root: commits to every message
    ///         key address (the double-keccak leaf hash).
    bytes32 public serialRoot;
    /// @notice Leaf-count of the tree the inscribed root commits to.
    ///         A power of two (ruling 1). Rides the blob, and the proof is
    ///         checked against the root, so the width is self-checking.
    uint256 public scheduleWidth;

    error ZeroValidityWindow();
    error BadBlobFormat();

    /// @notice Raise or lower the ceiling on how far
    ///         ahead of the current block a message may name its height.
    ///         Declared here, implemented by the inheriting wallet: the
    ///         authority check is the spender's door, which SerialSigner
    ///         does not own. Single value, single act — the whole change.
    function setMaxHeightAhead(uint64 newMax) external virtual;

    constructor(
        uint64 deployHeight_, // chain height the schedule is anchored to
        uint64 validityWindow_, // blocks a signature stays valid — the
                               // window in wall-clock time should
                               // exceed sign-to-verify latency; ≈50s is
                               // the durable target, ≈4 blocks its 12s-
                               // cadence reading (both non-normative)
        bytes32 serialRoot_,  // vanilla root over keccak256(keccak256(abi.encode(["address"],[key_i])))
        uint64 maxHeightAhead_ // initial ceiling: how far ahead of
                               // the current block a message may name
                               // its height (blocks). Chosen at
                               // deployment; changeable by the owner.
    ) {
        if (validityWindow_ == 0) revert ZeroValidityWindow();
        deployHeight = deployHeight_;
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
        return (height - deployHeight) / validityWindow;
    }

    /// @notice First block height of window i (the window's open).
    function windowStart(uint64 window) public view returns (uint64) {
        return deployHeight + window * validityWindow;
    }

    // ------------------------------------------------------------------
    // Serial signature verification — view, zero writes
    // ------------------------------------------------------------------

    /// @dev Serial blob ABI-packed (canonical encoding; the malleability
    ///      surface): the 0-BASED leaf index, the serial key address,
    ///      the height the challenge named (bound inside the digest), the
    ///      signature, and the vanilla Merkle proof (siblings).
    struct SerialBlob {
        uint64 height;         // the height the dapp's challenge named
        address serialKey;     // the leaf key that signed
        bytes signature;       // ECDSA (r,s,v) over digest below
        uint256 leafIndex;     // 0-based leaf index of this window's leaf
        uint256 width;         // leaf-count of the tree the proof was built on
        bytes32[] siblings;    // vanilla Merkle proof: bottom-up sibling hashes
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

    /// @dev The leaf hash: the OZ StandardMerkleTree standardLeafHash —
    ///      a DOUBLE keccak of the ABI-encoded address.
    function _leafHash(address serialKey) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(keccak256(abi.encode(serialKey))));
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

        // The ceiling: the named height may not sit further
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
        // recovered key's life end with its window.
        //
        // windowOf is 0-BASED (window 0 opens at deployHeight), and the
        // blob's leafIndex is 0-BASED too (ruling 2): the two numbers are
        // the same integer. window w ↔ leafIndex w.
        if (blob.leafIndex != uint256(windowOf(blob.height))) revert BadBlobFormat();

        // The width must be a power of two (ruling 1) and the index inside it.
        if (blob.width == 0 || (blob.width & (blob.width - 1)) != 0) revert BadBlobFormat();
        if (blob.leafIndex >= blob.width) revert BadBlobFormat();

        // Merkle membership: OZ MerkleProof.verify — the sorted-pair
        // commutative branch hash, the double-keccak leaf, the single root.
        // The sibling path's length must match the width: a proof over a
        // 2^n-leaf tree has exactly log2(width) siblings. (With the width
        // a confirmed power of two, that is the same statement as
        // siblings.length == log2(width).)
        uint256 height = 0;
        uint256 tmp = blob.width;
        while (tmp > 1) { tmp >>= 1; height++; }
        if (blob.siblings.length != height) revert BadBlobFormat();

        // Revert-on-invalid (the method's contract): a proof that does not
        // climb to the inscribed root rejects loudly.
        if (!MerkleProof.verify(blob.siblings, serialRoot, _leafHash(blob.serialKey))) {
            revert BadBlobFormat();
        }
        return true;
    }
}

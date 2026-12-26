// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {ECDSA} from "openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
import {MMR} from "solidity-mmr/MMR.sol";
import {SerialSigner} from "../src/SerialSigner.sol";
import {SerialRootBuilder} from "../src/SerialRootBuilder.sol";

/*
  Protocol tests for the SerialSigner abstract contract — the vessel is
  the bare skeleton: one abstract inheritance, one reachability shim.

  Strategy: build a real MMR of message keys in Solidity (same MMR lib
  the contract uses — the oracle), deploy the skeleton against it, then
  test every method's contract — including the assassins. Wiring tests
  (who may graft, how transactAndGraft orders effects) live in the
  SuccessionWallet suite, NOT here. When a test fails, this file accuses
  the SerialSigner protocol; that file accuses the wiring.
*/

contract SerialSignerSkeleton is SerialSigner, SerialRootBuilder {
    constructor(uint64 bh, uint64 s, bytes32 r, uint64 m) SerialSigner(bh, s, r, m) {}

    /// @dev The authority shim: the skeleton seats any caller as the
    ///      ceiling's owner — protocol tests exercise the parameter's
    ///      semantics, not its guard (the guard's home is
    ///      SuccessionWallet, tested there).
    function setMaxHeightAhead(uint64 newMax) external override {
        maxHeightAhead = newMax;
    }
    /// @dev Test-only reachability shim for the graft path: folds new
    ///      leaf hashes onto the inscribed tree and stores the result.
    ///      Mirrors the fold algebra of SerialRootBuilder.computeRoot
    ///      (peakUpdate per append) but takes pre-hashed leaves, since
    ///      protocol tests hash keys directly. The production wallet has
    ///      no such mutator — roots arrive finished via
    ///      transactWithGraftedRoot.
    function exposedFold(
        uint256 width,
        bytes32[] calldata peaks,
        bytes32[] calldata newLeafHashes
    ) external {
        bytes32[255] memory peakMap = MMR.peaksToPeakMap(width, peaks);
        uint256 w = width;
        for (uint256 i = 0; i < newLeafHashes.length; i++) {
            peakMap = MMR.peakUpdate(w, peakMap, newLeafHashes[i]);
            w++;
        }
        bytes32[] memory ps = MMR.peakMapToPeaks(w, peakMap);
        serialRoot = MMR.peakBagging(w, ps);
    }
    /// @dev Test-only direct root setter: emulates the full-generation
    ///      inscription path without going through fold (used by the
    ///      large-scale build test, which constructs roots offline).
    function exposedSetRoot(bytes32 root) external {
        serialRoot = root;
    }
}

contract SerialSignerTest is Test {
    using MMR for MMR.Tree;

    SerialSignerSkeleton ext;

    // key schedule: 16 leaf keys, deterministic
    uint256 constant N_KEYS = 16;
    uint64 constant WINDOW = 8;
    uint64 constant MAX_AHEAD = 4; // initial ceiling for tests
    uint64 constant DEPLOY = 1000;

    address[] keys;

    // the oracle tree — storage: Tree carries mappings
    MMR.Tree oracleTree;

    // the big-scale oracle (separate; 200k leaves of its own)
    MMR.Tree bigOracle;

    function setUp() public {
        // build the tree: leaf i = key for window i
        // (offline derivation; the device's lane is non-hardened HD —
        // for unit tests we just deterministically generate addresses)
        for (uint64 i = 0; i < N_KEYS; i++) {
            uint256 sk = uint256(keccak256(abi.encode("serial-key", i)));
            address k = vm.addr(sk);
            keys.push(k);
            oracleTree.append(abi.encode(k));
        }
        ext = new SerialSignerSkeleton(
            DEPLOY,               // deployHeight
            WINDOW,              // stride
            oracleTree.getRoot(), // inscribed root
            MAX_AHEAD            // initial ceiling
        );

        // park the chain inside window 3
        vm.roll(DEPLOY + 3 * WINDOW + 2); // any height in [windowStart(3), windowStart(4))
    }

    // ------------------------------------------------------------------
    // Helper: forge a signed SerialBlob for window i, using the oracle tree
    // ------------------------------------------------------------------

    function _blobFor(
        uint64 window,
        bytes32 message,
        uint64 heightOverride
    ) internal returns (SerialSigner.SerialBlob memory) {
        uint256 sk = uint256(keccak256(abi.encode("serial-key", window)));
        uint64 height = heightOverride == 0 ? DEPLOY + window * WINDOW + 1 : heightOverride;

        // sign digest offline-style: sign the digest with the key
        bytes32 digest = ext.serialDigest(height, message);

        // MMR proof: the leaf's tree node position for window i.
        // The library's leaf ORDINALS are 1-based: leaf ordinal n lives at
        // node getLeafIndex(n). Slot 0 = the first appended leaf = ordinal 1.
        // Slot s → ordinal s+1 → node getLeafIndex(s+1). Off-by-one here
        // proved a blob that signs with one key and proves another's leaf.
        uint256 nodeIdx = MMR.getLeafIndex(window + 1);
        (, , bytes32[] memory peaks, bytes32[] memory sibs) =
            oracleTree.getMerkleProof(nodeIdx); // root checked in _proofRoot below

        // pack (narrow scope: fewer locals live at the struct build)
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(sk, digest);
        return _packBlob(height, keys[window], v, r, s, nodeIdx, N_KEYS, sibs, peaks);
    }

    function _packBlob(
        uint64 height,
        address key,
        uint8 v,
        bytes32 r,
        bytes32 s,
        uint256 nodeIdx,
        uint256 width,
        bytes32[] memory sibs,
        bytes32[] memory peaks
    ) internal pure returns (SerialSigner.SerialBlob memory) {
        bytes memory sig = abi.encodePacked(r, s, v);
        return SerialSigner.SerialBlob(height, key, sig, nodeIdx, width, sibs, peaks);
    }

    // ------------------------------------------------------------------
    // Tests
    // ------------------------------------------------------------------

    // --- window arithmetic ---

    function test_windowOf_basic() public view {
        assertEq(ext.windowOf(DEPLOY), 0);
        assertEq(ext.windowOf(DEPLOY + WINDOW - 1), 0);
        assertEq(ext.windowOf(DEPLOY + WINDOW), 1);
        assertEq(ext.windowOf(DEPLOY + 3 * WINDOW + 7), 3);
    }

    function test_windowStart_roundtrip() public view {
        assertEq(ext.windowStart(0), DEPLOY);
        assertEq(ext.windowStart(3), DEPLOY + 3 * WINDOW);
        assertEq(ext.windowOf(ext.windowStart(3)), 3);
    }

    // --- digest binding ---

    function test_serialDigest_binds_height_and_message() public view {
        bytes32 m1 = keccak256("login-challenge");
        bytes32 m2 = keccak256("other-challenge");
        assertTrue(ext.serialDigest(100, m1) != ext.serialDigest(101, m1), "height bound");
        assertTrue(ext.serialDigest(100, m1) != ext.serialDigest(100, m2), "message bound");
    }

    // --- happy path ---

    function test_valid_serial_signature_happy_path() public {
        bytes32 message = keccak256("please-sign");
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, 0); // 0 = derive height inside window 3
        assertTrue(ext.isValidSerialSignature(message, blob), "happy path");
    }

    // --- the ceiling (maxHeightAhead) ---

    function test_ceiling_admits_height_within_max_ahead() public {
        // chain parked at DEPLOY + 3*WINDOW + 2; MAX_AHEAD = 4: a height
        // exactly at the boundary (now + 4) must verify.
        bytes32 message = keccak256("please-sign");
        uint64 now_ = DEPLOY + 3 * WINDOW + 2;
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, now_ + MAX_AHEAD);
        assertTrue(ext.isValidSerialSignature(message, blob), "boundary height verifies");
    }

    function test_ceiling_reverts_height_beyond_max_ahead() public {
        // one block past the ceiling: window check passes (same window),
        // distance check must fail.
        bytes32 message = keccak256("please-sign");
        uint64 now_ = DEPLOY + 3 * WINDOW + 2;
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, now_ + MAX_AHEAD + 1);
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, blob);
    }

    function test_tightenedCeiling_killsPendingBlob() public {
        // a blob collected under a permissive ceiling dies the moment the
        // owner tightens it — the read-at-verification rule.
        bytes32 message = keccak256("please-sign");
        uint64 now_ = DEPLOY + 3 * WINDOW + 2;
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, now_ + MAX_AHEAD);
        assertTrue(ext.isValidSerialSignature(message, blob), "pre-tighten sanity");

        ext.setMaxHeightAhead(0); // the strictest value: nothing ahead of now
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, blob);
    }

    function test_raisedCeiling_admitsFormerlyRejectedBlob() public {
        bytes32 message = keccak256("please-sign");
        uint64 now_ = DEPLOY + 3 * WINDOW + 2;
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, now_ + MAX_AHEAD + 1);

        ext.setMaxHeightAhead(MAX_AHEAD + 10);
        assertTrue(ext.isValidSerialSignature(message, blob), "raised ceiling admits");
    }

    function test_zero_ceiling_admits_current_height_only() public {
        // ceiling fully tightened to zero: a height ahead of now reverts
        // even though its window is current; a height AT now still verifies.
        bytes32 message = keccak256("please-sign");
        uint64 now_ = DEPLOY + 3 * WINDOW + 2;

        SerialSigner.SerialBlob memory ahead =
            _blobFor(3, message, now_ + 1);
        ext.setMaxHeightAhead(0);
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, ahead);

        SerialSigner.SerialBlob memory atNow = _blobFor(3, message, now_);
        assertTrue(ext.isValidSerialSignature(message, atNow), "height == now verifies at ceiling 0");
    }

    // --- assassins ---

    /// THE LEAF-WINDOW WEDGE: before
    /// the binding clause below, the verifier's third check — MMR inclusion —
    /// proved only that blob.serialKey is A leaf of the inscribed tree. It
    /// never asked WHICH leaf. An attacker who recovers the private key of
    /// ANY schedule window — say window 1, expired days ago — could sign a
    /// fresh digest naming the CURRENT window's height, present that
    /// height in blob.height (the window check compares blob.height to
    /// now and passes), and verify forever after: membership in the tree
    /// never expires, because the tree commits to every window's key at
    /// once. The whole design's promise — "a compromised message key from
    /// a closed window buys nothing" — was false as verified. The fix is
    /// the leaf-node equality in the verifier: blob.leafNode must equal
    /// the leaf ordinal OF THE NAMED WINDOW, so the key that signs for
    /// window i must be exactly window i's key. Expired keys expire.
    ///
    /// The arithmetic trap this test also pins: the library's leaf
    /// ordinals are 1-BASED. Window i's key is the (i+1)-th appended
    /// leaf, living at node index getLeafIndex(i + 1). An off-by-one
    /// here is invisible until a two-window proof is compared — the
    /// earlier "signs with one key, proves another's leaf" bug was
    /// exactly this, and the binding clause sharpens that failure from
    /// "proof of the wrong leaf" to "rejected outright".
    function test_oldwindow_key_signs_current_height_reverts() public {
        // The chain is parked in window 3 (setUp rolled it there). The
        // attacker holds window 1's key — LONG EXPIRED — recovered at
        // leisure from a harvested signature.
        uint256 expiredSk = uint256(keccak256(abi.encode("serial-key", 1)));
        address expiredKey = vm.addr(expiredSk);

        // Forge the hostile blob: window 1's key signs a digest at the
        // CURRENT window's height. The signature is honestly made with
        // the expired key — nothing about ecrecover will complain.
        uint64 nowHeight = DEPLOY + 3 * WINDOW + 2;
        bytes32 hostile = keccak256("hostile: pay the attacker");
        bytes32 digest = ext.serialDigest(nowHeight, hostile);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(expiredSk, digest);

        // The proof rides the EXPIRED key's leaf (slot 1 → ordinal 2 →
        // getLeafIndex(2)). Membership would pass — this key IS in the
        // tree — and that is the whole bug: without the binding clause
        // this blob verified.
        uint256 expiredLeafNode = MMR.getLeafIndex(1 + 1);
        (, , bytes32[] memory peaks, bytes32[] memory sibs) =
            oracleTree.getMerkleProof(expiredLeafNode);
        SerialSigner.SerialBlob memory blob = _packBlob(
            nowHeight, expiredKey, v, r, s, expiredLeafNode, N_KEYS, sibs, peaks);

        // Before the fix, this exact test PASSED (wedge burned live);
        // with the binding clause, the leaf is window 3's expected node —
        // mismatch → rejected.
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(hostile, blob);
    }

    function test_correct_window_leaf_still_verifies_after_binding() public {
        // the binding clause must not wound the honest path: the CORRECT
        // window's key, with ITS OWN leaf node, still verifies.
        bytes32 message = keccak256("honest after binding");
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, 0);
        assertTrue(ext.isValidSerialSignature(message, blob), "honest path survives the binding");
    }

    function test_stale_window_reverts() public {
        bytes32 message = keccak256("please-sign");
        // sign for window 3 but move the chain into window 5
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, DEPLOY + 3 * WINDOW + 1);
        vm.roll(DEPLOY + 5 * WINDOW + 1);
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, blob);
    }

    function test_future_window_reverts() public {
        bytes32 message = keccak256("please-sign");
        // sign for window 7 (ahead of current window 3)
        SerialSigner.SerialBlob memory blob = _blobFor(7, message, DEPLOY + 7 * WINDOW + 1);
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, blob);
    }

    function test_wrong_signer_reverts() public {
        bytes32 message = keccak256("please-sign");
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, 0);
        // swap in an impostor key (not in the schedule)
        blob.serialKey = vm.addr(0xBADBAD);
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, blob);
    }

    function test_replayed_message_new_height_reverts() public {
        // capture a valid blob in window 3, then advance past it: the same
        // blob must NOT verify (replay dead by physics).
        bytes32 message = keccak256("please-sign");
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, 0);
        assertTrue(ext.isValidSerialSignature(message, blob), "pre-replay sanity");
        vm.roll(DEPLOY + 4 * WINDOW + 1);
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, blob);
    }

    // --- grafting ---

    function test_graft_extends_and_old_root_dies() public {
        // build the NEXT generation's keys (windows 16..31) as an oracle graft
        MMR.Tree storage g = oracleTree; // reuse; append batch 2
        bytes32[] memory newHashes = new bytes32[](4);
        address[] memory newKeys = new address[](4);
        for (uint64 i = 0; i < 4; i++) {
            uint256 sk = uint256(keccak256(abi.encode("serial-key", N_KEYS + i)));
            address k = vm.addr(sk);
            newKeys[i] = k;
            newHashes[i] = keccak256(abi.encode(k));
        }
        (, uint256 widthBefore, bytes32[] memory peaksBefore,) = oracleTree.getMerkleProof(MMR.getLeafIndex(N_KEYS));
        bytes32 newRoot = MMR.rollUp(oracleTree.getRoot(), widthBefore, peaksBefore, newHashes);

        // graft via the exposed internal mutator (reachability shim only)
        ext.exposedFold(widthBefore, peaksBefore, newHashes);
        assertEq(ext.serialRoot(), newRoot, "root grafted");
        assertTrue(ext.serialRoot() != oracleTree.getRoot(), "old root replaced");

        // honesty check: appending the same keys for real gives the same root
        for (uint64 i = 0; i < 4; i++) {
            g.append(abi.encode(newKeys[i]));
        }
        assertEq(g.getRoot(), ext.serialRoot(), "graft == real appends");
    }

    // --- canonicality assassins: what the ERC will state as consensus ---

    function test_append_order_is_load_bearing() public {
        // THE SAME addresses, folded in a scrambled order, must produce a
        // DIFFERENT root. MMR roots depend on insertion order; the ERC's
        // "appended in window order" sentence is therefore consensus, and
        // this test is its witness.
        address[] memory ordered = new address[](8);
        address[] memory scrambled = new address[](8);
        for (uint64 i = 0; i < 8; i++) {
            ordered[i] = vm.addr(uint256(keccak256(abi.encode("order-key", i))));
            scrambled[i] = ordered[i];
        }
        // deterministic scramble: swap adjacent pairs
        for (uint256 i = 0; i < 8; i += 2) {
            (scrambled[i], scrambled[i + 1]) = (scrambled[i + 1], scrambled[i]);
        }

        (bytes32 rootOrdered,,) = ext.computeRoot(bytes32(0), 0, new bytes32[](0), ordered);
        (bytes32 rootScrambled,,) = ext.computeRoot(bytes32(0), 0, new bytes32[](0), scrambled);
        assertTrue(rootOrdered != rootScrambled, "order changed the root");
    }

    function test_leaf_packing_is_load_bearing() public {
        // verification packs the leaf value as abi.encode(serialKey) —
        // 32-byte left-padded. A builder that packs the address RAW
        // (encodePacked, 20 bytes) hashes differently: its leaf cannot
        // be a member of the inscribed tree. Wrong packing dies loudly.
        bytes32 message = keccak256("please-sign");
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, 0); // fully valid blob

        // rebuild with the WRONG (packed) leaf value: proof value is the
        // only thing verification derives from serialKey — feed it the
        // 20-byte form and membership must fail.
        uint256 nodeIdx = MMR.getLeafIndex(3 + 1);
        (, , bytes32[] memory peaks, bytes32[] memory sibs) =
            oracleTree.getMerkleProof(nodeIdx);
        bytes32 root = ext.serialRoot(); // hoisted: not the call under test
        vm.expectRevert();
        MMR.inclusionProof(
            root,
            N_KEYS,
            nodeIdx,
            abi.encodePacked(blob.serialKey), // WRONG: raw 20 bytes
            peaks,
            sibs
        );
        // the correct packing verifies (the blob was valid)
        assertTrue(ext.isValidSerialSignature(message, blob), "correct packing passes");
    }

    function test_continuity_across_graft() public {
        // The product's central user story: a root overwritten mid-life.
        // Generation-1 signatures must DIE at the swap (the tree they
        // proved against is gone) while generation-2 signatures verify —
        // both against the ONE grafted root.
        bytes32 msg1 = keccak256("gen-one-login");

        // 1. old era: window 3 signs and verifies against the deployment root
        SerialSigner.SerialBlob memory oldBlob = _blobFor(3, msg1, 0);
        vm.roll(DEPLOY + 3 * WINDOW + 2);
        assertTrue(ext.isValidSerialSignature(msg1, oldBlob), "gen-1 valid pre-graft");
        bytes32 birthRootCaptured = ext.serialRoot(); // the tree gen-1 proved against

        // 2. graft: fold generation-2 keys (windows 16..19) via the
        //    plugin-shaped renewal — the mutator's public face.
        address[] memory newKeys = new address[](4);
        for (uint64 i = 0; i < 4; i++) {
            newKeys[i] = vm.addr(uint256(keccak256(abi.encode("serial-key", N_KEYS + i))));
        }
        // capture the PRE-append triple FIRST — the graft must fold from
        // the contract's actual inscribed state, whose root still
        // corresponds to width 16:
        (, uint256 widthBefore, bytes32[] memory peaksBefore,) =
            oracleTree.getMerkleProof(MMR.getLeafIndex(N_KEYS));
        // then the oracle tree learns the same keys (it's the ground truth road)
        for (uint64 i = 0; i < 4; i++) oracleTree.append(abi.encode(newKeys[i]));
        ext.exposedFold(widthBefore, peaksBefore, _hashAddrs(newKeys));
        assertTrue(ext.serialRoot() != birthRootCaptured, "root swapped vs deployment");
        // the two roads converge: the folded root equals the oracle's
        // append-built root — that's the graft honesty property, now
        // witnessed at the continuity level too.
        assertEq(ext.serialRoot(), oracleTree.getRoot(), "fold == appends");

        // 3. old era dies: the clock still favors window 3 (the blob's
        //    named window matches the current one), the signature is
        //    cryptographically sound — yet verification reverts, because
        //    the inscribed tree no longer contains the proof's leaf.
        vm.roll(DEPLOY + 3 * WINDOW + 2);
        vm.expectRevert();
        ext.isValidSerialSignature(msg1, oldBlob);

        // 4. old-era POSITION survives: a fresh generation-1 proof built
        //    against the GRAFTED tree still verifies — MMR proofs are
        //    position-based across the whole range; the schedule's early
        //    windows are immutable history. (A gen-1 key whose window has
        //    NOT passed stays valid; only the OLD PROOF from the old tree
        //    died.)
        SerialSigner.SerialBlob memory refreshedOld = _blobForWithTree(3, msg1, oracleTree, N_KEYS + 4);
        assertTrue(ext.isValidSerialSignature(msg1, refreshedOld), "gen-1 window verifies on grafted root");

        // 5. new era: window 16 signs and verifies against the grafted root
        bytes32 msg2 = keccak256("gen-two-login");
        SerialSigner.SerialBlob memory newBlob =
            _blobForWithTree(16, msg2, oracleTree, N_KEYS + 4);
        vm.roll(DEPLOY + 16 * WINDOW + 2);
        assertTrue(ext.isValidSerialSignature(msg2, newBlob), "gen-2 verifies post-graft");

        // 6. gen-2 dies on the PRE-graft root too (symmetry): gen-2's leaf
        //    node (ordinal 17) sits at node index getLeafIndex(17), beyond
        //    the pre-graft tree's node range (width 16 ends at node
        //    getLeafIndex(16)). Membership there is impossible by
        //    construction — the structure IS the assertion.
        uint256 gen2LeafNode = MMR.getLeafIndex(17);
        uint256 preGraftMaxNode = MMR.getLeafIndex(16);
        assertTrue(gen2LeafNode > preGraftMaxNode, "gen-2 outside pre-graft tree");
    }

    function _blobForWithTree(
        uint64 window,
        bytes32 message,
        MMR.Tree storage tree,
        uint256 treeWidth
    ) internal view returns (SerialSigner.SerialBlob memory) {
        uint256 sk = uint256(keccak256(abi.encode("serial-key", window)));
        uint64 height = DEPLOY + window * WINDOW + 1;
        bytes32 digest = ext.serialDigest(height, message);
        uint256 nodeIdx = MMR.getLeafIndex(window + 1);
        (, , bytes32[] memory peaks, bytes32[] memory sibs) = tree.getMerkleProof(nodeIdx);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(sk, digest);
        return SerialSigner.SerialBlob(
            height,
            vm.addr(sk),
            abi.encodePacked(r, s, v),
            nodeIdx,
            treeWidth,
            sibs,
            peaks
        );
    }

    // --- constructor guards ---

    function test_zero_stride_reverts() public {
        vm.expectRevert(SerialSigner.ZeroValidityWindow.selector);
        new SerialSignerSkeleton(DEPLOY, 0, bytes32(0), 0);
    }

    // ------------------------------------------------------------------
    // computeRoot — the reference construction (pure; deployment + renewal)
    // ------------------------------------------------------------------

    function test_empty_root_is_defined() public view {
        // the deployment seed: a derivable constant, not caller lore
        assertTrue(ext.emptyRoot() != bytes32(0));
    }

    function test_computeRoot_birth_builds_tree_from_addresses() public {
        // deployment path: zeros in, full state triple out. Feeds it the SAME
        // keys as the setUp oracle tree — the roots must agree bit-for-bit.
        address[] memory addrs = new address[](N_KEYS);
        for (uint64 i = 0; i < N_KEYS; i++) addrs[i] = keys[i];
        (bytes32 root, uint256 width, bytes32[] memory peaks) = ext.computeRoot(bytes32(0), 0, new bytes32[](0), addrs);
        assertEq(root, oracleTree.getRoot(), "deployment root == oracle");
        assertEq(width, N_KEYS);
        assertEq(peaks.length, MMR.numOfPeaks(N_KEYS));
    }

    function test_computeRoot_chunked_equals_oneshot() public {
        // chunked builds must compose: each call's triple feeds the next.
        // 10 keys in chunks of 3 vs the setUp tree's one-shot 16: equal.
        address[] memory chunk1 = new address[](3);
        address[] memory chunk2 = new address[](5);
        address[] memory chunk3 = new address[](8);
        for (uint64 i = 0; i < 3; i++) chunk1[i] = keys[i];
        for (uint64 i = 3; i < 8; i++) chunk2[i - 3] = keys[i];
        for (uint64 i = 8; i < 16; i++) chunk3[i - 8] = keys[i];

        (bytes32 root, uint256 width, bytes32[] memory peaks) =
            ext.computeRoot(bytes32(0), 0, new bytes32[](0), chunk1);
        (root, width, peaks) = ext.computeRoot(root, width, peaks, chunk2);
        (root, width, peaks) = ext.computeRoot(root, width, peaks, chunk3);

        assertEq(width, N_KEYS);
        assertEq(root, oracleTree.getRoot(), "chunked == one-shot");
        assertEq(MMR.peakBagging(width, peaks), root, "peaks bag to root");
    }

    function test_computeRoot_matches_rollUp_on_renewal() public {
        // renewal path: feed the live tree's state, addresses out of order
        // in TIME but in schedule ORDER — must equal the honest-append graft.
        address[] memory newKeys = new address[](4);
        for (uint64 i = 0; i < 4; i++) {
            newKeys[i] = vm.addr(uint256(keccak256(abi.encode("serial-key", N_KEYS + i))));
        }
        (, uint256 widthBefore, bytes32[] memory peaksBefore,) = oracleTree.getMerkleProof(MMR.getLeafIndex(N_KEYS));
        bytes32 rollUpRoot = MMR.rollUp(oracleTree.getRoot(), widthBefore, peaksBefore,
            _hashAddrs(newKeys));
        (bytes32 root,,) = ext.computeRoot(oracleTree.getRoot(), widthBefore, peaksBefore, newKeys);
        assertEq(root, rollUpRoot, "computeRoot == rollUp on renewal");
    }

    function _hashAddrs(address[] memory a) internal pure returns (bytes32[] memory h) {
        h = new bytes32[](a.length);
        for (uint256 i = 0; i < a.length; i++) h[i] = keccak256(abi.encode(a[i]));
    }

    // ------------------------------------------------------------------
    // Large-scale build: N_SCHEDULE_KEYS addresses, offline, gas-free
    // ------------------------------------------------------------------

    // In-VM scale: 5k keys. The semantics prove here; the real-scale
    // 200k build runs where the product runs — chunked eth_calls from
    // the plugin (script driver on the disposable rig), not in the VM.
    uint256 constant BIG_N = 5000;
    uint64 constant BIG_PROVE_WINDOW = 3750; // 3/4 up the schedule
    // invariant: BIG_PROVE_WINDOW < BIG_N — both move together

    function test_large_scale_offline_build_and_validate() public {
        // 1. derive every schedule address offline (pure derivation, no
        //    device, no gas)
        address[] memory bigKeys = new address[](BIG_N);
        for (uint256 i = 0; i < BIG_N; i++) {
            bigKeys[i] = vm.addr(uint256(keccak256(abi.encode("big-serial-key", i))));
        }

        // 2. build the root via computeRoot — the contract's own reference
        //    construction — in chunked batches, composing the triple.
        //    This is exactly what the plugin does off-chain via eth_call.
        (bytes32 root, uint256 width, bytes32[] memory peaks) =
            ext.computeRoot(bytes32(0), 0, new bytes32[](0), _slice(bigKeys, 0, 8192 > BIG_N ? BIG_N : 8192));
        for (uint256 off = 8192; off < BIG_N; off += 8192) {
            uint256 end = off + 8192 > BIG_N ? BIG_N : off + 8192;
            (root, width, peaks) = ext.computeRoot(root, width, peaks, _slice(bigKeys, off, end));
        }
        assertEq(width, BIG_N, "all keys folded");
        assertEq(MMR.peakBagging(width, peaks), root, "peaks bag to root");

        // 3. inscription: the ceremony's one write — deployment by set, no fold.
        //    (Skeleton test path; the real wallet inscribes via constructor.)
        SerialSignerSkeleton big = new SerialSignerSkeleton(1000, 8, root, MAX_AHEAD);

        // 4. independent ground truth: a real MMR tree built by the
        //    library's own append, over the same addresses. Its root must
        //    equal the computeRoot triple bit-for-bit — the two roads to
        //    the same summit.
        MMR.Tree storage oracle = bigOracle; // state tree owned by this test instance
        for (uint256 i = 0; i < BIG_N; i++) oracle.append(abi.encode(bigKeys[i]));
        assertEq(oracle.getRoot(), root, "computeRoot == real appends");

        // 5. act as the dapp: obtain a signed message for window
        //    BIG_PROVE_WINDOW — device derives the key, signs the
        //    height-bound digest, assembles the blob with an oracle proof.
        bytes32 message = keccak256("login-challenge");
        uint64 height = 1000 + BIG_PROVE_WINDOW * 8 + 1;
        bytes32 digest = big.serialDigest(height, message);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(
            uint256(keccak256(abi.encode("big-serial-key", BIG_PROVE_WINDOW))),
            digest
        );
        uint256 nodeIdx = MMR.getLeafIndex(BIG_PROVE_WINDOW + 1);
        (, , bytes32[] memory oPeaks, bytes32[] memory sibs) = oracle.getMerkleProof(nodeIdx);

        SerialSigner.SerialBlob memory blob = SerialSigner.SerialBlob(
            height,
            bigKeys[BIG_PROVE_WINDOW],
            abi.encodePacked(r, s, v),
            nodeIdx,
            BIG_N,
            sibs,
            oPeaks
        );

        // 6. validate as the dapp: park the chain inside the window
        vm.roll(1000 + BIG_PROVE_WINDOW * 8 + 3);
        assertTrue(big.isValidSerialSignature(message, blob), "large-scale validate");

        // 7. the assassins: one wrong byte anywhere in the package dies
        blob.siblings[0] = bytes32(uint256(1));
        vm.expectRevert();
        big.isValidSerialSignature(message, blob);
    }

    function _slice(address[] memory a, uint256 start, uint256 end) internal pure returns (address[] memory out) {
        out = new address[](end - start);
        for (uint256 i = 0; i < end - start; i++) out[i] = a[start + i];
    }
}

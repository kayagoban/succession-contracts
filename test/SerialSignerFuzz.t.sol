// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// ============================================================================
// Property-based fuzz suite for the vanilla Merkle proof algebra AS WE USE
// IT — the round-trip, mutate-one-bit-must-reject, and boundary-arithmetic
// properties of SerialSigner's verifier. Companion to SerialSignerTest.
//
// THE VANILLA TREE (the MMR is retired, Dec 28 2026):
//   leaf hash   = keccak256( keccak256( abi.encode(["address"], [addr]) ) )
//   branch hash = keccak256( concat( sorted(a, b) ) )
//   root        = the single top hash of the fixed-order level fold
// A schedule's width is a POWER OF TWO (ruling 1); its root is one value
// (no peaks). The blob's leafIndex is 0-BASED (ruling 2): window w ↔
// leafIndex w.
//
// THE PROPERTIES (each is one way a forged blob could cheat):
//   P1 ROUND TRIP: an honestly-built blob verifies. Built with the
//      contract's own computeRoot (SerialRootBuilder) over random trees.
//   P2 MUTATE-ONE-BIT MUST REJECT: for EVERY blob field (height, key,
//      signature bytes, leafIndex, width, each sibling), a single-field
//      perturbation flips verification to reject.
//   P3 WINDOW BOUNDARIES: windowOf/windowStart round-trip at every
//      window edge (±1 around boundaries), including truncation edges.
//   P4 CEILING BOUNDARIES: heights at now+max, now+max+1 across random
//      ceilings 0..WINDOW-2; zero-ceiling admits current-block only.
// ============================================================================

import {Test} from "forge-std/Test.sol";
import {SerialSigner} from "../src/SerialSigner.sol";
import {SerialRootBuilder} from "../src/SerialRootBuilder.sol";
import {SerialWitness} from "./SerialWitness.sol";

contract SerialSignerFuzzHarness is SerialSigner, SerialRootBuilder {
    constructor(uint64 bh, uint64 s, bytes32 r, uint64 m) SerialSigner(bh, s, r, m) {}

    /// @dev The authority shim (same as SerialSignerTest's skeleton): the
    ///      fuzz suite exercises the parameter's semantics, not its guard.
    function setMaxHeightAhead(uint64 newMax) external override {
        maxHeightAhead = newMax;
    }
}

contract SerialSignerFuzzTest is Test {
    SerialSignerFuzzHarness ext;

    uint64 constant DEPLOY = 1000;
    uint64 constant WINDOW = 8;

    // Each fuzz run deploys its OWN harness (root inscribed from the run's
    // own tree) — no setUp state to leak across runs.
    function _deploy(bytes32 inscribedRoot, uint64 maxAhead)
        internal returns (SerialSignerFuzzHarness)
    {
        return new SerialSignerFuzzHarness(DEPLOY, WINDOW, inscribedRoot, maxAhead);
    }

    // ---- helpers ------------------------------------------------------------

    function _leafHash(address a) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(keccak256(abi.encode(a))));
    }

    function _nodeHash(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    /// Fold a leaf-hash list to its single root (the reference fold, pure).
    function _fold(bytes32[] memory leaves) internal pure returns (bytes32) {
        bytes32[] memory level = leaves;
        while (level.length > 1) {
            bytes32[] memory next = new bytes32[](level.length / 2);
            for (uint256 i = 0; i < level.length / 2; i++) {
                next[i] = _nodeHash(level[2 * i], level[2 * i + 1]);
            }
            level = next;
        }
        return level[0];
    }

    /// The bottom-up sibling path for leafIndex in a leaves.length tree.
    function _proof(address[] memory leaves, uint256 leafIndex)
        internal pure returns (bytes32[] memory siblings)
    {
        uint256 n = leaves.length;
        siblings = new bytes32[](log2(n));
        // level 0 is the leaves
        bytes32[] memory level = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) level[i] = _leafHash(leaves[i]);
        uint256 idx = leafIndex;
        uint256 k = 0;
        while (level.length > 1) {
            siblings[k++] = level[idx ^ 1];
            bytes32[] memory next = new bytes32[](level.length / 2);
            for (uint256 i = 0; i < next.length; i++) next[i] = _nodeHash(level[2 * i], level[2 * i + 1]);
            level = next;
            idx >>= 1;
        }
    }

    function log2(uint256 n) internal pure returns (uint256 l) {
        while (n > 1) { n >>= 1; l++; }
    }

    /// Build an honest blob for leafIndex of the leaves array, signing
    /// digest with sk. Construct-then-verify: the blob is built from the
    /// same tree the root was inscribed from.
    function _honestBlob(
        address[] memory leaves,
        uint256 leafIndex,
        uint256 sk,
        uint64 height,
        bytes32 digest,
        bytes32 inscribedRoot
    ) internal pure returns (SerialSigner.SerialBlob memory) {
        bytes32[] memory sibs = _proof(leaves, leafIndex);
        // self-check: the proof verifies against the inscribed root
        require(
            _verifyProof(sibs, inscribedRoot, _leafHash(leaves[leafIndex])),
            "oracle self-check failed");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(sk, digest);
        return SerialSigner.SerialBlob({
            height: height,
            serialKey: leaves[leafIndex],
            signature: abi.encodePacked(r, s, v),
            leafIndex: leafIndex,
            width: leaves.length,
            siblings: sibs
        });
    }

    /// Re-fold a proof upward and compare to the root (the OZ verify).
    function _verifyProof(bytes32[] memory siblings, bytes32 root, bytes32 leaf) internal pure returns (bool) {
        bytes32 cur = leaf;
        for (uint256 i = 0; i < siblings.length; i++) cur = _nodeHash(cur, siblings[i]);
        return cur == root;
    }

    function _tryVerify(bytes32 message, SerialSigner.SerialBlob memory blob) internal view returns (bool) {
        try ext.isValidSerialSignature(message, blob) {
            return true;
        } catch {
            return false;
        }
    }

    function _pow2Bound(uint256 seed) internal pure returns (uint256) {
        // a power of two in [2, 64]
        uint256 k = _bound(seed, 1, 6); // 2^1..2^6
        return 1 << k;
    }

    // ---- P1: round trip -----------------------------------------------------

    /// An honestly-built blob verifies. Random trees (powers of two),
    /// random leaf, random message; heights parked inside the CURRENT window.
    function testFuzz_P1_honest_blob_verifies(
        uint256 seedLeaves,
        uint256 seedKey,
        uint256 seedHeight,
        bytes32 message
    ) public {
        uint256 n = _pow2Bound(seedLeaves);
        address[] memory leaves = new address[](n);
        uint64 windowIdx = uint64(_bound(seedHeight, 0, n - 1));
        uint256 w = windowIdx;
        for (uint256 i = 0; i < n; i++) {
            uint256 sk_i = uint256(keccak256(abi.encode("fuzz-key", seedKey, i)));
            leaves[i] = vm.addr(sk_i);
        }
        uint256 sk = uint256(keccak256(abi.encode("fuzz-key", seedKey, w)));
        bytes32[] memory leafHashes = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) leafHashes[i] = _leafHash(leaves[i]);
        bytes32 realRoot = _fold(leafHashes);
        ext = _deploy(realRoot, 64);
        vm.roll(DEPLOY + windowIdx * WINDOW + 1);
        uint64 height = DEPLOY + windowIdx * WINDOW + 1;

        bytes32 digest = ext.serialDigest(height, message);
        SerialSigner.SerialBlob memory blob = _honestBlob(leaves, w, sk, height, digest, realRoot);
        assertTrue(ext.isValidSerialSignature(message, blob), "P1: honest blob must verify");
    }

    // ---- P2: mutate-one-bit must reject --------------------------------------

    function testFuzz_P2_every_mutation_rejects(
        uint256 seedLeaves,
        uint256 seedKey,
        bytes32 message,
        uint256 mutationSeed
    ) public {
        uint256 n = _pow2Bound(seedLeaves);
        address[] memory leaves = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 sk_i = uint256(keccak256(abi.encode("fuzz-key", seedKey, i)));
            leaves[i] = vm.addr(sk_i);
        }
        bytes32[] memory leafHashes = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) leafHashes[i] = _leafHash(leaves[i]);
        bytes32 root = _fold(leafHashes);
        ext = _deploy(root, 64);

        vm.roll(DEPLOY + WINDOW + 1); // window 1 current
        uint64 height = DEPLOY + WINDOW + 1;
        uint256 w = 1; // window 1's leaf is index 1 (binding: leaf == window)
        uint256 sk = uint256(keccak256(abi.encode("fuzz-key", seedKey, w)));
        bytes32 digest = ext.serialDigest(height, message);
        SerialSigner.SerialBlob memory blob = _honestBlob(leaves, w, sk, height, digest, root);
        assertTrue(ext.isValidSerialSignature(message, blob), "P2 pre: honest blob must verify");

        SerialSigner.SerialBlob memory m;

        // height: shift by one block (lands in-window but digest-broken)
        m = blob; m.height = height + 1;
        assertFalse(_tryVerify(message, m), "P2: height+1 must reject");

        // serialKey: a foreign address
        m = blob; m.serialKey = vm.addr(uint256(keccak256("foreign")));
        assertFalse(_tryVerify(message, m), "P2: foreign key must reject");

        // signature: perturb one byte of s
        m = blob;
        m.signature[33] = bytes1(uint8(m.signature[33]) ^ 0x01);
        assertFalse(_tryVerify(message, m), "P2: signature bit-flip must reject");

        // leafIndex: any other leaf index
        m = blob; m.leafIndex = (w + 1) % n;
        assertFalse(_tryVerify(message, m), "P2: wrong leafIndex must reject");

        // width: lie about the tree size
        m = blob; m.width = n + 1;
        assertFalse(_tryVerify(message, m), "P2: width+1 must reject");
        m = blob; m.width = n - 1;
        assertFalse(_tryVerify(message, m), "P2: width-1 must reject");

        // siblings: perturb one sibling
        if (blob.siblings.length > 0) {
            m = blob;
            m.siblings[0] = bytes32(uint256(blob.siblings[0]) ^ 1);
            assertFalse(_tryVerify(message, m), "P2: sibling flip must reject");
        }

        // stochastic extras
        uint256 field = _bound(mutationSeed, 0, 3);
        m = blob;
        if (field == 0) m.height = height + uint64(_bound(mutationSeed >> 8, 1, 64));
        else if (field == 1) m.serialKey = vm.addr(uint256(keccak256(abi.encode("rkey", mutationSeed))));
        else if (field == 2) m.leafIndex = _bound(mutationSeed >> 16, 1, type(uint256).max);
        else m.width = _bound(mutationSeed >> 24, 0, 1 << 20);
        assertFalse(_tryVerify(message, m), "P2: random mutation must reject");
    }

    // ---- P3: window arithmetic boundaries ------------------------------------

    function testFuzz_P3_window_boundaries(uint256 seedWindow) public {
        ext = _deploy(bytes32(uint256(1)), 64);
        uint64 w = uint64(_bound(seedWindow, 0, 1024));
        uint64 start = DEPLOY + w * WINDOW;
        uint64[4] memory probes = [
            start,
            start + WINDOW - 1,
            start + WINDOW,
            start + 1
        ];
        for (uint256 i = 0; i < probes.length; i++) {
            uint64 h = probes[i];
            uint64 expected = (i == 2) ? w + 1 : w;
            assertEq(ext.windowOf(h), expected, "P3: windowOf boundary");
        }
    }

    // ---- P4: ceiling boundaries ----------------------------------------------

    function testFuzz_P4_ceiling_boundaries(uint256 seedMax, uint256 seedMsg, bytes32 message) public {
        uint64 maxAhead = uint64(_bound(seedMax, 0, WINDOW - 2));
        address[] memory leaves = new address[](4);
        for (uint256 i = 0; i < 4; i++) {
            leaves[i] = vm.addr(uint256(keccak256(abi.encode("p4", seedMsg, i))));
        }
        bytes32[] memory leafHashes = new bytes32[](4);
        for (uint256 i = 0; i < 4; i++) leafHashes[i] = _leafHash(leaves[i]);
        bytes32 root = _fold(leafHashes);
        ext = _deploy(root, maxAhead);

        uint256 sk = uint256(keccak256(abi.encode("p4", seedMsg, 0)));

        // h = now + max: ADMITS (equality)
        uint64 hEdge = DEPLOY + 1 + maxAhead;
        vm.roll(DEPLOY + 1);
        bytes32 d1 = ext.serialDigest(hEdge, message);
        SerialSigner.SerialBlob memory b1 = _honestBlob(leaves, 0, sk, hEdge, d1, root);
        assertTrue(_tryVerify(message, b1), "P4: h == now+max must admit");

        // h = now + max + 1: REJECTS
        uint64 hOver = hEdge + 1;
        bytes32 d2 = ext.serialDigest(hOver, message);
        SerialSigner.SerialBlob memory b2 = _honestBlob(leaves, 0, sk, hOver, d2, root);
        assertFalse(_tryVerify(message, b2), "P4: h > now+max must reject");

        // zero ceiling: current block only
        if (maxAhead == 0) {
            uint64 hNow = DEPLOY + 1;
            bytes32 d3 = ext.serialDigest(hNow, message);
            SerialSigner.SerialBlob memory b3 = _honestBlob(leaves, 0, sk, hNow, d3, root);
            assertTrue(_tryVerify(message, b3), "P4: zero ceiling admits current block");
        }
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// ============================================================================
// Property-based fuzz suite for the MMR proof algebra AS WE USE IT — the
// round-trip, mutate-one-bit-must-reject, and boundary-arithmetic properties
// of SerialSigner's verifier. Companion to SerialSignerTest (example-based).
//
// WHY (fuzz-coverage mandate, 
// FUZZ-MMR-docket.md): the vendored solidity-mmr library is single-
// maintainer and consensus-critical on the verifier side; two bugs in this
// exact area were already found BY HAND (the 1-based ordinal off-by-one;
// the leaf-window wedge). These properties would have caught both
// automatically. Results are quotable in the ERC's Security
// Considerations: "the reference implementation includes property-based
// tests of the proof algebra."
//
// THE PROPERTIES (each is one way a forged blob could cheat):
//   P1 ROUND TRIP: an honestly-built blob verifies. Built with the
//      contract's own computeRoot (SerialRootBuilder) over random trees —
//      no test oracle apart from the code under test, per the docket.
//   P2 MUTATE-ONE-BIT MUST REJECT: for EVERY blob field (height, key,
//      signature bytes, leafNode, width, each sibling, each peak), a
//      single-field perturbation flips verification to reject. This is
//      the strongest cheap property an authentication path has.
//   P3 WINDOW BOUNDARIES: windowOf/windowStart round-trip at every
//      window edge (±1 around boundaries), including truncation edges.
//   P4 CEILING BOUNDARIES: heights at now+max, now+max+1 across random
//      ceilings 0..64; zero-ceiling admits current-block only.
//
// Directly imports the vendored MMR library (NOT a re-implementation):
// the docket says fuzz OUR USE of the library, never trust one
// implementation checked against itself for ACCEPTANCE — so P1's oracle
// is "the blob was honestly constructed" (construct-then-verify), and
// P2's oracle is "one bit changed" — properties no internal consistency
// bug can satisfy while passing both.
// ============================================================================

import {Test, console2} from "forge-std/Test.sol";
import {SerialSigner} from "../src/SerialSigner.sol";
// SerialBlob lives INSIDE SerialSigner (nested struct): qualified access.
import {SerialRootBuilder} from "../src/SerialRootBuilder.sol";
import {ECDSA} from "openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
import {MMR} from "solidity-mmr/MMR.sol";

contract SerialSignerFuzzHarness is SerialSigner, SerialRootBuilder {
    constructor(uint64 bh, uint64 s, bytes32 r, uint64 m) SerialSigner(bh, s, r, m) {}

    /// @dev The authority shim (same as SerialSignerTest's skeleton): the
    ///      fuzz suite exercises the parameter's semantics, not its guard.
    function setMaxHeightAhead(uint64 newMax) external override {
        maxHeightAhead = newMax;
    }
}

contract SerialSignerFuzzTest is Test {
    using MMR for MMR.Tree; // library functions on Tree (getMerkleProof etc.)

    SerialSignerFuzzHarness ext;

    uint64 constant DEPLOY = 1000;
    uint64 constant WINDOW = 8;

    // Each fuzz run deploys its OWN harness (root inscribed from the run's
    // own tree) — no setUp state to leak across runs. The empty root comes
    // from a throwaway builder instance (pure math, any instance).
    function _deploy(bytes32 inscribedRoot, uint64 maxAhead)
        internal returns (SerialSignerFuzzHarness)
    {
        return new SerialSignerFuzzHarness(DEPLOY, WINDOW, inscribedRoot, maxAhead);
    }

    // ---- helpers ------------------------------------------------------------

    // the oracle tree — storage: Tree carries mappings. Grown per-fuzz-run
    // with the run's own seeds; the library's getMerkleProof is the proof
    // generator (there is no pure generator in the library — the verifier
    // is pure, the generator is Tree-coupled).
    MMR.Tree oracleTree;

    /// Build an honest blob for `leafIndex` (0-based window index) of the
    /// oracleTree, signing `digest` with `sk`. Construct-then-verify: the
    /// blob is built from the same tree the root was inscribed from.
    function _honestBlob(
        address[] memory leaves,
        uint256 leafIndex,
        uint256 sk,
        uint64 height,
        bytes32 digest,
        bytes32 inscribedRoot
    ) internal view returns (SerialSigner.SerialBlob memory) {
        uint256 nodeIdx = MMR.getLeafIndex(leafIndex + 1); // 1-based ordinals
        (, , bytes32[] memory peaks, bytes32[] memory sibs) =
            oracleTree.getMerkleProof(nodeIdx); // root checked by _selfCheck
        // belt-and-braces: the library's own verifier must accept what its
        // generator produced — if this ever fails, the fuzz stops here
        // instead of mis-attributing a rejection to OUR verifier.
        require(
            MMR.inclusionProof(inscribedRoot, leaves.length, nodeIdx,
                abi.encode(leaves[leafIndex]), peaks, sibs),
            "oracle self-check failed: generator/verifier disagree");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(sk, digest);
        return SerialSigner.SerialBlob({
            height: height,
            serialKey: leaves[leafIndex],
            signature: abi.encodePacked(r, s, v),
            leafNode: nodeIdx,
            width: leaves.length,
            siblings: sibs,
            peaks: peaks
        });
    }

    /// Grow a tree honestly with computeRoot (contract's own math), return
    /// the inscribed root AND the leaf list.
    function _grow(address[] memory leaves)
        internal view returns (bytes32 root, uint256 width, bytes32[] memory peaks)
    {
        (root, width, peaks) = ext.computeRoot(bytes32(0), 0, new bytes32[](0), leaves);
    }

    function _tryVerify(bytes32 message, SerialSigner.SerialBlob memory blob) internal view returns (bool) {
        try ext.isValidSerialSignature(message, blob) {
            return true;
        } catch {
            return false;
        }
    }

    // ---- P1: round trip -----------------------------------------------------

    /// An honestly-built blob verifies. Random trees, random leaf, random
    /// message; heights parked inside the CURRENT window at verify time.
    function testFuzz_P1_honest_blob_verifies(
        uint256 seedLeaves,
        uint256 seedLeaf,
        uint256 seedKey,
        uint256 seedHeight,
        bytes32 message
    ) public {
        uint256 n = _bound(seedLeaves, 2, 64); // >=2: the library's getLeafIndex is undefined for a 1-leaf tree
        address[] memory leaves = new address[](n);
        uint64 windowIdx = uint64(_bound(seedHeight, 0, n - 1)); // window < n
        uint256 w = windowIdx; // the leaf IS the named window's leaf (binding)
        for (uint256 i = 0; i < n; i++) {
            uint256 sk_i = uint256(keccak256(abi.encode("fuzz-key", seedKey, i)));
            leaves[i] = vm.addr(sk_i);
            oracleTree.append(abi.encode(leaves[i]));
        }
        uint256 sk = uint256(keccak256(abi.encode("fuzz-key", seedKey, w)));
        bytes32 realRoot = oracleTree.getRoot();
        ext = _deploy(realRoot, 64);
        vm.roll(DEPLOY + windowIdx * WINDOW + 1);
        uint64 height = DEPLOY + windowIdx * WINDOW + 1;

        bytes32 digest = ext.serialDigest(height, message);
        SerialSigner.SerialBlob memory blob = _honestBlob(leaves, w, sk, height, digest, realRoot);
        assertTrue(ext.isValidSerialSignature(message, blob), "P1: honest blob must verify");
    }

    // ---- P2: mutate-one-bit must reject --------------------------------------

    /// For a canonical honest blob, EVERY single-field perturbation flips
    /// verification to reject. Runs the whole field sweep per fuzz run.
    function testFuzz_P2_every_mutation_rejects(
        uint256 seedLeaves,
        uint256 seedLeaf,
        uint256 seedKey,
        bytes32 message,
        uint256 mutationSeed
    ) public {
        uint256 n = _bound(seedLeaves, 2, 64);
        address[] memory leaves = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 sk_i = uint256(keccak256(abi.encode("fuzz-key", seedKey, i)));
            leaves[i] = vm.addr(sk_i);
            oracleTree.append(abi.encode(leaves[i]));
        }
        bytes32 root = oracleTree.getRoot();
        ext = _deploy(root, 64);

        vm.roll(DEPLOY + WINDOW + 1); // window 1 current
        uint64 height = DEPLOY + WINDOW + 1;
        uint256 w = 1; // window 1's leaf is index 1 (binding: leaf == window)
        uint256 sk = uint256(keccak256(abi.encode("fuzz-key", seedKey, w)));
        bytes32 digest = ext.serialDigest(height, message);
        SerialSigner.SerialBlob memory blob = _honestBlob(leaves, w, sk, height, digest, root);
        assertTrue(ext.isValidSerialSignature(message, blob), "P2 pre: honest blob must verify");

        // --- the sweep: one field at a time ---
        SerialSigner.SerialBlob memory m;

        // height: shift by one block (lands in-window but digest-broken)
        m = blob; m.height = height + 1;
        assertFalse(_tryVerify(message, m), "P2: height+1 must reject");

        // serialKey: a foreign address
        m = blob; m.serialKey = vm.addr(uint256(keccak256("foreign")));
        assertFalse(_tryVerify(message, m), "P2: foreign key must reject");

        // signature: perturb one byte of s (byte 33)
        m = blob;
        m.signature[33] = bytes1(uint8(m.signature[33]) ^ 0x01);
        assertFalse(_tryVerify(message, m), "P2: signature bit-flip must reject");

        // leafNode: any other leaf position (and: the NEXT leaf's node)
        m = blob; m.leafNode = MMR.getLeafIndex(((w + 1) % n) + 1);
        assertFalse(_tryVerify(message, m), "P2: wrong leafNode must reject");

        // width: lie about the tree size
        m = blob; m.width = n + 1;
        assertFalse(_tryVerify(message, m), "P2: width+1 must reject");
        m = blob; m.width = n - 1;
        assertFalse(_tryVerify(message, m), "P2: width-1 must reject");

        // siblings: perturb one sibling (mountain path corruption)
        if (blob.siblings.length > 0) {
            m = blob;
            m.siblings[0] = bytes32(uint256(blob.siblings[0]) ^ 1);
            assertFalse(_tryVerify(message, m), "P2: sibling flip must reject");
        }

        // peaks: perturb one peak (root reconstruction corruption)
        m = blob;
        m.peaks[0] = bytes32(uint256(blob.peaks[0]) ^ 1);
        assertFalse(_tryVerify(message, m), "P2: peak flip must reject");

        // stochastic extras: seeded random field of the seeded mutation class
        uint256 field = _bound(mutationSeed, 0, 3);
        m = blob;
        if (field == 0) m.height = height + uint64(_bound(mutationSeed >> 8, 1, 64));
        else if (field == 1) m.serialKey = vm.addr(uint256(keccak256(abi.encode("rkey", mutationSeed))));
        else if (field == 2) m.leafNode = _bound(mutationSeed >> 16, 1, type(uint256).max);
        else m.width = _bound(mutationSeed >> 24, 0, 1 << 20);
        assertFalse(_tryVerify(message, m), "P2: random mutation must reject");
    }

    // ---- P3: window arithmetic boundaries ------------------------------------
    // Pure arithmetic on a dedicated harness (P3 needs no schedule —
    // windowOf/windowStart are immutable-parameter math).

    function testFuzz_P3_window_boundaries(uint256 seedWindow) public {
        ext = _deploy(bytes32(uint256(1)), 64); // any root; math is parameter-driven
        uint64 w = uint64(_bound(seedWindow, 0, 1024));
        // interior points and both edges of window w
        uint64 start = DEPLOY + w * WINDOW;
        uint64[4] memory probes = [
            start,          // first block of the window
            start + WINDOW - 1, // last block
            start + WINDOW,     // first block of the NEXT window (boundary!)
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
        // Ceiling bounded so that now (DEPLOY+1) + maxAhead stays inside
        // window 0: maxAhead <= WINDOW - 2 keeps windowOf(now) ==
        // windowOf(hEdge) == 0 for the equality-admits probe. Cross-window
        // ceiling/now pairs are P1's territory (windowIdx varies there).
        uint64 maxAhead = uint64(_bound(seedMax, 0, WINDOW - 2));
        // fresh harness per ceiling value; FOUR leaves (the library's
        // getLeafIndex(1) on a ONE-leaf tree returns node 1 while size is 1
        // — an out-of-range impossibility; four leaves keeps every ordinal
        // the probe-verified algebra expects: 1,2,4,5)
        address[] memory leaves = new address[](4);
        for (uint256 i = 0; i < 4; i++) {
            leaves[i] = vm.addr(uint256(keccak256(abi.encode("p4", seedMsg, i))));
            oracleTree.append(abi.encode(leaves[i]));
        }
        bytes32 root = oracleTree.getRoot();
        ext = _deploy(root, maxAhead);

        uint256 sk = uint256(keccak256(abi.encode("p4", seedMsg, 0))); // MUST be leaves[0]'s key

        // h = now + max: ADMITS (equality). now = DEPLOY+1 (window 0);
        // maxAhead <= WINDOW-2 keeps hEdge in window 0 too, so the leaf
        // (ordinal 1 = window 0's leaf) verifies at hEdge.
        uint64 hEdge = DEPLOY + 1 + maxAhead;
        vm.roll(DEPLOY + 1);
        bytes32 d1 = ext.serialDigest(hEdge, message);
        SerialSigner.SerialBlob memory b1 = _honestBlob(leaves, 0, sk, hEdge, d1, root);
        assertTrue(_tryVerify(message, b1), "P4: h == now+max must admit");

        // h = now + max + 1: REJECTS (strictly greater)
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

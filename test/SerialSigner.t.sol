// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {SerialSigner} from "../src/SerialSigner.sol";
import {SerialRootBuilder} from "../src/SerialRootBuilder.sol";
import {SerialWitness} from "./SerialWitness.sol";

/*
  Protocol tests for the SerialSigner abstract contract — the vessel is
  the bare skeleton: one abstract inheritance, one reachability shim.

  THE TREE:
    leaf hash   = keccak256( keccak256( abi.encode(["address"], [addr]) ) )
    branch hash = keccak256( concat( sorted(a, b) ) )
    root        = the single top hash of the fixed-order level fold

  A schedule's width is a power of two; the blob's leafIndex is 0-based.

  Strategy: build a tree of message keys with SerialWitness (the oracle),
  deploy the skeleton against it, then test every method's contract —
  including the assassins. Wiring tests live in the SuccessionWallet suite.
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

    /// @dev Test-only direct root setter: emulates the full-generation
    ///      inscription path without going through the fold.
    function exposedSetRoot(bytes32 root) external {
        serialRoot = root;
    }
}

contract SerialSignerTest is Test {
    SerialSignerSkeleton ext;

    // key schedule: 16 leaf keys (a power of two), deterministic
    uint256 constant N_KEYS = 16;
    uint64 constant WINDOW = 8;
    uint64 constant MAX_AHEAD = 4; // initial ceiling for tests
    uint64 constant DEPLOY = 1000;

    address[] keys;
    SerialWitness witness;

    function setUp() public {
        // build the tree: leaf i = key for window i
        for (uint64 i = 0; i < N_KEYS; i++) {
            uint256 sk = uint256(keccak256(abi.encode("serial-key", i)));
            keys.push(vm.addr(sk));
        }
        witness = new SerialWitness(keys);
        ext = new SerialSignerSkeleton(
            DEPLOY,               // deployHeight
            WINDOW,              // stride
            witness.root(),       // inscribed root
            MAX_AHEAD            // initial ceiling
        );

        // park the chain inside window 3
        vm.roll(DEPLOY + 3 * WINDOW + 2);
    }

    // ------------------------------------------------------------------
    // Helper: forge a signed SerialBlob for window i, using the oracle tree
    // ------------------------------------------------------------------

    function _blobFor(
        uint64 window,
        bytes32 message,
        uint64 heightOverride
    ) internal returns (SerialSigner.SerialBlob memory) {
        return _blobForWithTree(window, message, heightOverride, witness.width(), witness);
    }

    function _blobForWithTree(
        uint64 window,
        bytes32 message,
        uint64 heightOverride,
        uint256 treeWidth,
        SerialWitness tree
    ) internal view returns (SerialSigner.SerialBlob memory) {
        uint256 sk = uint256(keccak256(abi.encode("serial-key", window)));
        uint64 height = heightOverride == 0 ? DEPLOY + window * WINDOW + 1 : heightOverride;

        bytes32 digest = ext.serialDigest(height, message);
        (, bytes32[] memory sibs) = tree.proof(window); // leafIndex == window (0-based)

        (uint8 v, bytes32 r, bytes32 s) = vm.sign(sk, digest);
        return SerialSigner.SerialBlob(
            height, vm.addr(sk), abi.encodePacked(r, s, v),
            window, treeWidth, sibs
        );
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
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, 0);
        assertTrue(ext.isValidSerialSignature(message, blob), "valid signature");
    }

    // --- ceiling ---

    function test_ceiling_admits_height_within_max_ahead() public {
        bytes32 message = keccak256("please-sign");
        uint64 now_ = DEPLOY + 3 * WINDOW + 2;
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, now_ + MAX_AHEAD);
        assertTrue(ext.isValidSerialSignature(message, blob), "ceiling admits at limit");
    }

    function test_ceiling_reverts_height_beyond_max_ahead() public {
        bytes32 message = keccak256("please-sign");
        uint64 now_ = DEPLOY + 3 * WINDOW + 2;
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, now_ + MAX_AHEAD + 1);
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, blob);
    }

    function test_tightenedCeiling_killsPendingBlob() public {
        bytes32 message = keccak256("please-sign");
        uint64 now_ = DEPLOY + 3 * WINDOW + 2;
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, now_ + MAX_AHEAD);
        ext.setMaxHeightAhead(0);
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, blob);
    }

    function test_raisedCeiling_admitsFormerlyRejectedBlob() public {
        bytes32 message = keccak256("please-sign");
        uint64 now_ = DEPLOY + 3 * WINDOW + 2;
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, now_ + MAX_AHEAD + 1);
        ext.setMaxHeightAhead(MAX_AHEAD + 1);
        assertTrue(ext.isValidSerialSignature(message, blob), "raised ceiling admits");
    }

    function test_zero_ceiling_admits_current_height_only() public {
        bytes32 message = keccak256("please-sign");
        uint64 now_ = DEPLOY + 3 * WINDOW + 2;
        SerialSigner.SerialBlob memory ahead = _blobFor(3, message, now_ + 1);
        ext.setMaxHeightAhead(0);
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, ahead);

        SerialSigner.SerialBlob memory atNow = _blobFor(3, message, now_);
        assertTrue(ext.isValidSerialSignature(message, atNow), "height == now verifies at ceiling 0");
    }

    // --- the leaf-window binding ---

    /// THE LEAF-WINDOW WEDGE: membership alone admits any schedule key. The
    /// binding clause is blob.leafIndex == windowOf(blob.height): the key
    /// that signs for window i must be exactly window i's key. Expired keys
    /// expire.
    function test_oldwindow_key_signs_current_height_reverts() public {
        uint256 expiredSk = uint256(keccak256(abi.encode("serial-key", 1)));
        address expiredKey = vm.addr(expiredSk);

        uint64 nowHeight = DEPLOY + 3 * WINDOW + 2;
        bytes32 hostile = keccak256("hostile: pay the attacker");
        bytes32 digest = ext.serialDigest(nowHeight, hostile);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(expiredSk, digest);

        (, bytes32[] memory sibs) = witness.proof(1); // the expired key's leaf
        SerialSigner.SerialBlob memory blob = SerialSigner.SerialBlob(
            nowHeight, expiredKey, abi.encodePacked(r, s, v), 1, N_KEYS, sibs);

        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(hostile, blob);
    }

    function test_correct_window_leaf_still_verifies_after_binding() public {
        bytes32 message = keccak256("honest after binding");
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, 0);
        assertTrue(ext.isValidSerialSignature(message, blob), "honest path survives the binding");
    }

    function test_stale_window_reverts() public {
        bytes32 message = keccak256("please-sign");
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, DEPLOY + 3 * WINDOW + 1);
        vm.roll(DEPLOY + 5 * WINDOW + 1);
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, blob);
    }

    function test_future_window_reverts() public {
        bytes32 message = keccak256("please-sign");
        SerialSigner.SerialBlob memory blob = _blobFor(7, message, DEPLOY + 7 * WINDOW + 1);
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, blob);
    }

    function test_wrongSigner_correctDigest_reverts() public {
        // Everything in the blob is honest -- right height, right window,
        // right leafIndex, right width, right siblings, right serialKey --
        // except the signature was made by a private key that is NOT the
        // schedule key. ECDSA.recover returns the foreign key's address,
        // which does not equal blob.serialKey, so the verifier must revert.
        bytes32 message = keccak256("please-sign");
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, 0);

        uint256 foreignSk = uint256(keccak256(abi.encode("not-a-serial-key")));
        address foreign = vm.addr(foreignSk);
        assertTrue(foreign != blob.serialKey, "fixture sanity: foreign key differs");
        assertTrue(foreign != vm.addr(uint256(keccak256(abi.encode("serial-key", 3)))), "fixture sanity: not the window key");

        (uint8 v, bytes32 r, bytes32 s) = vm.sign(foreignSk, ext.serialDigest(blob.height, message));
        blob.signature = abi.encodePacked(r, s, v);

        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, blob);
    }

    function test_wrong_signer_reverts() public {
        bytes32 message = keccak256("please-sign");
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, 0);
        blob.serialKey = vm.addr(0xBADBAD);
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, blob);
    }

    function test_replayed_message_new_height_reverts() public {
        bytes32 message = keccak256("please-sign");
        SerialSigner.SerialBlob memory blob = _blobFor(3, message, 0);
        assertTrue(ext.isValidSerialSignature(message, blob), "pre-replay sanity");
        vm.roll(DEPLOY + 4 * WINDOW + 1);
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        ext.isValidSerialSignature(message, blob);
    }

    // --- canonicality: what the ERC states as consensus ---

    function test_order_is_load_bearing() public {
        // the same addresses folded in a different block order must give a
        // different root — leaves fold in schedule order.
        address[] memory ordered = new address[](8);
        address[] memory scrambled = new address[](8);
        for (uint64 i = 0; i < 8; i++) {
            ordered[i] = address(uint160(uint256(keccak256(abi.encode("order-key", i)))));
            scrambled[i] = ordered[i];
        }
        // The branch hash is commutative, so swapping two siblings inside
        // one pair does not change the root; order is load-bearing between
        // blocks. Swap leaves 0 and 2.
        (scrambled[0], scrambled[2]) = (scrambled[2], scrambled[0]);
        SerialRootBuilder b = new SerialRootBuilder();
        bytes32 rootOrdered = b.computeRoot(_hashLeaves(ordered));
        bytes32 rootScrambled = b.computeRoot(_hashLeaves(scrambled));
        assertTrue(rootOrdered != rootScrambled, "order changed the root");
    }

    function test_leaf_packing_is_load_bearing() public pure {
        // the leaf hash is the DOUBLE keccak of abi.encode(address); a
        // builder using one keccak, or encodePacked's 20 bytes, cannot
        // match the contract's leaf.
        address a = address(0x1234);
        bytes32 right = keccak256(abi.encodePacked(keccak256(abi.encode(a))));
        bytes32 wrongSingle = keccak256(abi.encode(a));
        bytes32 wrongPacked = keccak256(abi.encodePacked(a));
        assertTrue(right != wrongSingle && right != wrongPacked, "leaf recipe is load-bearing");
    }

    // --- constructor guards ---

    function test_zero_stride_reverts() public {
        vm.expectRevert(SerialSigner.ZeroValidityWindow.selector);
        new SerialSignerSkeleton(DEPLOY, 0, bytes32(0), 0);
    }

    // ------------------------------------------------------------------
    // computeRoot — the reference construction (pure; deployment + renewal)
    // ------------------------------------------------------------------

    function test_computeRoot_birth_builds_tree_from_addresses() public {
        SerialRootBuilder b = new SerialRootBuilder();
        address[] memory addrs = new address[](N_KEYS);
        for (uint64 i = 0; i < N_KEYS; i++) {
            addrs[i] = address(uint160(uint256(keccak256(abi.encode("serial-key", i)))));
        }
        bytes32 root = b.computeRoot(_hashLeaves(addrs));
        assertTrue(root != bytes32(0), "root computed");
    }

    function test_computeRoot_rejects_non_power_of_two() public {
        SerialRootBuilder b = new SerialRootBuilder();
        address[] memory addrs = new address[](6);
        bytes32[] memory leaves = new bytes32[](6);
        for (uint256 i = 0; i < 6; i++) leaves[i] = keccak256(abi.encode(address(uint160(i + 1))));
        vm.expectRevert(bytes("SerialRootBuilder: width must be a power of two"));
        b.computeRoot(leaves);
    }

    function test_computeRoot_rejects_empty() public {
        SerialRootBuilder b = new SerialRootBuilder();
        vm.expectRevert(bytes("SerialRootBuilder: empty schedule"));
        b.computeRoot(new bytes32[](0));
    }

    function test_verifyMinedArtifact() public {
        SerialRootBuilder b = new SerialRootBuilder();
        address[] memory addrs = new address[](8);
        for (uint256 i = 0; i < 8; i++) {
            addrs[i] = address(uint160(uint256(keccak256(abi.encode("mine-key", i)))));
        }
        bytes32 root = b.computeRoot(_hashLeaves(addrs));
        assertTrue(b.verifyMinedArtifact(root, 8, addrs), "claims fold to the root");
        assertFalse(b.verifyMinedArtifact(bytes32(uint256(1)), 8, addrs), "wrong root refuses");
    }

    // ------------------------------------------------------------------
    // Large-scale build: offline, gas-free
    // ------------------------------------------------------------------

    uint256 constant BIG_N = 1024; // a power of two
    uint64 constant BIG_PROVE_WINDOW = 256;

    function test_large_scale_offline_build_and_validate() public {
        address[] memory bigKeys = new address[](BIG_N);
        for (uint256 i = 0; i < BIG_N; i++) {
            bigKeys[i] = vm.addr(uint256(keccak256(abi.encode("big-serial-key", i))));
        }
        SerialRootBuilder b = new SerialRootBuilder();
        bytes32 root = b.computeRoot(_hashLeaves(bigKeys));

        SerialWitness bigWitness = new SerialWitness(bigKeys);
        assertEq(bigWitness.root(), root, "witness == computeRoot");

        SerialSignerSkeleton big = new SerialSignerSkeleton(1000, 8, root, MAX_AHEAD);

        bytes32 message = keccak256("login-challenge");
        uint64 height = 1000 + BIG_PROVE_WINDOW * 8 + 1;
        bytes32 digest = big.serialDigest(height, message);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(
            uint256(keccak256(abi.encode("big-serial-key", BIG_PROVE_WINDOW))),
            digest
        );
        (, bytes32[] memory sibs) = bigWitness.proof(BIG_PROVE_WINDOW);

        SerialSigner.SerialBlob memory blob = SerialSigner.SerialBlob(
            height, bigKeys[BIG_PROVE_WINDOW], abi.encodePacked(r, s, v),
            BIG_PROVE_WINDOW, BIG_N, sibs);

        vm.roll(1000 + BIG_PROVE_WINDOW * 8 + 3);
        assertTrue(big.isValidSerialSignature(message, blob), "large-scale validate");

        // one wrong byte anywhere in the package dies
        blob.siblings[0] = bytes32(uint256(1));
        vm.expectRevert(SerialSigner.BadBlobFormat.selector);
        big.isValidSerialSignature(message, blob);
    }

    // ------------------------------------------------------------------

    function _hashLeaves(address[] memory a) internal pure returns (bytes32[] memory h) {
        h = new bytes32[](a.length);
        for (uint256 i = 0; i < a.length; i++) {
            h[i] = keccak256(abi.encodePacked(keccak256(abi.encode(a[i]))));
        }
    }
}

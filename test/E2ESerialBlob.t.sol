// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {SerialSigner} from "../src/SerialSigner.sol";
import {SuccessionWallet} from "../src/SuccessionWallet.sol";

/*
  E2E — the JS library's blobs, validated by the contract's verifier.

  The fixture test/fixtures/e2e-blobs.json is written by
  succession-library-js/bench-e2e-blobs.mjs. It holds the same message signed
  at the same height by BOTH pipelines (serialSignPersonal — the simple one —
  and serialSignPersonalFast — the fast one), plus the schedule root and the
  constants (deploy, validityWindow, height, message).

  This test deploys SuccessionWallet with that root at the fixture's deploy
  height, rolls to the signing height, and asserts that
  isValidSerialSignature accepts BOTH blobs — the fast one and the slow one —
  and that both decode to the same blob struct.
*/

contract E2ESerialBlobTest is Test {
    struct Blob {
        uint64 height;
        address serialKey;
        bytes signature;
        uint256 leafIndex;
        uint256 width;
        bytes32[] siblings;
    }

    function _load() internal view returns (string memory) {
        // the fixture sits beside the test: test/fixtures/e2e-blobs.json
        return vm.readFile("test/fixtures/e2e-blobs.json");
    }

    function _blob(string memory json, string memory key) internal view returns (Blob memory b) {
        string memory p = string.concat(".", key);
        b.height = uint64(vm.parseJsonUint(json, string.concat(p, ".height")));
        b.leafIndex = vm.parseJsonUint(json, string.concat(p, ".leafIndex"));
        b.width = vm.parseJsonUint(json, string.concat(p, ".width"));
        b.serialKey = vm.parseJsonAddress(json, string.concat(p, ".serialKey"));
        b.signature = vm.parseJsonBytes(json, string.concat(p, ".signature"));
        b.siblings = vm.parseJsonBytes32Array(json, string.concat(p, ".siblings"));
    }

    function test_e2e_fast_and_slow_blobs_verify() public {
        string memory json = _load();

        uint256 deploy = vm.parseJsonUint(json, ".deploy");
        uint256 vw = vm.parseJsonUint(json, ".validityWindow");
        uint256 height = vm.parseJsonUint(json, ".height");
        bytes32 root = vm.parseJsonBytes32(json, ".root");
        bytes32 message = vm.parseJsonBytes32(json, ".message");

        // scheduleOrigin is the deploy block the schedule was mined at
        // (an explicit parameter now — not block.number).
        vm.roll(deploy);
        SuccessionWallet w = new SuccessionWallet(
            address(0x22), address(this), 0, bytes32(0), uint64(deploy), uint32(deploy), uint64(deploy), uint64(vw), uint256(vm.parseJsonUint(json, ".width")), root, 50400);

        // The height the fixture signed at.
        vm.roll(height);

        Blob memory slow = _blob(json, "slow");
        Blob memory fast = _blob(json, "fast");

        // Both blobs are the same struct.
        assertEq(fast.height, slow.height, "height");
        assertEq(fast.leafIndex, slow.leafIndex, "leafIndex");
        assertEq(fast.width, slow.width, "width");
        assertEq(fast.serialKey, slow.serialKey, "serialKey");
        assertEq(fast.signature, slow.signature, "signature");
        assertEq(fast.siblings.length, slow.siblings.length, "siblings length");
        for (uint256 i = 0; i < slow.siblings.length; i++)
            assertEq(fast.siblings[i], slow.siblings[i], "sibling");

        // The contract's verifier accepts both.
        SerialSigner.SerialBlob memory sb =
            SerialSigner.SerialBlob(slow.height, slow.serialKey, slow.signature, slow.leafIndex, slow.width, slow.siblings);
        SerialSigner.SerialBlob memory fb =
            SerialSigner.SerialBlob(fast.height, fast.serialKey, fast.signature, fast.leafIndex, fast.width, fast.siblings);

        assertTrue(w.isValidSerialSignature(message, sb), "slow blob verifies");
        assertTrue(w.isValidSerialSignature(message, fb), "fast blob verifies");
    }
}

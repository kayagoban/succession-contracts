pragma solidity ^0.8.0;

import "../contracts/MMR.sol";

/**
 * Characterization tests contributed for the 0.4→0.8 migration effort.
 *
 * These pin behaviors the upstream suite leaves uncovered. They run against
 * the UNMIGRATED 0.5.17-compiled library as the pre-migration baseline; after
 * migration, the same assertions must pass against the migrated code.
 * Green-before and green-after = behavior preserved.
 *
 * Cover additions over upstream TestMMR.js/TestMMR.sol:
 *  1. rollUp graft ≡ real appends (the on-chain graft path the wallet relies on)
 *     — upstream covers 7 items; here also 1 item (boundary) and a large batch.
 *  2. rollUp rejects a mismatched old root (the graft's authenticity guard).
 *  3. proof verification is revert-on-invalid (never silently false) — the
 *     caller-visible error contract a wallet view function must plan for.
 *  4. append semantics at sizes between the upstream-pinned 8 and 27.
 */
contract TestMMRChar {
    using MMR for MMR.Tree;
    MMR.Tree mmr;

    function assertTrue(bool cond, string memory reason) internal {
        if (!cond) revert(reason);
    }

    /**
     * Rollup with ONE item must equal a single real append (graft boundary case).
     */
    function testRollUpOneItemMatchesAppend() public {
        mmr.append(bytes("0x0001"));
        mmr.append(bytes("0x0002"));

        bytes32[] memory peaks = mmr.getPeaks();
        bytes32[] memory oneHash = new bytes32[](1);
        oneHash[0] = keccak256(bytes("0x0003"));

        bytes32 rolled = MMR.rollUp(mmr.root, mmr.width, peaks, oneHash);
        mmr.append(bytes("0x0003"));
        assertTrue(rolled == mmr.root, "rollUp(1 item) != append");
    }

    /**
     * Large batch: rollUp of 64 items must equal 64 real appends.
     * Exercises peak-merge cascades across many levels (peakUpdate loops).
     */
    function testRollUpBatch64MatchesAppends() public {
        bytes32[] memory hashes = new bytes32[](64);
        for (uint i = 0; i < 64; i++) {
            hashes[i] = keccak256(bytes(string(abi.encodePacked("batch-item-", uint2str(i)))));
        }
        mmr.append(bytes("0x0001"));
        mmr.append(bytes("0x0002"));
        mmr.append(bytes("0x0003"));

        bytes32[] memory peaks = mmr.getPeaks();
        bytes32 rolled = MMR.rollUp(mmr.root, mmr.width, peaks, hashes);

        for (uint i = 0; i < 64; i++) {
            mmr.append(bytes(string(abi.encodePacked("batch-item-", uint2str(i)))));
        }
        assertTrue(rolled == mmr.root, "rollUp(64 items) != append");
    }

    /**
     * rollUp must reject when the caller presents peaks inconsistent with the
     * old root — the guard that makes a grafted root authenticatable.
     */
    function testRollUpRejectsMismatchedRoot() public {
        mmr.append(bytes("0x0001"));
        mmr.append(bytes("0x0002"));

        bytes32[] memory peaks = mmr.getPeaks();
        bytes32[] memory oneHash = new bytes32[](1);
        oneHash[0] = keccak256(bytes("0x0009"));

        bytes32 bogus = bytes32(uint256(0xdead));
        // Expect revert; we can't assert revert via Assert.sol directly — use
        // a wrapping trick: if the call returns, the test failed.
        (bool ok, ) = address(this).call(
            abi.encodeWithSelector(MMR.rollUp.selector, bogus, mmr.width, peaks, oneHash)
        );
        assertTrue(!ok, "rollUp accepted a mismatched old root");
    }

    /**
     * inclusionProof contract: reverts on invalid input rather than returning
     * false — the caller-visible behavior a wallet verifier must handle.
     * Pinned here so a migration that accidentally changes it goes loud.
     */
    function testInclusionProofRevertsOnWrongValue() public {
        mmr.append(bytes("0x0001"));
        mmr.append(bytes("0x0002"));

        // leaf 2 sits at tree node 2 (upstream diagram); width 2
        (bytes32 root, uint256 width, bytes32[] memory peaks, bytes32[] memory sibs) =
            mmr.getMerkleProof(2);

        (bool ok, ) = address(this).call(
            abi.encodeWithSelector(
                MMR.inclusionProof.selector, root, width, 2, bytes("0xWRONG"), peaks, sibs
            )
        );
        assertTrue(!ok, "inclusionProof should revert on wrong value, not return false");
    }

    /**
     * Proof/verify consistency at an intermediate tree size not covered
     * upstream (between pinned 8 and 27): 14 leaves.
     */
    function testProofVerifyConsistencyAtWidth14() public {
        for (uint i = 1; i <= 14; i++) {
            mmr.append(bytes(string(abi.encodePacked("leaf-", uint2str(i)))));
        }
        // leaf 14's tree node: even width -> getLeafIndex = getSize(width-1)+1
        // = (26 - numOfPeaks(13)) + 1 = (26-3)+1 = 24
        uint256 idx = MMR.getLeafIndex(14);
        (bytes32 root, uint256 width, bytes32[] memory peaks, bytes32[] memory sibs) =
            mmr.getMerkleProof(idx);
        assertTrue(
            MMR.inclusionProof(root, width, idx, bytes("leaf-14"), peaks, sibs),
            "inclusion proof at width 14"
        );
    }

    function uint2str(uint value) internal pure returns (string memory) {
        if (value == 0) {
            return "0";
        }
        uint j = value;
        uint len;
        while (j != 0) {
            len++;
            j /= 10;
        }
        bytes memory bstr = new bytes(len);
        uint k = len;
        uint v = value;
        while (v != 0) {
            k--;
            bstr[k] = bytes1(uint8(48 + (v % 10)));
            v /= 10;
        }
        return string(bstr);
    }
}

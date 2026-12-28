// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * SerialRootBuilder — the schedule tree's reference fold.
 *
 * THE VANILLA MERKLE TREE (the MMR is retired, Dec 28 2026):
 *   leaf hash   = keccak256( keccak256( abi.encode(["address"], [addr]) ) )
 *                 (the OZ StandardMerkleTree standardLeafHash — a DOUBLE keccak)
 *   branch hash = keccak256( concat( sorted(a, b) ) )
 *                 (the OZ standardNodeHash — the pair is ordered by value)
 *   root        = the single top hash of the fixed-order level-by-level fold
 *
 * A schedule's width is a POWER OF TWO (ruling 1): the tree is perfect, the
 * fold is one fixed-order pass, and a width that is not a power of two is
 * refused. There is no width 0 (ruling 3: a wallet cannot be deployed
 * without a functioning serial root) and no incremental path (ruling 4: a
 * schedule is mined whole; a longer one is re-mined and replaced).
 *
 * Verification is OZ `MerkleProof.verify(siblings, root, leaf)` — the leaf
 * is the double-keccak hash of the address.
 */
contract SerialRootBuilder {
    /// @notice Reference root construction: fold a schedule's leaf hashes
    ///         (the double-keccak leaf hash of each address, in schedule
    ///         order) into the single root. Pure; callable by anyone; no
    ///         storage read or write.
    ///
    /// This is the ONE implementation of schedule-tree folding. The plugin
    /// uses it off-chain (eth_call, zero gas) for deployment and renewal,
    /// and independent implementers reproduce THIS function's output
    /// bit-for-bit — the off-chain builder's correctness is checked against
    /// it, never trusted apart from it.
    ///
    /// The leaf hashes are passed IN already hashed (the recipe lives in the
    /// off-chain merkle/tree.js, pinned by the spike vectors) so the
    /// fold here is purely the branch hash and the fixed-order pairing.
    function computeRoot(
        bytes32[] memory leafHashes
    ) public pure returns (bytes32 root) {
        uint256 n = leafHashes.length;
        require(n > 0, "SerialRootBuilder: empty schedule");
        require((n & (n - 1)) == 0, "SerialRootBuilder: width must be a power of two");

        bytes32[] memory level = leafHashes;
        while (level.length > 1) {
            uint256 pairs = level.length / 2;
            bytes32[] memory next = new bytes32[](pairs);
            for (uint256 i = 0; i < pairs; i++) {
                next[i] = _nodeHash(level[2 * i], level[2 * i + 1]);
            }
            level = next;
        }
        return level[0];
    }

    /// @dev The branch hash: keccak256(concat(sorted(a, b))) — the sorted
    ///      pair, the OZ standardNodeHash / Hashes.commutativeKeccak256.
    function _nodeHash(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    // ------------------------------------------------------------------------
    // THE SPOT-CHECK (view-only — the "show them how"): check a mined
    // artifact WITHOUT trusting the miner. The miner claims: "these
    // addresses are the leaves of my xpub". On-chain we cannot derive
    // BIP-32 — but we can do the CHEAP half of the check: re-fold the
    // claimed leaves and compare roots. Cryptographic membership is thus
    // verified; only the HD linkage (xpub -> leaf i) stays the miner's
    // word — which is why the off-chain helper pairs it with a
    // verifyParentNode cross-check on the first N leaves against the device.
    // ------------------------------------------------------------------------
    function verifyMinedArtifact(
        bytes32 claimedRoot,
        uint256 claimedWidth,
        address[] calldata claimedLeaves
    ) external pure returns (bool) {
        if (claimedLeaves.length == 0) return false; // no width 0 (ruling 3)
        if (claimedLeaves.length != claimedWidth) return false;

        bytes32[] memory leafHashes = new bytes32[](claimedLeaves.length);
        for (uint256 i = 0; i < claimedLeaves.length; i++) {
            leafHashes[i] = keccak256(abi.encodePacked(keccak256(abi.encode(claimedLeaves[i]))));
        }
        return computeRoot(leafHashes) == claimedRoot;
    }
}

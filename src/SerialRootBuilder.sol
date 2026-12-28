// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * SerialRootBuilder — the schedule tree's reference fold.
 *
 *   leaf hash   = keccak256( keccak256( abi.encode(["address"], [addr]) ) )
 *   branch hash = keccak256( concat( sorted(a, b) ) )    (the pair is ordered by value)
 *   root        = the single top hash of the fixed-order level-by-level fold
 *
 * A schedule's width is a power of two: the tree is perfect and the fold is
 * one fixed-order pass. Width 0 is refused, and a schedule is always folded
 * whole — a longer one is re-mined and replaced, never extended.
 *
 * Verification is OZ `MerkleProof.verify(siblings, root, leaf)`, where the
 * leaf is the double-keccak hash of the address.
 */
contract SerialRootBuilder {
    /// @notice Reference root construction: fold a schedule's leaf hashes
    ///         (the double-keccak leaf hash of each address, in schedule
    ///         order) into the single root. Pure; callable by anyone; no
    ///         storage read or write.
    ///
    /// This is the ONE implementation of schedule-tree folding: off-chain
    /// callers (eth_call, zero gas) and independent implementers reproduce
    /// this function's output bit-for-bit.
    ///
    /// The leaf hashes are passed IN already hashed, so the fold here is
    /// purely the branch hash and the fixed-order pairing.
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
    // THE SPOT-CHECK (view-only): check a mined artifact without trusting
    // the miner. The chain cannot derive BIP-32, but it can re-fold the
    // claimed leaves and compare roots — membership is verified; the HD
    // linkage (xpub -> leaf i) stays the miner's word, which the off-chain
    // helper pairs with a verifyParentNode cross-check on the device.
    // ------------------------------------------------------------------------
    function verifyMinedArtifact(
        bytes32 claimedRoot,
        uint256 claimedWidth,
        address[] calldata claimedLeaves
    ) external pure returns (bool) {
        if (claimedLeaves.length == 0) return false;
        if (claimedLeaves.length != claimedWidth) return false;

        bytes32[] memory leafHashes = new bytes32[](claimedLeaves.length);
        for (uint256 i = 0; i < claimedLeaves.length; i++) {
            leafHashes[i] = keccak256(abi.encodePacked(keccak256(abi.encode(claimedLeaves[i]))));
        }
        return computeRoot(leafHashes) == claimedRoot;
    }
}

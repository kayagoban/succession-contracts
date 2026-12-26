// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;


import {MMR} from "solidity-mmr/MMR.sol";

abstract contract SerialRootBuilder {
    /* Public utility functions - 
     * computeRoot
     * emptyRoot
     * verifyMinedArtifact
     *****************************/ 

    /**
     * @notice Reference root construction: fold schedule addresses onto
     * the schedule tree, returning the full (root, width, peaks) state.
     * Pure; callable by anyone; no storage read or write.
     *
     * This is the ONE implementation of schedule-tree folding. The
     * plugin uses it off-chain (eth_call, zero gas) for both deployment and
     * renewal: deployment feeds the empty-tree seed, renewal feeds the
     * current (root, width, peaks) state, and each call's output feeds
     * the next (chunked batches for large schedules). Independent
     * implementers reproduce THIS function's output bit-for-bit —
     * the off-chain builder's correctness is checked against it, never
     * trusted apart from it.
     *
     * Addresses arrive in window order (the schedule's append order).
     * Leaf value is abi.encode(address) — the packing convention is
     * owned here, so off-chain code never re-decides it.
     */
    function computeRoot(
        bytes32 root,
        uint256 width,
        bytes32[] calldata peaks,
        address[] calldata newAddresses
    ) public pure returns (bytes32 newRoot, uint256 newWidth, bytes32[] memory newPeaks) {
        bytes32[] memory newLeafHashes = new bytes32[](newAddresses.length);
        for (uint256 i = 0; i < newAddresses.length; i++) {
            newLeafHashes[i] = keccak256(abi.encode(newAddresses[i]));
        }
        // Deployment seed: the empty tree's canonical self-root (peakBagging(0, [])),
        // defined HERE so callers pass zeros and it just works. rollUp's
        // root-consistency check would otherwise demand the caller know it.
        if (width == 0) root = emptyRoot();

        // Simulate the library's own fold (peakUpdate per append) so the
        // full state triple comes back — rollUp alone returns only the root.
        bytes32[255] memory peakMap = MMR.peaksToPeakMap(width, peaks);
        uint256 w = width;
        for (uint256 i = 0; i < newLeafHashes.length; i++) {
            peakMap = MMR.peakUpdate(w, peakMap, newLeafHashes[i]);
            w++;
        }
        newWidth = w;
        newPeaks = MMR.peakMapToPeaks(w, peakMap);
        newRoot = MMR.peakBagging(w, newPeaks);
        return (newRoot, newWidth, newPeaks);
    }

    /// @notice The canonical root of the empty schedule tree — the seed
    ///         every deployment computation starts from. Derived, not configured.
    function emptyRoot() public pure returns (bytes32) {
        bytes32[] memory noPeaks = new bytes32[](0);
        return MMR.peakBagging(0, noPeaks);
    }

    // ------------------------------------------------------------------------
    // THE SPOT-CHECK (view-only — the "show them how"): check a mined
    // artifact WITHOUT trusting the miner. The miner claims: "these
    // addresses are the leaves of my xpub". On-chain we cannot derive
    // BIP-32 — but we can do the CHEAP half of the check: re-fold the
    // claimed leaves through the inherited computeRoot and compare roots.
    // Cryptographic membership is thus verified; only the HD linkage
    // (xpub -> leaf i) stays the miner's word — which is exactly why the
    // off-chain helper pairs it with a verifyParentNode cross-check on
    // the first N leaves against the DEVICE before mass derivation.
    //
    // ------------------------------------------------------------------------
    function verifyMinedArtifact(
        bytes32 claimedRoot,
        uint256 claimedWidth,
        bytes32[] calldata claimedPeaks,
        address[] calldata claimedLeaves
    ) external view returns (bool) {
        if (claimedLeaves.length == 0) return claimedRoot == emptyRoot() && claimedWidth == 0;
        // computeRoot takes CALDATA peaks; in a view fn we can only carve
        // calldata slices from our OWN arguments. We do have one genuine
        // bytes32[] calldata here: claimedPeaks. The fold with width 0
        // DISCARDS the incoming peaks (it re-seeds from emptyRoot), so any
        // slice works — claimedPeaks[:0] is the honest "no peaks".
        bytes32[] calldata noPeaks = claimedPeaks[:0];
        (bytes32 root, uint256 width, ) = computeRoot(emptyRoot(), 0, noPeaks, claimedLeaves);
        return root == claimedRoot && width == claimedWidth;
        // NOTE (honest limit): peaks are NOT accepted as an axiom here — the
        // fold rebuilds from the canonical empty tree, so this check verifies
        // a WHOLE-TREE artifact (fresh deployment shape). Continuing a
        // miner's peaks (the GRAFT shape) is the renewal path's business
        // (transactWithGraftedRoot), whose staleness guard already refuses
        // a stale artifact on-chain.
    }
}

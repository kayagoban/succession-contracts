// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MMR} from "solidity-mmr/MMR.sol";

// Witness tree: appends the plugin's schedule addresses through the
// library's own append() (the ground-truth road) and exposes the proof
// material the smoke net needs: (peaks, siblings, root, width) for any
// leaf ordinal. Purely a testnet instrument for the plugin_root_maker
// branch; it plays the role the plugin's client-side MMR will play when
// the renewal flow lands (open implementation question, not smuggled).

contract SerialWitness {
    using MMR for MMR.Tree;
    MMR.Tree tree;

    constructor(address[] memory addresses) {
        for (uint256 i = 0; i < addresses.length; i++) {
            tree.append(abi.encode(addresses[i]));
        }
    }

    function root() external view returns (bytes32) { return tree.getRoot(); }
    function width() external view returns (uint256) { return tree.width; }

    /// Proof material for schedule window w (leaf ordinal w+1, 1-based):
    /// returns (leafNode, siblings) — the caller pairs them with the
    /// contract-side peaks it already carries in the blob.
    function proof(uint256 ordinal) external view returns (uint256 leafNode, bytes32[] memory siblings, bytes32[] memory peaks) {
        uint256 nodeIdx = MMR.getLeafIndex(ordinal);
        (, , peaks, siblings) = tree.getMerkleProof(nodeIdx);
        return (nodeIdx, siblings, peaks);
    }
}

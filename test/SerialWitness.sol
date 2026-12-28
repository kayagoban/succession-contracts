// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// Witness tree: a small testnet instrument that holds a schedule's leaf
// hashes and exposes the proof material the smoke net needs: (leafIndex,
// siblings, root, width) for any leaf index. The vanilla dialect:
//   leaf hash   = keccak256( keccak256( abi.encode(["address"], [addr]) ) )
//   branch hash = keccak256( concat( sorted(a, b) ) )
//   root        = the single top hash of the fixed-order level fold
// It plays the role the plugin's merkle/slice.js plays off-chain.

contract SerialWitness {
    bytes32 public root;
    uint256 public width;
    uint256 public levels;
    // levels[node] arrays: grid[l][i] is the node at height l, index i.
    bytes32[][] private grid;

    function leafHash(address a) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(keccak256(abi.encode(a))));
    }

    function nodeHash(bytes32 a, bytes32 b) public pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    constructor(address[] memory addresses) {
        require(addresses.length > 0, "witness: empty");
        require((addresses.length & (addresses.length - 1)) == 0, "witness: width must be a power of two");
        width = addresses.length;
        grid = new bytes32[][](1);
        grid[0] = new bytes32[](width);
        for (uint256 i = 0; i < width; i++) grid[0][i] = leafHash(addresses[i]);
        uint256 l = 0;
        while (grid[l].length > 1) {
            uint256 n = grid[l].length / 2;
            grid.push(new bytes32[](n));
            for (uint256 i = 0; i < n; i++) grid[l + 1][i] = nodeHash(grid[l][2 * i], grid[l][2 * i + 1]);
            l++;
        }
        levels = l;
        root = grid[l][0];
    }

    /// Proof material for leafIndex (0-based): the bottom-up sibling array.
    function proof(uint256 leafIndex) external view returns (uint256, bytes32[] memory) {
        require(leafIndex < width, "witness: leafIndex outside width");
        bytes32[] memory siblings = new bytes32[](levels);
        uint256 idx = leafIndex;
        for (uint256 l = 0; l < levels; l++) {
            siblings[l] = grid[l][idx ^ 1];
            idx >>= 1;
        }
        return (leafIndex, siblings);
    }
}

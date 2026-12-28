// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {MerkleProof} from "openzeppelin-contracts/contracts/utils/cryptography/MerkleProof.sol";

// Spike: pin the vanilla-Merkle hashing conventions against the JS side.
// OZ @openzeppelin/merkle-tree v1.0.8:
//   leaf = keccak256( keccak256( abi.encode(types, value) ) )   (StandardMerkleTree)
//   node = keccak256( concat( sorted(a,b) ) )                  (standardNodeHash)
//   the sort is by BigInt value of the 32-byte words.
contract VanillaSpike is Test {
    function leafHash(address a) internal pure returns (bytes32 h) {
        bytes32 inner = keccak256(abi.encode(a));
        h = keccak256(abi.encodePacked(inner));
    }

    function nodeHash(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        (bytes32 x, bytes32 y) = a < b ? (a, b) : (b, a);
        return keccak256(abi.encodePacked(x, y));
    }

    function fold(bytes32[] memory leaves) internal pure returns (bytes32) {
        bytes32[] memory level = leaves;
        while (level.length > 1) {
            bytes32[] memory next = new bytes32[](level.length / 2);
            for (uint256 i = 0; i < level.length; i += 2) {
                next[i / 2] = nodeHash(level[i], level[i + 1]);
            }
            level = next;
        }
        return level[0];
    }

    function addrOf(uint256 i) internal pure returns (address) {
        return address(uint160(i)); // 0x...0001, 0x...0002, ...
    }

    function test_leafFactory() public pure {
        require(leafHash(addrOf(1)) == 0xb5d9d894133a730aa651ef62d26b0ffa846233c74177a591a4a896adfda97d22, "leaf0");
    }

    function test_root4() public pure {
        bytes32[] memory ls = new bytes32[](4);
        for (uint256 i = 0; i < 4; i++) ls[i] = leafHash(addrOf(i + 1));
        require(fold(ls) == 0xdca6f975b6d7a3d3b98d819fb95b2fc8992b72c224f1cca759fa3370957e29be, "root4");
    }

    function test_root8() public pure {
        bytes32[] memory ls = new bytes32[](8);
        for (uint256 i = 0; i < 8; i++) ls[i] = leafHash(addrOf(i + 1));
        require(fold(ls) == 0x618dd8bf0203e08a9406a8b8ce08937f7ddbfd2ed13230b1e3ea2b3d63d462c8, "root8");
    }

    function test_root16() public pure {
        bytes32[] memory ls = new bytes32[](16);
        for (uint256 i = 0; i < 16; i++) ls[i] = leafHash(addrOf(i + 1));
        require(fold(ls) == 0xd6265bd38e38186a74cb764915048f921b645c387923f5503103bc5a13a61e69, "root16");
    }


    function test_ozMerkleProofVerifies() public pure {
        // OZ proof for leaf index 0 of the 8-leaf tree (sortLeaves false).
        bytes32[] memory proof = new bytes32[](3);
        proof[0] = 0x1ab0c6948a275349ae45a06aad66a8bd65ac18074615d53676c09b67809099e0;
        proof[1] = 0x4ade9dd0b7697e91d2ea0b16f6c27805fc07b11e169a931b0d5457ccb32eb77c;
        proof[2] = 0xc7b0db460f21fea85dfcc34702a10d4546cd390f1c3d2b3cfff0cec1c8d544cf;
        bytes32 root = 0x618dd8bf0203e08a9406a8b8ce08937f7ddbfd2ed13230b1e3ea2b3d63d462c8;
        require(MerkleProof.verify(proof, root, leafHash(addrOf(1))), "oz verify leaf0");
        require(!MerkleProof.verify(proof, root, leafHash(addrOf(2))), "wrong leaf must not verify");
    }

    function test_root2048() public pure {
        bytes32[] memory ls = new bytes32[](2048);
        for (uint256 i = 0; i < 2048; i++) ls[i] = leafHash(addrOf(i + 1));
        require(fold(ls) == 0xb182cab0419d27daa0d543d1e6b1e390e9aaa9e5bb61ccf24a595741b5f11515, "root2048");
    }
}

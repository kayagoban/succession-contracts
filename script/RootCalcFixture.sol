// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {SerialRootBuilder} from "../src/SerialRootBuilder.sol";

/// Fixture calculator for the integration-test schedule: the contract's
/// own computeRoot folds the mined fixture addresses (blessed message
/// lane, mnemonic-derived) into the single vanilla root.
/// Run with  forge test --match-contract FixtureRootCalc -vv
/// and paste the logged root into the fixture file. Not part of the net.
contract RootCalcFixture is SerialRootBuilder, Test {
    function calc() public view {
        address[8] memory addrs = [
            0x92dC076fD7de702324e7b952DEe6C421d96aa150,
            0x54bc7b5aFcc6175D11D61c02482f42691427E570,
            0x13aDeA3ad302C8bd6472b2b3dfDbA338941Ca254,
            0xA060E7763Fa8cd1F1187CE85f78F1dDcC936F73b,
            0xd0E1F148f5a175483B33b2A63913e5140da13613,
            0x27B18c995F601f235CCECeeCF864BcC73caeF331,
            0xcDb9010d2cb065284c3e537932A4cA69a33743b4,
            0xd36E77eBEb4fC54aB3a5871d8F8e5041E9801755
        ];
        bytes32[] memory leafHashes = new bytes32[](8);
        for (uint256 i = 0; i < 8; i++) {
            leafHashes[i] = keccak256(abi.encodePacked(keccak256(abi.encode(addrs[i]))));
        }
        bytes32 root = computeRoot(leafHashes);
        console2.log("ROOT");
        console2.logBytes32(root);
        console2.log("WIDTH", uint256(8));
    }
}

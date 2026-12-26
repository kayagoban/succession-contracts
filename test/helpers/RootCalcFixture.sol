// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {SerialRootBuilder} from "../../src/SerialRootBuilder.sol";

/// Fixture calculator for the integration-test schedule: the contract's
/// own computeRoot folds the mined fixture addresses (blessed message
/// lane, mnemonic-derived) into (root, width, peaks). Run with
///   forge test --match-contract FixtureRootCalcTest -vv
/// and paste the logged triple into the fixture file. Not part of the net.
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
        address[] memory list = new address[](8);
        for (uint256 i = 0; i < 8; i++) list[i] = addrs[i];
        (bytes32 root, uint256 width, bytes32[] memory peaks) = this.computeRoot(bytes32(0), 0, new bytes32[](0), list);
        console2.log("ROOT");
        console2.logBytes32(root);
        console2.log("WIDTH", width);
        console2.log("PEAKS_COUNT", peaks.length);
        for (uint256 i = 0; i < peaks.length; i++) {
            console2.logBytes32(peaks[i]);
        }
    }
}

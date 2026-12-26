// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {RootCalcFixture} from "./helpers/RootCalcFixture.sol";

/// One-shot fixture calculator: prints the schedule root for the mined
/// integration fixture (8 addresses, blessed message lane). Run with
///   forge test --match-contract FixtureRootCalc -vv
/// Copy the logged triple into the fixture file. Not part of the net.
contract FixtureRootCalcTest is Test {
    function test_print_fixture_root() public {
        new RootCalcFixture().calc();
    }
}
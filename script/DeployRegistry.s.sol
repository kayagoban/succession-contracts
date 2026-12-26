// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {SuccessionRegistry} from "../src/SuccessionRegistry.sol";

/// @title DeployRegistry — the minimal bring-up script.
///
/// Deploys one SuccessionRegistry and prints its address. That is the
/// whole job: the registry is the system's front door — the contract a
/// wallet funder calls createWallet() on, and the SerialRootBuilder that can
/// compute and verify schedule roots on-chain from deployment. With the
/// registry in place the system is ready for use: wallets are then deployed
/// through createWallet(), each funded by its wallet funder and carrying its
/// mined schedule.
///
/// What this script deliberately does NOT do:
///   - no wallet creation. Deployment belongs to a wallet funder acting for a
///     specific first signer, funding a specific mined schedule. The
///     registry deployer is not that wallet funder and mints no keys.
///   - no schedule work. The root is computed (computeRoot, free via
///     eth_call on the registry itself) when someone is actually
///     deploying a wallet, not before there is one.
///
/// Usage:
///   forge script script/DeployRegistry.s.sol \
///     --rpc-url $RPC_URL --broadcast -vvvv
///
/// (Simulation only — omit --broadcast — to see the address it would
/// get on the target chain.)
contract DeployRegistry is Script {
    function run() external returns (address registryAddress) {
        vm.startBroadcast();

        SuccessionRegistry registry = new SuccessionRegistry();
        registryAddress = address(registry);

        vm.stopBroadcast();

        console2.log("REGISTRY_ADDRESS", registryAddress);
        console2.log("Ready for use: wallet funders may now call createWallet() on it.");
    }
}

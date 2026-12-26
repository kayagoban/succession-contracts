// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SerialWallet} from "../src/SerialWallet.sol";

/// @title Refueler — integration-test target for the refuel-during-transact story.
/// @notice Whatever the wallet delivers here during its transact() external
///         call is bounced straight back to the wallet, modeling a dapp
///         interaction that replenishes the wallet mid-transaction.
///         Mirrors the unit-suite Replenisher (test/SerialWallet.t.sol).
contract Refueler {
    SerialWallet immutable wallet;

    constructor(SerialWallet w) {
        wallet = w;
    }

    receive() external payable {
        payable(address(wallet)).call{value: msg.value}("");
    }
}

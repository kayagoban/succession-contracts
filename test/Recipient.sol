// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Recipient — test target for external-contract calls.
/// @notice Minimal contract the wallet can call through transact().
contract Recipient {
    uint256 public count;

    event Called(address indexed from, uint256 value, bytes data);

    /// @notice Increments the counter; records the call.
    function ping() external payable {
        count++;
        emit Called(msg.sender, msg.value, msg.data);
    }

    /// @notice Always reverts; used to test failed inner calls.
    function boom() external payable {
        revert("boom");
    }

    /// @notice Refuses plain value transfers; pushes tests toward
    ///         explicit calldata calls.
    receive() external payable {
        revert("no receive");
    }
}

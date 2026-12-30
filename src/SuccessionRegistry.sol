// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
  ============================================================================
  SUCCESSION REGISTRY

  Allows HDPath capable wallets to find their SucessorWallet contract. 
  
  Send walletOf the address created by the HDPath m/44'/60'/0'/0/0

  And it also implements ERC-XXXX as a SerialRootBuilder.

  Because we had to put it somewhere.

  ============================================================================
*/

import {SuccessionWallet} from "./SuccessionWallet.sol";
import {SerialRootBuilder} from "./SerialRootBuilder.sol";

contract SuccessionRegistry is SerialRootBuilder {
    /// @notice creator's address => wallet contract address.
    mapping(address => address) public walletOf;

    error WalletAlreadyExists(address wallet);
    error DisallowedDeletion();

    /// @notice Deploys a wallet and records it under the funder's address
    ///         (the caller). The caller is a wallet funder: it may be
    ///         anyone with gas (the funding wallet, the founder, a
    ///         web page), because ownership follows the signer, not the
    ///         wallet funder. One live wallet per funder.
    function createWallet(
        address firstSigner,   // the seat at m/44'/60'/235711'/0/<hdPathIndex>
        uint256 stipend,       // delivery gas money handed to each successor key
        uint64 hdPathIndex,    // the named deploy seat x — the block the client read
        uint64 scheduleOrigin, // the block at which the schedule begins
        uint64 validityWindow, // blocks a message signature stays valid
        uint256 scheduleWidth, // leaf-count of the mined schedule tree
        bytes32 scheduleRoot,  // vanilla Merkle root over the whole mined schedule
        uint64 maxHeightAhead  // initial ceiling (blocks ahead of now)
    ) external payable returns (address) {
        address existing = walletOf[msg.sender];
        if (existing != address(0)) revert WalletAlreadyExists(existing);

        // The wallet funder funds the deployment: the stipend due to signer 0
        // rides this call (plus anything else the wallet funder wishes to seed
        // the treasury with). The constructor pays signer 0 from it. The
        // mined schedule rides alongside: the wallet is deployed complete,
        // its message-key tree inscribed from the first block.
        SuccessionWallet w = (new SuccessionWallet){value: msg.value}(
            firstSigner, msg.sender, stipend, hdPathIndex, scheduleOrigin,
            validityWindow, scheduleWidth, scheduleRoot, maxHeightAhead);
        walletOf[msg.sender] = address(w);
        return address(w);
    }

    function removeWallet(
        address registryKey
    ) external {
        if (walletOf[registryKey] != msg.sender) revert DisallowedDeletion(); 
        delete walletOf[registryKey];
    }
    

}

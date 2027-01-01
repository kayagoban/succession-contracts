// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
  ============================================================================
  SUCCESSION REGISTRY

  Allows HDPath capable wallets to find their SucessorWallet contract. 
  
  Send walletOf the registry key: the address created by the HDPath
  m/44'/60'/0'/0/0 of the mnemonic that owns the wallet. The key is a
  pointer, not a funder — the courier who sends createWallet pays for it.

  And it also implements ERC-XXXX as a SerialRootBuilder.

  Because we had to put it somewhere.

  ============================================================================
*/

import {SuccessionWallet} from "./SuccessionWallet.sol";
import {SerialRootBuilder} from "./SerialRootBuilder.sol";

contract SuccessionRegistry is SerialRootBuilder {
    /// @notice registry key => wallet contract address.
    ///         The key is the pointer: the address derived at the canonical
    ///         Ethereum HDPath m/44'/60'/0'/0/0 from the mnemonic that owns
    ///         the wallet's keys. It funds nothing — whoever sends the
    ///         createWallet transaction pays (the courier); the key only
    ///         locates the wallet on the registry.
    mapping(address => address) public walletOf;

    error WalletAlreadyExists(address wallet);
    error DisallowedDeletion();

    /// @notice Deploys a wallet and records it under the explicit registry
    ///         key (the pointer address — the wallet's mnemonic at
    ///         m/44'/60'/0'/0/0). The caller (msg.sender) is the courier:
    ///         it pays and signs the transaction but is NOT the registry
    ///         key. One live wallet per registry key.
    function createWallet(
        address registryKey,   // the pointer: the mnemonic's m/44'/60'/0'/0/0 address
        address firstSigner,   // the first key in the committed list
        uint256 stipend,       // delivery gas money handed to each successor key
        bytes32 transactionRoot, // commits to every key this wallet will ever use
        uint64 hdPathIndex,    // the named deploy seat x — the block the client read
        uint32 blockOrigin,    // the block height read at deployment — the family segment
        uint64 scheduleOrigin, // the block at which the schedule begins
        uint64 validityWindow, // blocks a message signature stays valid
        uint256 scheduleWidth, // leaf-count of the mined schedule tree
        bytes32 scheduleRoot,  // vanilla Merkle root over the whole mined schedule
        uint64 maxHeightAhead  // initial ceiling (blocks ahead of now)
    ) external payable returns (address) {
        address existing = walletOf[registryKey];
        if (existing != address(0)) revert WalletAlreadyExists(existing);

        // The courier funds the deployment: the stipend due to signer 0
        // rides this call (plus anything else the courier wishes to seed
        // the treasury with). The constructor pays signer 0 from it. The
        // mined schedule rides alongside: the wallet is deployed complete,
        // its message-key tree inscribed from the first block.
        SuccessionWallet w = (new SuccessionWallet){value: msg.value}(
            firstSigner, registryKey, stipend, transactionRoot, hdPathIndex,
            blockOrigin, scheduleOrigin, validityWindow, scheduleWidth,
            scheduleRoot, maxHeightAhead);
        walletOf[registryKey] = address(w);
        return address(w);
    }

    function removeWallet(
        address registryKey
    ) external {
        if (walletOf[registryKey] != msg.sender) revert DisallowedDeletion(); 
        delete walletOf[registryKey];
    }
    

}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
  * ============================================================================
  * SUCCESSION WALLET
  *    
  * Implements both SerialWallet (ERC-XXXX) and SerialSigner (ERC-XXXX).
  *
  * Extra behavior: SuccessorWallet is deployed through a registry.  
  * scrape() drains the treasury and deletes the registry entry.
  * scrape() does not remove ERC20 tokens. 
  ============================================================================
*/

import "./SuccessionRegistry.sol";
import "./SerialWallet.sol";
import "./SerialSigner.sol";

contract SuccessionWallet is SerialWallet, SerialSigner {

    address immutable registry;    // msg.sender at deployment
    address immutable registryKey; // the pointer: the registry's lookup entry (mnemonic m/44'/60'/0'/0/0)

    constructor(
        address firstSigner,   // first key in the committed list
        address registryKey_,  // the registry's lookup entry: the pointer (mnemonic's m/44'/60'/0'/0/0)
        uint256 stipend_,      // delivery gas money handed to each successor key
        bytes32 transactionRoot_, // commits to every key this wallet will ever use
        uint64 hdPathIndex_,   // the named deploy seat x — the block the
                               // client read before drafting the deploy
        uint32 blockOrigin_,   // the block height read at deployment — the
                               // family segment of the derivation
        uint64 scheduleOrigin_,// the block at which the schedule begins
        uint64 validityWindow_,// blocks a message signature stays valid
                               // (chosen per chain so the window holds
                               // the same wall-clock seconds everywhere)
        uint256 scheduleWidth_,// leaf-count of the mined schedule tree
        bytes32 scheduleRoot_, // vanilla Merkle root over the whole mined schedule
        uint64 maxHeightAhead_ // initial ceiling: how far ahead of
                               // the current block a message may name
                               // its height (blocks)
    ) payable SerialWallet(firstSigner, transactionRoot_, stipend_, blockOrigin_)
        SerialSigner(
            scheduleOrigin_, // the block at which the schedule begins
            validityWindow_,
            scheduleRoot_,
            maxHeightAhead_
        )
    {
        scheduleWidth = scheduleWidth_;
        registry = msg.sender;
        registryKey = registryKey_;
    }

    /// @notice scrape all ether from the wallet, then delete the
    /// registry line — exit and unregister in one atomic stroke.
    /// Overrides the sovereign base exit by widening it with the
    /// registry bookkeeping the wallet is deployed with.
    function scrape(
        address to
    ) external override {
        if (msg.sender != signer) revert NotAllowedSigner();
        SuccessionRegistry(registry).removeWallet(registryKey);
        payable(to).transfer(address(this).balance);
    }

    /// @notice Raise or lower the message-height ceiling. The wallet's
    ///         own authority (the same door that spends) guards the
    ///         change: single value, single act, read at verification,
    ///         so the change binds every blob presented afterward.
    function setMaxHeightAhead(uint64 newMax) external override {
        if (msg.sender != signer) revert NotAllowedSigner();
        maxHeightAhead = newMax;
    }

}

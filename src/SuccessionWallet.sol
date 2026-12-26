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

    address immutable registry;    // msg.sender at birth
    address immutable registryKey; // the first signer

    constructor(
        address firstSigner,   // first signer AND registered owner
        uint256 stipend_,      // delivery gas money handed to each successor key
        uint64 validityWindow_,// blocks a message signature stays valid
                               // (chosen per chain so the window holds
                               // the same wall-clock seconds everywhere)
        uint256 scheduleWidth_,// leaf-count of the mined schedule tree
        bytes32 scheduleRoot_, // MMR root over the whole mined schedule
        uint64 maxHeightAhead_ // break-glass default: how far ahead of
                               // the current block a message may name
                               // its height (blocks)
    ) payable SerialWallet(firstSigner, stipend_)
        SerialSigner(
            uint64(block.number), // birthHeight: deployment IS window 0's
                                  // opening (settled ruling)
            validityWindow_,
            scheduleRoot_,
            maxHeightAhead_
        )
    {
        scheduleWidth = scheduleWidth_;
        registry = msg.sender;
        registryKey = firstSigner;
    }

    /// @notice scrape all ether from the wallet, then delete the
    /// registry line — exit and unregister in one atomic stroke.
    /// Overrides the sovereign base exit by widening it with the
    /// registry bookkeeping the wallet is born with.
    function scrape(
        address to
    ) external override {
        if (msg.sender != signer) revert NotAllowedSigner();
        SuccessionRegistry(registry).removeWallet(registryKey);
        payable(to).transfer(address(this).balance);
    }

    /// @notice The break-glass: the wallet's own authority (the same
    ///         door that spends) lowers or raises the ceiling on how
    ///         far ahead of the current block a message may name its
    ///         height. Single value, single act; read at verification,
    ///         so the change binds every blob presented afterward.
    function setMaxHeightAhead(uint64 newMax) external override {
        if (msg.sender != signer) revert NotAllowedSigner();
        maxHeightAhead = newMax;
    }

    // --------------------------------------------------------------------
    // transactWithGraftedRoot (piggybacked serialRoot renewal)  
    //
    // A web3 plugin grafts freshly mined addresses onto the 
    // serialRoot off-chain (computeRoot via a SerialRootBuilder).  
    // For simplicity, we made the SuccessorRegistry a SerialRootBuilder.

    /// @notice transact AND install
    ///         an after-graft root.
    /// @param to          payment recipient (as transact)
    /// @param value       payment amount (as transact)
    /// @param data        payment calldata (as transact)
    /// @param nextSigner the fresh signer heir (as transact)
    /// @param scheduleWidth_ leaf-count of the after-graft tree
    /// @param serialRoot_     the after-graft MMR root
    function transactWithGraftedRoot(
        address to,
        uint256 value,
        bytes calldata data,
        address nextSigner,
        uint256 scheduleWidth_,
        bytes32 serialRoot_
    ) external {
        serialRoot = serialRoot_;
        scheduleWidth = scheduleWidth_;
        transact(to, value, data, nextSigner);

    }
}

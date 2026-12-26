// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
  ============================================================================
  SERIAL WALLET

  The die-on-use core: a contract wallet whose keys are deployed and
  retired by their own transactions. Every transact() moves the
  signer to a fresh, device-derived successor. Nothing here knows
  about registries — inherit SerialWallet alone for a sovereign
  wallet, or inherit SuccessionWallet for a registered one.

  Possession is the only authentication: transact() checks
  msg.sender, nothing else. No signature machinery inside.
  ============================================================================
*/

contract SerialWallet {

    /// @notice The signer who can use the wallet right now.
    address public signer;
    /// @notice Index of the current authorized key - m/44'/60'/235711'/0'/n
    uint64 public hdPathIndex;
    /// @notice Delivery gas transferred to each successor
    uint256 public stipend;

    /// @notice The throne has moved. Emitted on every succession — the
    /// wallet's own announcement of a signer change, regardless of which
    /// transaction carried it.
    event SignerIsSeated();

    error UnderFundedWallet();
    error WrongNextSignerHDPath();
    error NotAllowedSigner();
    error SpendCallFailed(address to);

    constructor(
        address initialSigner,   // first signer (path-0 key)
        uint256 stipend_
    ) payable {
        if (msg.value < stipend_) revert UnderFundedWallet();

        signer = initialSigner;
        hdPathIndex = 0;
        stipend = stipend_;

        payable(initialSigner).transfer(stipend);
    }

    function transact(
        address to,
        uint256 value,
        bytes calldata data,
        address nextSigner
    ) public payable {
        if (msg.sender != signer) revert NotAllowedSigner();
        if (nextSigner == signer) revert WrongNextSignerHDPath();

        signer = nextSigner;
        emit SignerIsSeated();

        hdPathIndex = hdPathIndex + 1;

        // The external call must succeed or the whole succession
        // reverts, key included.
        (bool ok, ) = to.call{value: value}(data);
        if (!ok) revert SpendCallFailed(to);

        uint256 balance = address(this).balance;
        if (balance > 0) {
            if (balance >= stipend) {
                payable(nextSigner).transfer(stipend);
            } else {
                payable(nextSigner).transfer(balance);
            }
        }
    }

    function setStipend(uint256 newStipend) external {
        if (msg.sender != signer) revert NotAllowedSigner();
        stipend = newStipend;
    }

    /// @notice drain the wallet's whole balance to a destination.
    /// Sovereign exit: no registry to notify, no line to delete —
    /// the signer holds the door for as long as it holds the seat.
    function scrape(
        address to
    ) external virtual {
        if (msg.sender != signer) revert NotAllowedSigner();
        payable(to).transfer(address(this).balance);
    }

    receive() external payable {}
}

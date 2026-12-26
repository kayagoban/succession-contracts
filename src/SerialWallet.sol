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

    /// @notice Emitted on every succession — the wallet's own announcement 
    /// of a signer change, regardless of which transaction carried it.
    event SignerIsChanged();
    event TransactionFailed(address to);

    error UnderFundedWallet();
    error WrongNextSignerHDPath();
    error NotAllowedSigner();

    /// @notice Gas withheld from the callee so the epilogue (the
    ///         TransactionFailed event) cannot be starved. The callee
    ///         receives everything the frame holds minus this reserve;
    ///         EIP-150's 63/64 cap can only enlarge the reserve, never
    ///         shrink it below this value.
    ///         Sized at 4x the event's known cost (LOG3 = 375 base +
    ///         2x375 topics + 8x32 data bytes = 1,251 gas): the
    ///         multiplier is headroom against a future hard fork
    ///         repricing LOG ops, not padding.
    uint256 constant EPILOGUE_RESERVE = 5_000;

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
        emit SignerIsChanged();

        hdPathIndex = hdPathIndex + 1;

        uint256 balance = address(this).balance;
        if (balance > 0) {
            if (balance >= stipend) {
                payable(nextSigner).transfer(stipend);
            } else {
                payable(nextSigner).transfer(balance);
            }
        }

        // GAS RESERVE FOR THE CARGO'S AFTERMATH. The spend is cargo, not
        // the mission: the rotation stands regardless of how the call
        // fares. The stipend is delivered BEFORE the cargo — the
        // successor is funded no matter what the callee does — so the
        // only epilogue left after the call is the TransactionFailed
        // event, and the reserve exists to guarantee that announcement.
        // A bare to.call{value}(data) forwards ALL remaining gas, and
        // the 63/64 rule leaves our continuation only 1/64 of the
        // original budget — starvation-dependent, not a rule. So the
        // callee is given an explicit budget: everything this frame
        // holds minus a reserve. EIP-150 caps the forward at 63/64 of
        // the available gas, so the reserve can only grow beyond
        // EPILOGUE_RESERVE, never shrink below it: the event cannot be
        // starved, on any chain, by any callee — not even one that
        // burns gas in a loop.
        //
        // SIZING — minimum with repricing headroom, ruled by the
        // holder: maximize the gas the cargo can draw. The event's cost
        // is fixed and knowable: LOG3 = 375 base + 2×375 topics +
        // 8×32 data bytes = 1,251 gas, plus <200 memory-expansion
        // noise. EPILOGUE_RESERVE is 4x that (~5k): the multiplier is
        // headroom against a future hard fork repricing LOG ops, not
        // padding — a minimum-satisfying-but-unpriced reserve would
        // die the day logging is repriced. Named as a constant so the
        // ERC can cite the number and independent implementations can
        // be compared against it.
        bool ok;
        // Copy the cargo's bytes to memory rather than pointing assembly
        // at calldata internals: data.offset in a dynamic-position calldata
        // arg is ABI-tail-relative, and hand-computing that offset inside
        // the parent frame is exactly the kind of arithmetic that silently
        // shifts by a word. abi.decode/memory copy keeps the pointer math
        // in the compiler's hands.
        bytes memory payload = data;
        assembly ("memory-safe") {
            // Forward everything except the aftermath reserve. Guard the
            // subtraction: if the frame somehow arrives here with less
            // gas than the reserve (a gas-starved outer call), sub()
            // would underflow and panic — a zero budget must be legal.
            let g := gas()
            let budget := 0
            if gt(g, EPILOGUE_RESERVE) { budget := sub(g, EPILOGUE_RESERVE) }
            ok := call(budget, to, value, add(payload, 32), mload(payload), 0, 0)
        }

        // The cargo's fate is announced, not enforced: a failed call is
        // a TransactionFailed event, the value stays in the wallet (the
        // callee got nothing), and the succession stands.
        if (!ok) emit TransactionFailed(to);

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

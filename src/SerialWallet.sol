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
    /// @notice The seat's block height — the index of the current authorized
    ///         key in m/44'/60'/235711'/0/<hdPathIndex>. At birth it is the
    ///         named deploy seat x the client read (the block it queried
    ///         before drafting the deploy); at every transact it is the
    ///         rotation's block. Never a count — the chain's clock names the
    ///         seat, so no two wallets from one seed share one.
    uint64 public hdPathIndex;
    /// @notice Delivery gas transferred to each successor
    uint256 public stipend;

    /// @notice Emitted on every succession — the wallet's own announcement 
    /// of a signer change, regardless of which transaction carried it.
    event SignerIsChanged();
    event TransactionIsSuccess(bool success);

    error UnderFundedWallet();
    error WrongNextSignerHDPath();
    error NotAllowedSigner();

    /// @notice Gas withheld from the callee so the epilogue (the
    ///         TransactionIsSuccess event) cannot be starved. The callee
    ///         receives everything the frame holds minus this reserve;
    ///         EIP-150's 63/64 cap can only enlarge the reserve, never
    ///         shrink it below this value.
    ///         Sized at 1.5x the event's known cost (LOG2 = 375 base +
    ///         375 for one topic + 8x32 data bytes = 1,006 gas; 1.5x =
    ///         1,509, rounded to 1,510): the multiplier is headroom
    ///         against a future hard fork repricing LOG ops, not padding.
    uint256 constant EPILOGUE_RESERVE = 1_510;

    constructor(
        address initialSigner,   // first signer (derived at the named seat)
        uint256 stipend_,
        uint64 hdPathIndex_      // the named deploy seat x — the block the
                                 // client read before drafting the deploy;
                                 // the first seat is m/44'/60'/235711'/0/<x>
    ) payable {
        if (msg.value < stipend_) revert UnderFundedWallet();

        signer = initialSigner;
        hdPathIndex = hdPathIndex_;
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

        hdPathIndex = uint64(block.number);

        uint256 balance = address(this).balance;
        if (balance > 0) {
            if (balance >= stipend) {
                payable(nextSigner).transfer(stipend);
            } else {
                payable(nextSigner).transfer(balance);
            }
        }

        // The spend is cargo, not the mission: the rotation stands regardless
        // of how the call fares. The stipend is delivered BEFORE the cargo —
        // the successor is funded no matter what the callee does — so the only
        // epilogue after the call is the TransactionIsSuccess event, and the
        // reserve exists to guarantee that announcement (see EPILOGUE_RESERVE).
        // A bare to.call{value}(data) forwards ALL remaining gas, and the
        // 63/64 rule leaves our continuation only 1/64 of the original budget
        // — starvation-dependent, not a rule. So the callee is given an
        // explicit budget: everything this frame holds minus a reserve.
        // EIP-150 caps the forward at 63/64 of the available gas, so the
        // reserve can only grow beyond EPILOGUE_RESERVE, never shrink below
        // it: the event cannot be starved, on any chain, by any callee — not
        // even one that burns gas in a loop.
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

        emit TransactionIsSuccess(ok);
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

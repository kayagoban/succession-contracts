// A: an independent hand-written clone of the rotation wallet, kept
// deliberately separate from src/: if the wallet's succession behavior
// ever drifts from its own baseline, the differential test names it.
// Semantics mirror SerialWallet.sol exactly — rotation-first, stipend
// before cargo, TransactionIsSuccess event, EPILOGUE_RESERVE.
pragma solidity ^0.8.24;
import {ECDSA} from "../lib/openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
contract WalletA {
    address public signer;
    uint64 public hdPathIndex;
    uint256 public stipend;
    error UnderFundedWallet();
    error WrongNextSignerHDPath();
    error NotAllowedSigner();
    uint256 constant EPILOGUE_RESERVE = 1_510;
    event SignerIsChanged();
    event TransactionIsSuccess(bool success);
    constructor(address initialSigner, uint256 stipend_, uint64 hdPathIndex_) payable {
        if (msg.value < stipend_) revert UnderFundedWallet();
        signer = initialSigner;
        hdPathIndex = hdPathIndex_;
        stipend = stipend_;
        payable(initialSigner).transfer(stipend_);
    }
    function transact(address to, uint256 value, bytes calldata data, address nextSigner) external payable {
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
    function scrape(address to) external {
        if (msg.sender != signer) revert NotAllowedSigner();
        payable(to).transfer(address(this).balance);
    }
    receive() external payable {}
}

// A: SerialWallet WITHOUT ERC-1271 - everything else identical.
// Companion to GasAB.t.sol (kept: the A/B verdict lives in two files).
pragma solidity ^0.8.24;
import {ECDSA} from "../lib/openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
contract WalletA {
    address public signer;
    uint64 public hdPathIndex;
    uint256 public stipend;
    error UnderFundedWallet();
    error WrongNextSignerHDPath();
    error NotAllowedSigner();
    error SpendCallFailed(address to);
    constructor(address initialSigner, uint256 stipend_) payable {
        if (msg.value < stipend_) revert UnderFundedWallet();
        signer = initialSigner;
        hdPathIndex = 0;
        stipend = stipend_;
        payable(initialSigner).transfer(stipend_);
    }
    function transact(address to, uint256 value, bytes calldata data, address nextSigner) external payable {
        if (msg.sender != signer) revert NotAllowedSigner();
        if (nextSigner == signer) revert WrongNextSignerHDPath();
        signer = nextSigner;
        hdPathIndex = hdPathIndex + 1;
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
    function scrape(address to) external {
        if (msg.sender != signer) revert NotAllowedSigner();
        payable(to).transfer(address(this).balance);
    }
    receive() external payable {}
}

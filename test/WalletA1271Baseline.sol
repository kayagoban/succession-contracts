// Baseline twin of SerialWallet: same two doors, written separately,
// so a drift in the production wallet shows up as a disagreement.
pragma solidity ^0.8.24;

import {MerkleProof} from "../lib/openzeppelin-contracts/contracts/utils/cryptography/MerkleProof.sol";

contract WalletA {
    address public signer;
    bytes32 public immutable transactionRoot;
    uint32 public hdPathIndex;
    uint256 public stipend;

    event SignerIsChanged();

    error UnderFundedWallet();
    error NotAllowedSigner();
    error FailedTx(address to);
    error BadProof();

    constructor(address signer_, bytes32 transactionRoot_, uint256 stipend_) payable {
        if (msg.value < stipend_) revert UnderFundedWallet();
        signer = signer_;
        transactionRoot = transactionRoot_;
        stipend = stipend_;
        payable(signer).transfer(stipend);
    }

    function transact(address to, uint256 value, bytes calldata data) external payable {
        if (msg.sender != signer) revert NotAllowedSigner();
        (bool ok, ) = to.call{value: value}(data);
        if (!ok) revert FailedTx(to);
    }

    function lock(address nextSigner, bytes32[] calldata proof) external payable {
        if (msg.sender != signer) revert NotAllowedSigner();
        uint32 next = hdPathIndex + 1;
        bytes32 leaf = keccak256(abi.encodePacked(keccak256(abi.encode(nextSigner)), next));
        if (!MerkleProof.verify(proof, transactionRoot, leaf)) revert BadProof();

        signer = nextSigner;
        hdPathIndex = next;

        uint256 balance = address(this).balance;
        if (balance > 0) {
            if (balance >= stipend) {
                payable(nextSigner).transfer(stipend);
            } else {
                payable(nextSigner).transfer(balance);
            }
        }

        emit SignerIsChanged();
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

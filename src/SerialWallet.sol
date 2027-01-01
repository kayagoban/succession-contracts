// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MerkleProof} from "openzeppelin-contracts/contracts/utils/cryptography/MerkleProof.sol";

contract SerialWallet {

    /// @notice The key allowed to spend right now.
    address public signer;

    /// @notice Commits to every key this wallet will ever use, in order.
    bytes32 public immutable transactionRoot;

    /// @notice Position in the committed list that the current signer holds.
    uint32 public hdPathIndex;

    /// @notice The block height read at deployment — the family segment of the
    ///         derivation, m/44'/60'/235711'/blockOrigin'/<hdPathIndex>, so two
    ///         wallets from one seed cannot share a key.
    uint32 public immutable blockOrigin;

    /// @notice Delivered to each successor so it can afford its own transactions.
    uint256 public stipend;

    event SignerIsChanged();

    error UnderFundedWallet();
    error NotAllowedSigner();
    error FailedTx(address to);
    error BadProof();

    constructor(
        address signer_,
        bytes32 transactionRoot_,
        uint256 stipend_,
        uint32 blockOrigin_
    ) payable {
        if (msg.value < stipend_) revert UnderFundedWallet();

        signer = signer_;
        transactionRoot = transactionRoot_;
        stipend = stipend_;
        blockOrigin = blockOrigin_;

        payable(signer).transfer(stipend);
    }

    // The key stays in charge until its owner hands over. Deliberately cheap:
    // no proof is checked here.
    function transact(
        address to,
        uint256 value,
        bytes calldata data
    ) public payable {
        if (msg.sender != signer) revert NotAllowedSigner();

        (bool ok, ) = to.call{value: value}(data);
        if (!ok) revert FailedTx(to);
    }

    // Hand the wallet to the next key in the committed list. The caller names
    // the successor and proves it sits at the next position in the list.
    function lock(
        address nextSigner,
        bytes32[] calldata proof
    ) public payable {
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

    function scrape(
        address to
    ) external virtual {
        if (msg.sender != signer) revert NotAllowedSigner();
        payable(to).transfer(address(this).balance);
    }

    receive() external payable {}
}

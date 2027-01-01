// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SerialWallet} from "../src/SerialWallet.sol";
import {Recipient} from "./Recipient.sol";

/*
  The wallet's keys are a list committed to by one Merkle root at
  deployment. Each entry is hashed together with its position in the
  list, so a proof says "this key occupies this position" and not just
  "this key is somewhere in the list". After the first key the position
  is the counter hdPathIndex; transact() does not touch the list at all.
*/

contract SerialWalletTest is Test {
    uint256 constant KEYS = 8;

    address firstSigner = vm.addr(0xA11CE);
    address secondSigner = vm.addr(0xB0B);
    address thirdSigner = vm.addr(0xC0C);
    address VICTIM = makeAddr("victim");

    uint256 constant STIPEND = 0.015 ether;
    uint32 constant BLOCK_ORIGIN = 23100000; // the deploy block the client read
    SerialWallet wallet;

    // --- the committed list -------------------------------------------------

    function leafHash(address who, uint256 index) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(keccak256(abi.encode(who)), uint32(index)));
    }

    function nodeHash(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    function keyAt(uint256 index) internal view returns (address) {
        if (index == 0) return firstSigner;
        if (index == 1) return secondSigner;
        if (index == 2) return thirdSigner;
        return vm.addr(uint256(keccak256(abi.encode("key", index))));
    }

    function buildRoot() internal view returns (bytes32) {
        bytes32[] memory level = new bytes32[](KEYS);
        for (uint256 i = 0; i < KEYS; i++) level[i] = leafHash(keyAt(i), i);
        while (level.length > 1) {
            bytes32[] memory next = new bytes32[](level.length / 2);
            for (uint256 j = 0; j < next.length; j++) next[j] = nodeHash(level[2 * j], level[2 * j + 1]);
            level = next;
        }
        return level[0];
    }

    // the sibling path for one leaf: proof[i] is the other half of a pair at level i
    function proofFor(uint256 index) internal view returns (bytes32[] memory proof) {
        uint256 levels = 0;
        for (uint256 n = KEYS; n > 1; n >>= 1) levels++;
        proof = new bytes32[](levels);

        bytes32[] memory level = new bytes32[](KEYS);
        for (uint256 i = 0; i < KEYS; i++) level[i] = leafHash(keyAt(i), i);

        uint256 idx = index;
        for (uint256 l = 0; l < levels; l++) {
            proof[l] = level[idx ^ 1];
            bytes32[] memory next = new bytes32[](level.length / 2);
            for (uint256 j = 0; j < next.length; j++) next[j] = nodeHash(level[2 * j], level[2 * j + 1]);
            level = next;
            idx >>= 1;
        }
    }

    function setUp() public {
        vm.deal(address(this), 10 ether);
        wallet = new SerialWallet{value: STIPEND}(firstSigner, buildRoot(), STIPEND, BLOCK_ORIGIN);
    }

    // ---------------------------------------------------------------------
    // Deployment
    // ---------------------------------------------------------------------

    function test_deploy_fundsFirstSigner() public view {
        assertEq(firstSigner.balance, STIPEND, "first signer holds the stipend");
        assertEq(address(wallet).balance, 0, "no surplus at deployment");
        assertEq(wallet.signer(), firstSigner);
        assertEq(wallet.hdPathIndex(), 0, "first key sits at position 0");
    }

    function test_deploy_storesRoot() public view {
        assertEq(wallet.transactionRoot(), buildRoot());
    }

    // The block height read at deployment is the derivation's family segment:
    // it is stored, immutable, and is not the position counter.
    function test_deploy_storesBlockOrigin() public view {
        assertEq(wallet.blockOrigin(), BLOCK_ORIGIN, "deploy block recorded");
        assertTrue(wallet.blockOrigin() != wallet.hdPathIndex(), "family is not the index");
    }

    // Two wallets deployed from one seed at different blocks carry different
    // family segments, so the same leaf index names different keys.
    function test_blockOrigin_distinguishes_wallets() public {
        SerialWallet a = new SerialWallet{value: STIPEND}(firstSigner, buildRoot(), STIPEND, 100);
        SerialWallet b = new SerialWallet{value: STIPEND}(firstSigner, buildRoot(), STIPEND, 200);
        assertTrue(a.blockOrigin() != b.blockOrigin(), "different families");
    }

    function test_revertIf_underfundedDeploy() public {
        vm.expectRevert(SerialWallet.UnderFundedWallet.selector);
        new SerialWallet{value: 0.001 ether}(firstSigner, buildRoot(), STIPEND, BLOCK_ORIGIN);
    }

    // ---------------------------------------------------------------------
    // transact — the plain spend door
    // ---------------------------------------------------------------------

    function test_transact_movesValue() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0.02 ether, "");

        assertEq(VICTIM.balance, 0.02 ether, "value delivered");
        assertEq(address(wallet).balance, 0.08 ether, "wallet keeps the rest");
    }

    function test_transact_keepsTheSigner() public {
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "");

        assertEq(wallet.signer(), firstSigner, "the key stays in charge");
        assertEq(wallet.hdPathIndex(), 0, "position untouched by a spend");
    }

    function test_transact_callsContract() public {
        Counter counter = new Counter();
        vm.prank(firstSigner);
        wallet.transact(address(counter), 0, abi.encodeCall(Counter.bump, (42)));

        assertEq(counter.last(), 42, "argument arrives intact");
        assertEq(counter.count(), 1, "callee ran");
    }

    function test_revertIf_transact_byStranger() public {
        vm.prank(thirdSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.transact(VICTIM, 0, "");
    }

    function test_revertIf_transact_failsWithTheCallee() public {
        Recipient bomb = new Recipient();
        vm.prank(firstSigner);
        vm.expectRevert(abi.encodeWithSelector(SerialWallet.FailedTx.selector, address(bomb)));
        wallet.transact(address(bomb), 0, abi.encodeCall(Recipient.boom, ()));
    }

    // ---------------------------------------------------------------------
    // lock — the one place the proof is checked
    // ---------------------------------------------------------------------

    function test_lock_handsOverToTheNextKey() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        assertEq(wallet.signer(), secondSigner, "next key takes over");
        assertEq(wallet.hdPathIndex(), 1, "position advanced by one");
    }

    function test_lock_paysTheStipend() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        assertEq(secondSigner.balance, STIPEND, "successor arrives funded");
        assertEq(address(wallet).balance, 0.1 ether - STIPEND, "the rest stays");
    }

    function test_lock_emitsSignerIsChanged() public {
        vm.expectEmit(true, true, true, true, address(wallet));
        emit SerialWallet.SignerIsChanged();
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));
    }

    function test_lock_walksTheListInOrder() public {
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        vm.prank(secondSigner);
        wallet.lock(thirdSigner, proofFor(2));

        assertEq(wallet.signer(), thirdSigner);
        assertEq(wallet.hdPathIndex(), 2, "two steps along the list");
    }

    function test_lock_poorWalletGivesEverything() public {
        vm.deal(address(wallet), 0.001 ether);
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        assertEq(secondSigner.balance, 0.001 ether, "whole balance moves");
        assertEq(address(wallet).balance, 0, "nothing left");
    }

    function test_lock_emptyWalletStillMoves() public {
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        assertEq(secondSigner.balance, 0, "nothing to pay");
        assertEq(wallet.signer(), secondSigner, "the handover still happens");
    }

    function test_revertIf_lock_byStranger() public {
        vm.prank(thirdSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.lock(secondSigner, proofFor(1));
    }

    function test_revertIf_lock_withTheWrongKey() public {
        // a valid proof, but it proves position 2 — not the next position
        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.BadProof.selector);
        wallet.lock(thirdSigner, proofFor(2));
    }

    function test_revertIf_lock_withTheWrongProof() public {
        bytes32[] memory proof = proofFor(1);
        proof[0] = bytes32(uint256(proof[0]) ^ 1);

        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.BadProof.selector);
        wallet.lock(secondSigner, proof);
    }

    function test_revertIf_lock_withAnUnlistedKey() public {
        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.BadProof.selector);
        wallet.lock(VICTIM, proofFor(1));
    }

    function test_revertIf_lock_withAShortProof() public {
        bytes32[] memory proof = new bytes32[](1);

        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.BadProof.selector);
        wallet.lock(secondSigner, proof);
    }

    // after a lock the old key is out and the new one is in

    function test_retiredKeyLosesBothDoors() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.transact(VICTIM, 0, "");

        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.lock(thirdSigner, proofFor(2));
    }

    function test_newKeyOwnsBothDoors() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        vm.prank(secondSigner);
        wallet.transact(VICTIM, 0.01 ether, "");

        assertEq(VICTIM.balance, 0.01 ether, "the new key spends");
    }

    // ---------------------------------------------------------------------
    // Stipend and exit
    // ---------------------------------------------------------------------

    function test_setStipend_byCurrentSigner() public {
        vm.prank(firstSigner);
        wallet.setStipend(0.02 ether);

        assertEq(wallet.stipend(), 0.02 ether);
    }

    function test_revertIf_setStipend_byStranger() public {
        vm.prank(thirdSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.setStipend(0.02 ether);
    }

    function test_scrape_drainsToDestination() public {
        vm.deal(address(wallet), 0.05 ether);
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(VICTIM.balance, 0.05 ether, "whole balance moved");
        assertEq(address(wallet).balance, 0, "emptied");
    }

    function test_revertIf_scrape_byStranger() public {
        vm.deal(address(wallet), 0.05 ether);
        vm.prank(thirdSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.scrape(VICTIM);

        assertEq(address(wallet).balance, 0.05 ether, "trespass left funds alone");
    }

    function test_scrape_followsTheKey() public {
        vm.deal(address(wallet), 0.05 ether);
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        vm.prank(secondSigner);
        wallet.scrape(VICTIM);

        assertEq(address(wallet).balance, 0, "the new key can exit");
    }

    function test_scrape_canRepeat() public {
        vm.deal(address(wallet), 0.05 ether);
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        vm.deal(address(wallet), 0.02 ether);
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(VICTIM.balance, 0.07 ether, "both drains landed");
    }

    function test_receive_acceptsFunding() public {
        vm.deal(VICTIM, 0.01 ether);
        vm.prank(VICTIM);
        (bool ok, ) = address(wallet).call{value: 0.01 ether}("");
        assertTrue(ok, "plain transfer accepted");
        assertEq(address(wallet).balance, 0.01 ether);
    }
}

contract Counter {
    uint256 public count;
    uint256 public last;

    function bump(uint256 n) external payable {
        count++;
        last = n;
    }
}

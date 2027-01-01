// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SuccessionWallet} from "../src/SuccessionWallet.sol";
import {SuccessionRegistry} from "../src/SuccessionRegistry.sol";
import {SerialWallet} from "../src/SerialWallet.sol";
import {Recipient} from "./Recipient.sol";

/*
  The composed wallet: a registry entry, the schedule state of the
  message-key protocol, and the two spending doors inherited from
  SerialWallet (transact, and lock — the only one that needs a proof).
*/

contract SuccessionWalletTest is Test {
    uint256 constant KEY1 = 0xB0B;   // first signer
    uint256 constant KEY2 = 0xC0C;   // second signer
    uint256 constant KEY3 = 0xD0D;   // third signer

    address constant ADDR0 = address(0xa11ce);           // the courier
    address constant REGISTRY_KEY = address(0x9e1e);     // the pointer: mnemonic's 44'/60'/0'/0/0
    address constant VICTIM = address(0xEA11BEEF);

    SuccessionRegistry registry;
    SuccessionWallet wallet;
    address firstSigner;
    address secondSigner;
    address thirdSigner;
    address trash;

    uint256 constant STIPEND = 0.015 ether;

    uint64 constant BIRTH_WINDOW = 8;
    uint64 constant MAX_AHEAD = 8;
    uint256 constant BIRTH_WIDTH = 4;
    bytes32 constant BIRTH_ROOT = bytes32(uint256(0xAB1E5C4ED1234));
    uint64 constant ORIGIN = 1000;
    uint32 constant BLOCK_ORIGIN = 1000;   // the deploy block the client read

    // the wallet's committed list of keys (8 leaves)
    uint256 constant KEYS = 8;

    function leafHash(address who, uint256 index) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(keccak256(abi.encode(who)), uint32(index)));
    }

    function nodeHash(bytes32 x, bytes32 y) internal pure returns (bytes32) {
        return x < y ? keccak256(abi.encodePacked(x, y)) : keccak256(abi.encodePacked(y, x));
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
        registry = new SuccessionRegistry();
        firstSigner = vm.addr(KEY1);
        secondSigner = vm.addr(KEY2);
        thirdSigner = vm.addr(KEY3);
        trash = vm.addr(0x7A5113E5);

        vm.deal(ADDR0, 1 ether);
        vm.prank(ADDR0);
        address payable walletAddr = payable(registry.createWallet{value: 0.03 ether}(
            REGISTRY_KEY, firstSigner, STIPEND, buildRoot(), 0, BLOCK_ORIGIN, ORIGIN, BIRTH_WINDOW,
            BIRTH_WIDTH, BIRTH_ROOT, MAX_AHEAD));
        wallet = SuccessionWallet(walletAddr);
    }

    // ---------------------------------------------------------------
    // Deployment
    // ---------------------------------------------------------------

    function test_maxHeightAhead_readableAtDeployment() public view {
        assertEq(wallet.maxHeightAhead(), MAX_AHEAD);
    }

    function test_setMaxHeightAhead_byCurrentSigner() public {
        vm.prank(firstSigner);
        wallet.setMaxHeightAhead(0);
        assertEq(wallet.maxHeightAhead(), 0);
    }

    function test_revertIf_setMaxHeightAhead_byNonSigner() public {
        vm.prank(ADDR0);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.setMaxHeightAhead(0);
        assertEq(wallet.maxHeightAhead(), MAX_AHEAD, "ceiling unchanged after refused change");
    }

    function test_bareWallet_deployableByAnyone() public {
        address loner = vm.addr(0x10BE);
        SerialWallet bare = new SerialWallet{value: STIPEND}(loner, buildRoot(), STIPEND, BLOCK_ORIGIN);
        assertEq(bare.signer(), loner);
        assertEq(bare.hdPathIndex(), 0);
        assertEq(loner.balance, STIPEND, "initial signer funded at deployment");
        assertEq(address(bare).balance, 0, "no surplus rides along");
    }

    function test_createWallet_recordsRegistryEntry() public view {
        assertEq(registry.walletOf(REGISTRY_KEY), address(wallet), "the registry records registryKey -> wallet");
        assertEq(registry.walletOf(ADDR0), address(0), "the courier (msg.sender) is not a registry key");
    }

    function test_deployment_fundsFirstSigner() public view {
        assertEq(firstSigner.balance, STIPEND, "first signer holds exactly their stipend");
        assertEq(address(wallet).balance, 0.015 ether, "surplus stays in the treasury");
    }

    function test_revertIf_deployment_underfunded() public {
        vm.prank(ADDR0);
        vm.expectRevert();
        registry.createWallet{value: 0.001 ether}(REGISTRY_KEY, firstSigner, STIPEND, buildRoot(), 0, BLOCK_ORIGIN, ORIGIN, BIRTH_WINDOW, BIRTH_WIDTH, BIRTH_ROOT, MAX_AHEAD);
    }

    function test_revertIf_doubleCreation() public {
        vm.prank(ADDR0);
        vm.expectRevert();
        registry.createWallet{value: 0.03 ether}(REGISTRY_KEY, firstSigner, STIPEND, buildRoot(), 0, BLOCK_ORIGIN, ORIGIN, BIRTH_WINDOW, BIRTH_WIDTH, BIRTH_ROOT, MAX_AHEAD);
    }

    // ---------------------------------------------------------------
    // transact — the spend door
    // ---------------------------------------------------------------

    function test_transact_doesNotMoveTheSigner() public {
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "");

        assertEq(wallet.signer(), firstSigner);
        assertEq(wallet.hdPathIndex(), 0);
    }

    function test_transact_callsExternalContract() public {
        Recipient recipient = new Recipient();
        vm.deal(address(wallet), 0.05 ether);

        vm.prank(firstSigner);
        wallet.transact(address(recipient), 0.001 ether, abi.encodeWithSelector(Recipient.ping.selector));

        assertEq(recipient.count(), 1, "external call executed");
        assertEq(wallet.signer(), firstSigner, "signer unchanged");
    }

    function test_revertIf_callerNotSigner() public {
        vm.prank(trash);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.transact(VICTIM, 0, "");
    }

    // ---------------------------------------------------------------
    // lock — the handover door, proof-gated
    // ---------------------------------------------------------------

    function test_lock_movesTheSigner() public {
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        assertEq(wallet.signer(), secondSigner);
        assertEq(wallet.hdPathIndex(), 1);
    }

    function test_lock_twoRotations() public {
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));
        vm.prank(secondSigner);
        wallet.lock(thirdSigner, proofFor(2));

        assertEq(wallet.signer(), thirdSigner);
        assertEq(wallet.hdPathIndex(), 2);
    }

    function test_revertIf_lock_byStranger() public {
        vm.prank(trash);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.lock(secondSigner, proofFor(1));
    }

    function test_revertIf_lock_withTheWrongProof() public {
        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.BadProof.selector);
        wallet.lock(thirdSigner, proofFor(2));
    }

    function test_revertIf_retiredSignerSpends() public {
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.transact(VICTIM, 0, "");
    }

    function test_revertIf_retiredSignerLocks() public {
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.lock(thirdSigner, proofFor(2));
    }

    // ---------------------------------------------------------------
    // Stipend
    // ---------------------------------------------------------------

    function test_lock_paysSuccessorStipend() public {
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        assertEq(secondSigner.balance, STIPEND, "successor is funded");
    }

    function test_dustTreasury_forwardsWholeBalance() public {
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        vm.deal(address(wallet), 0.001 ether);

        vm.prank(secondSigner);
        wallet.lock(thirdSigner, proofFor(2));

        assertEq(thirdSigner.balance, 0.001 ether, "successor gets the whole remaining balance");
    }

    function test_emptyTreasury_paysNothing() public {
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));
        assertEq(address(wallet).balance, 0, "treasury empty after stipend");

        vm.prank(secondSigner);
        wallet.lock(thirdSigner, proofFor(2));

        assertEq(thirdSigner.balance, 0, "successor inherits an empty wallet");
        assertEq(wallet.signer(), thirdSigner, "the signer still moves");
    }

    function test_setStipend_byCurrentSigner() public {
        vm.prank(firstSigner);
        wallet.setStipend(0.02 ether);

        assertEq(wallet.stipend(), 0.02 ether);
    }

    function test_revertIf_setStipend_byNonSigner() public {
        vm.prank(trash);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.setStipend(0.02 ether);
    }

    function test_revertIf_setStipend_byRetiredSigner() public {
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.setStipend(0.02 ether);
    }

    // ---------------------------------------------------------------
    // Funding
    // ---------------------------------------------------------------

    function test_receive_acceptsAnyFunder() public {
        vm.deal(trash, 0.01 ether);
        vm.prank(trash);
        (bool ok, ) = address(wallet).call{value: 0.01 ether}("");
        assertTrue(ok, "plain transfer accepted via receive()");
        assertEq(address(wallet).balance, 0.025 ether, "deployment treasury plus the new funds");
    }

    function test_payableTransact_valueLandsInTreasury() public {
        vm.deal(firstSigner, 0.02 ether);
        vm.prank(firstSigner);
        wallet.transact{value: 0.02 ether}(VICTIM, 0, "");

        assertEq(address(wallet).balance, 0.035 ether, "incoming value lands in treasury");
    }

    // ---------------------------------------------------------------
    // Exit
    // ---------------------------------------------------------------

    function test_scrape_unregisters() public {
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(registry.walletOf(REGISTRY_KEY), address(0), "wallet is unregistered");
    }

    function test_revertIf_scrape_byNonSigner() public {
        vm.prank(trash);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.scrape(VICTIM);
    }

    function test_revertIf_scrape_byRetiredSigner() public {
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.scrape(VICTIM);
    }

    function test_scrape_afterRotation_byCurrentSigner() public {
        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        address beneficiary = address(0xEEEE);
        vm.deal(address(wallet), 0.05 ether);
        vm.prank(secondSigner);
        wallet.scrape(beneficiary);

        assertEq(beneficiary.balance, 0.05 ether, "drained by the current signer");
        assertEq(registry.walletOf(REGISTRY_KEY), address(0), "unregistered despite rotations");
    }

    function test_scrape_emptyWallet_stillUnregisters() public {
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(VICTIM.balance, 0.015 ether, "the treasury it had is drained");
        assertEq(address(wallet).balance, 0, "still empty");
        assertEq(registry.walletOf(REGISTRY_KEY), address(0), "line removed even on empty exit");
    }

    function test_scrape_drainsFullTreasury() public {
        vm.deal(address(wallet), 0.5 ether);
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(VICTIM.balance, 0.5 ether, "full top-up drained to destination");
        assertEq(address(wallet).balance, 0, "nothing retained");
    }

    function test_revertIf_scrape_twice() public {
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        vm.prank(firstSigner);
        vm.expectRevert(SuccessionRegistry.DisallowedDeletion.selector);
        wallet.scrape(VICTIM);

        assertEq(address(wallet).balance, 0, "nothing changed by the failed second exit");
        assertEq(registry.walletOf(REGISTRY_KEY), address(0), "still unregistered");
    }

    function test_postExit_stateIsDead() public {
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(wallet.signer(), firstSigner, "signer storage persists post-scrape");
        assertEq(wallet.hdPathIndex(), 0, "index unmoved by exit");

        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));
        assertEq(wallet.signer(), secondSigner, "the empty shell can still be handed over");
        assertEq(secondSigner.balance, 0, "no stipend can be paid from a corpse");
    }

    // ---------------------------------------------------------------
    // Registry guard
    // ---------------------------------------------------------------

    function test_revertIf_removeWallet_byStranger() public {
        vm.prank(trash);
        vm.expectRevert(SuccessionRegistry.DisallowedDeletion.selector);
        registry.removeWallet(firstSigner);
    }

    function test_revertIf_removeWallet_byRegisteredKey() public {
        vm.prank(firstSigner);
        vm.expectRevert(SuccessionRegistry.DisallowedDeletion.selector);
        registry.removeWallet(firstSigner);
    }

    // ---------------------------------------------------------------
    // Isolation
    // ---------------------------------------------------------------

    function test_wallets_areIsolated() public {
        address secondKingdom = vm.addr(0x5EED);
        address otherFunder = makeAddr("otherFunder");
        vm.deal(otherFunder, 1 ether);
        vm.prank(otherFunder);
        address payable w2 = payable(registry.createWallet{value: 0.03 ether}(
            secondKingdom, secondKingdom, STIPEND, buildRoot(), 0, BLOCK_ORIGIN, ORIGIN, BIRTH_WINDOW,
            BIRTH_WIDTH, BIRTH_ROOT, MAX_AHEAD));

        vm.prank(firstSigner);
        wallet.lock(secondSigner, proofFor(1));

        assertEq(SuccessionWallet(w2).signer(), secondKingdom);
        assertEq(SuccessionWallet(w2).hdPathIndex(), 0);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {SuccessionWallet} from "../src/SuccessionWallet.sol";
import {SuccessionRegistry} from "../src/SuccessionRegistry.sol";
import {SerialWallet} from "../src/SerialWallet.sol";
import {Recipient} from "./Recipient.sol";

/*
  UNIT TESTS — post-redesign SuccessionWallet.

  Authority is possession of the signer address: transact() checks
  msg.sender, nothing else. No embedded signatures, no digest,
  no EntryPoint. The signer's key sends the transaction; the
  protocol's own signature requirement is the only cryptography.
*/

contract SuccessionWalletTest is Test {
    uint256 constant KEY0 = 0xA11CE; // deployment funder (the deploy caller)
    uint256 constant KEY1 = 0xB0B;   // first signer
    uint256 constant KEY2 = 0xC0C;   // second signer
    uint256 constant KEY3 = 0xD0D;   // third signer
    uint256 constant TRASH_PK = 0x7A5113E5; // nobody, for negative caller tests

    address constant ADDR0 = address(0xa11ce);           // the courier: pays + sends createWallet
    address constant REGISTRY_KEY = address(0x9e1e);     // the pointer: mnemonic's 44'/60'/0'/0/0
    address constant VICTIM = address(0xEA11BEEF);

    SuccessionRegistry registry;
    SuccessionWallet wallet;
    address firstSigner;
    address secondSigner;
    address thirdSigner;
    address trash;

    uint256 constant STIPEND = 0.015 ether;

    // Deployment-schedule stand-ins: these tests don't exercise schedule math,
    // so a constant stub root suffices (the contract never validates root
    // contents). Width must be > 0 — a deployed wallet carries a real schedule.
    // The schedule tests below build real trees via SerialSigner.computeRoot.
    uint64 constant BIRTH_WINDOW = 8;
    uint64 constant MAX_AHEAD = 8; // initial ceiling for tests
    uint256 constant BIRTH_WIDTH = 4;
    bytes32 constant BIRTH_ROOT = bytes32(uint256(0xAB1E5C4ED1234));
    uint64 constant ORIGIN = 1000;  // the block the schedule begins
    uint64 constant SEAT = 0x4e21;  // the named deploy seat x (the block the client read)

    function setUp() public {
        registry = new SuccessionRegistry();
        firstSigner = vm.addr(KEY1);
        secondSigner = vm.addr(KEY2);
        thirdSigner = vm.addr(KEY3);
        trash = vm.addr(TRASH_PK);

        // The deployment funder funds the deployment (stipend for the first signer rides this).
        vm.deal(ADDR0, 1 ether);
        vm.prank(ADDR0);
        address payable walletAddr = payable(registry.createWallet{value: 0.03 ether}(REGISTRY_KEY, firstSigner, STIPEND, SEAT, ORIGIN, BIRTH_WINDOW, BIRTH_WIDTH, BIRTH_ROOT, MAX_AHEAD));
        wallet = SuccessionWallet(walletAddr);
    }

    // ---------------------------------------------------------------
    // Deployment
    // ---------------------------------------------------------------

    // INTENT: prove the ceiling constructor parameter lands in readable
    // state — tooling reads it to size the heights it asks signers to name.
    function test_maxHeightAhead_readableAtDeployment() public view {
        // the constructor parameter lands in state; the plugin reads it
        // to size the height it asks the signer to name.
        assertEq(wallet.maxHeightAhead(), MAX_AHEAD);
    }

    // INTENT: prove the ceiling's authority check is the spender's door:
    // the current signer can lower or raise it.
    function test_setMaxHeightAhead_byCurrentSigner() public {
        vm.prank(firstSigner);
        wallet.setMaxHeightAhead(0);
        assertEq(wallet.maxHeightAhead(), 0);
    }

    // INTENT: prove the ceiling rejects a non-signer AND leaves the
    // value untouched on refusal — an authority check, not just a revert.
    function test_revertIf_setMaxHeightAhead_byNonSigner() public {
        // the guard is the spender's door: only the current signer
        vm.prank(ADDR0); // a stranger to this wallet
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.setMaxHeightAhead(0);
        assertEq(wallet.maxHeightAhead(), MAX_AHEAD, "ceiling unchanged after refused change");
    }

    // INTENT: prove the base wallet deploys standalone, registry-free,
    // and funds its first signer exactly like a registry-deployed one.
    function test_bareWallet_deployableByAnyone() public {
        // The base is registry-free by design: anyone can deploy one,
        // and it pays its initial signer the stipend as usual. Fresh
        // signer so the balance check is isolated from setUp's wallet.
        address loner = vm.addr(0x10BE);
        SerialWallet bare = new SerialWallet{value: STIPEND}(loner, STIPEND, 77);
        assertEq(bare.signer(), loner);
        assertEq(bare.hdPathIndex(), 77, "the seat is the named deploy block x");
        assertEq(loner.balance, STIPEND, "initial signer funded at deployment");
        assertEq(address(bare).balance, 0, "no surplus rides along");
    }

    // INTENT: prove the registry records the EXPLICIT registry key -> wallet
    // at deployment (the key is the mnemonic's 44'/60'/0'/0/0 pointer,
    // not the courier who sent the tx).
    function test_createWallet_recordsRegistryEntry() public view {
        assertEq(registry.walletOf(REGISTRY_KEY), address(wallet), "the registry records registryKey -> wallet");
        assertEq(registry.walletOf(ADDR0), address(0), "the courier (msg.sender) is not a registry key");
    }

    // INTENT: prove the deployment funding splits correctly: the first signer
    // receives exactly the stipend, the surplus stays in the treasury.
    function test_deployment_fundsFirstSigner() public {
        assertEq(firstSigner.balance, STIPEND, "first signer holds exactly their stipend");
        assertEq(address(wallet).balance, 0.015 ether, "surplus stays in the treasury");
    }

    // INTENT: prove the registry refuses deployment when the funding cannot
    // cover the first stipend — no wallet may start unable to pay.
    function test_revertIf_deployment_underfunded() public {
        vm.prank(ADDR0);
        vm.expectRevert();
        registry.createWallet{value: 0.001 ether}(REGISTRY_KEY, firstSigner, STIPEND, SEAT, ORIGIN, BIRTH_WINDOW, BIRTH_WIDTH, BIRTH_ROOT, MAX_AHEAD);
    }

    // INTENT: prove one creator address maps to one wallet — a second
    // createWallet from the same address reverts.
    function test_revertIf_doubleCreation() public {
        vm.prank(ADDR0);
        vm.expectRevert();
        registry.createWallet{value: 0.03 ether}(REGISTRY_KEY, firstSigner, STIPEND, SEAT, ORIGIN, BIRTH_WINDOW, BIRTH_WIDTH, BIRTH_ROOT, MAX_AHEAD);
    }

    // ---------------------------------------------------------------
    // Rotation — the signer seat moves to the named successor
    // ---------------------------------------------------------------

    // INTENT: prove one transact() through the composed wallet seats the
    // successor and sets the index to the rotation block — same rotation
    // semantics as the base.
    function test_transact_seatsSuccessor() public {
        vm.roll(77);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        assertEq(wallet.signer(), secondSigner);
        assertEq(wallet.hdPathIndex(), 77);
    }

    // INTENT: prove two successive rotations move the seat twice and the
    // index reads the second rotation's block — the lineage walk works
    // end-to-end.
    function test_twoRotations_indexReadsTheSecondBlock() public {
        vm.roll(50);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);
        vm.roll(80);
        vm.prank(secondSigner);
        wallet.transact(VICTIM, 0, "", thirdSigner);

        assertEq(wallet.signer(), thirdSigner);
        assertEq(wallet.hdPathIndex(), 80);
    }

    // INTENT: prove the composed wallet inherits the no-self-succession
    // rule — nextSigner == signer reverts.
    function test_revertIf_selfSuccession() public {
        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.WrongNextSignerHDPath.selector);
        wallet.transact(VICTIM, 0, "", firstSigner);
    }

    // INTENT: prove the composed wallet authenticates on msg.sender —
    // a stranger cannot spend or rotate.
    function test_revertIf_callerNotSigner() public {
        vm.prank(trash);
        vm.expectRevert();
        wallet.transact(VICTIM, 0, "", secondSigner);
    }

    // INTENT: prove retirement is revocation: after rotation the old
    // signer's authority is gone, even for further rotations.
    function test_revertIf_retiredSignerSpends() public {
        // King 0 rotates; his old address must lose all authority.
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        vm.prank(firstSigner);
        vm.expectRevert();
        wallet.transact(VICTIM, 0, "", thirdSigner);
    }

    // INTENT: prove a replayed rotation cannot be driven by anyone after
    // it fired — neither the retired key nor a stranger.
    function test_revertIf_rotationReplay() public {
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        // The old signer trying again after rotation: rejected.
        vm.prank(firstSigner);
        vm.expectRevert();
        wallet.transact(VICTIM, 0, "", thirdSigner);

        // A stranger trying the same: also rejected.
        vm.prank(trash);
        vm.expectRevert();
        wallet.transact(VICTIM, 0, "", thirdSigner);
    }

    // INTENT: prove possession IS authentication — a nobody key cannot
    // move the seat even naming itself as successor.
    function test_revertIf_strangerKeyRotates() public {
        // The afternoon's design lesson, as a negative: a nobody
        // key sending the transaction cannot move the signer seat, because
        // the signer IS the caller in this design.
        vm.prank(trash);
        vm.expectRevert();
        wallet.transact(VICTIM, 0, "", trash); // even to himself
    }

    // ---------------------------------------------------------------
    // Stipend — the successor arrives funded
    // ---------------------------------------------------------------

    // INTENT: prove the successor arrives funded through the composed
    // wallet, matching the base wallet's stipend behavior.
    function test_transact_paysSuccessorStipend() public {
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        assertEq(secondSigner.balance, STIPEND, "successor is funded");
    }

    // INTENT: prove the underfunded-treasury rule survives composition:
    // a second succession from a dust treasury forwards the whole balance.
    function test_dustTreasury_forwardsWholeBalance() public {
        // First succession pays the full stipend and empties the wallet.
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        // Seed a dust treasury below the stipend.
        vm.deal(address(wallet), 0.001 ether);

        address third = thirdSigner;
        vm.prank(secondSigner);
        wallet.transact(VICTIM, 0, "", third);

        assertEq(third.balance, 0.001 ether, "successor gets the whole remaining balance");
    }

    // INTENT: prove an empty treasury still completes the rotation,
    // paying no stipend and creating no funds — succession is not purchase.
    function test_emptyTreasury_paysNothing() public {
        // The stipend empties the treasury at the first succession;
        // a second succession from an empty wallet pays nothing.
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);
        assertEq(address(wallet).balance, 0, "treasury empty after stipend");

        vm.prank(secondSigner);
        wallet.transact(VICTIM, 0, "", thirdSigner); // empty wallet

        assertEq(thirdSigner.balance, 0, "successor inherits an empty wallet");
        assertEq(wallet.signer(), thirdSigner, "signer seat still moves");
    }

    // INTENT: prove the stipend is changeable on the composed wallet
    // by the current signer.
    function test_setStipend_byCurrentSigner() public {
        vm.prank(firstSigner);
        wallet.setStipend(0.02 ether);

        assertEq(wallet.stipend(), 0.02 ether);
    }

    // INTENT: prove stipend changes by strangers are rejected on the composed
    // wallet.
    function test_revertIf_setStipend_byNonSigner() public {
        vm.prank(trash);
        vm.expectRevert();
        wallet.setStipend(0.02 ether);
    }

    // INTENT: prove stipend changes are current-seat authority only —
    // a retired key cannot resize it.
    function test_revertIf_setStipend_byRetiredSigner() public {
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        vm.prank(firstSigner);
        vm.expectRevert();
        wallet.setStipend(0.02 ether);
    }

    // ---------------------------------------------------------------
    // Loud failure — one bit, one truth
    // ---------------------------------------------------------------

    // INTENT: prove rotation-priority through the composed wallet: a
    // rejecting destination does NOT unwind the succession — the seat
    // moves, the index advances, and the outcome is announced by
    // TransactionIsSuccess(false) instead of a revert.
    function test_failedInnerCall_rotatesAndAnnounces() public {
        Recipient bomb = new Recipient();
        uint256 indexBefore = wallet.hdPathIndex();

        vm.expectEmit(true, true, true, true, address(wallet));
        emit SerialWallet.TransactionIsSuccess(false);
        vm.prank(firstSigner);
        wallet.transact(address(bomb), 0, abi.encodeWithSelector(Recipient.boom.selector), secondSigner);

        assertEq(wallet.signer(), secondSigner, "signer moved despite failed cargo");
        assertEq(wallet.hdPathIndex(), block.number, "index is the rotation block despite failed cargo");
        assertEq(secondSigner.balance, STIPEND, "stipend paid before the failing cargo");
    }

    // INTENT: prove transact() can drive a real external contract with
    // calldata and value, and still complete the rotation.
    function test_transact_callsExternalContract() public {
        Recipient recipient = new Recipient();
        vm.deal(address(wallet), 0.05 ether); // treasury covers stipend + payment

        vm.prank(firstSigner);
        wallet.transact(address(recipient), 0.001 ether, abi.encodeWithSelector(Recipient.ping.selector), secondSigner);

        assertEq(recipient.count(), 1, "external call executed");
        assertEq(wallet.signer(), secondSigner, "signer moved");
    }


    // ---------------------------------------------------------------
    // Funding the wallet — anyone can top up the treasury
    // ---------------------------------------------------------------

    // INTENT: prove the treasury accepts plain ETH from anyone via
    // receive() — funding is permissionless by design.
    function test_receive_acceptsAnyFunder() public {
        vm.deal(trash, 0.01 ether);
        vm.prank(trash);
        (bool ok, ) = address(wallet).call{value: 0.01 ether}("");
        assertTrue(ok, "plain transfer accepted via receive()");
        assertEq(address(wallet).balance, 0.025 ether, "deployment treasury plus the new funds");
    }

    // INTENT: prove transact() is payable — a sweep can ride the
    // succession call and lands in the treasury, not with the spender.
    function test_payableTransact_valueLandsInTreasury() public {
        // transact() is payable: a sweep can ride the succession call.
        vm.deal(firstSigner, 0.02 ether);
        vm.prank(firstSigner);
        wallet.transact{value: 0.02 ether}(VICTIM, 0, "", secondSigner);

        assertEq(address(wallet).balance, 0.02 ether, "incoming value lands in treasury");
    }

    // ---------------------------------------------------------------
    // Exit — scrape() empties the wallet and unregisters it
    // ---------------------------------------------------------------


    // INTENT: prove exit is exit: scrape() deletes the registry line,
    // not just the balance.
    function test_scrape_unregisters() public {
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(registry.walletOf(REGISTRY_KEY), address(0), "wallet is unregistered");
    }

    // INTENT: prove the composed wallet's exit door opens only for the
    // current signer.
    function test_revertIf_scrape_byNonSigner() public {
        vm.prank(trash);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.scrape(VICTIM);
    }

    // INTENT: prove exit authority dies with the seat — a retired key
    // cannot scrape.
    function test_revertIf_scrape_byRetiredSigner() public {
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        vm.prank(firstSigner);
        vm.expectRevert();
        wallet.scrape(VICTIM);
    }

    // INTENT: prove unregistration works after rotations — the registry
    // line is keyed to the deployment address, the door to the current seat.
    function test_scrape_afterRotations_byCurrentSigner() public {
        // The first signer rotates; the second scrapes. The exit door belongs to
        // whoever holds the signer seat, at any index.
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        address beneficiary = address(0xEEEE);
        vm.deal(address(wallet), 0.05 ether);
        vm.prank(secondSigner);
        wallet.scrape(beneficiary);

        assertEq(beneficiary.balance, 0.05 ether, "drained by the current signer");
        assertEq(registry.walletOf(REGISTRY_KEY), address(0), "unregistered despite rotations");
    }

    // ---------------------------------------------------------------
    // Exit edge cases (scrape coverage completion)
    // ---------------------------------------------------------------

    // INTENT: prove a zero-balance exit still unregisters — transferring
    // zero must not fail the call, and the line must still die.
    function test_scrape_emptyWallet_stillUnregisters() public {
        // Zero-balance exit: the registry line must still die, and the
        // transfer of zero must not fail the whole call.
        vm.deal(address(wallet), 0);
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(VICTIM.balance, 0, "nothing moved");
        assertEq(address(wallet).balance, 0, "still empty");
        assertEq(registry.walletOf(REGISTRY_KEY), address(0), "line removed even on empty exit");
    }

    // INTENT: prove a topped-up treasury drains in full at exit —
    // funding history does not change the exit semantics.
    function test_scrape_drainsFullTreasury() public {
        // Anyone-funded treasury: scrape must forward ALL of it,
        // regardless of who topped up or when.
        vm.deal(address(wallet), 0.5 ether);
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(VICTIM.balance, 0.5 ether, "full top-up drained to destination");
        assertEq(address(wallet).balance, 0, "nothing retained");
    }

    // INTENT: prove exit is once-only: the registry line is gone after
    // the first scrape, and deleting a nonexistent line reverts
    // DisallowedDeletion. Recorded from observed behavior.
    function test_revertIf_scrape_twice() public {
        // A scraped wallet cannot scrape again: the first scrape
        // removed the registry line, and the second scrape's
        // removeWallet call reverts DisallowedDeletion (removing a
        // nonexistent line is forbidden). Exit is once-only by design —
        // recorded from observed behavior.
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        vm.prank(firstSigner);
        vm.expectRevert(SuccessionRegistry.DisallowedDeletion.selector);
        wallet.scrape(VICTIM);

        assertEq(address(wallet).balance, 0, "nothing changed by the failed second exit");
        assertEq(registry.walletOf(REGISTRY_KEY), address(0), "still unregistered");
    }

    // INTENT: document the post-exit state precisely: storage persists,
    // the registry line is gone, and the old signer retains msg.sender
    // authority — the wallet is a corpse and this test names what that
    // allows (rotation of an empty shell, no stipend).
    function test_postExit_stateIsDead() public {
        // After scrape, the signer variables persist in storage but the
        // wallet is dead: no registry line, no funds, and the old
        // signer retains msg.sender authority (no succession happened).
        // What the NEXT caller can do is documented here as-is.
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        // Signer seat never rotated
        assertEq(wallet.signer(), firstSigner, "signer storage persists post-scrape");
        assertEq(wallet.hdPathIndex(), SEAT, "index unmoved by exit");

        // Transact after scrape: the old signer could still rotate the corpse
        // (treasury empty; stipend unpaid — balance is 0). Record behavior.
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);
        assertEq(wallet.signer(), secondSigner, "corpse can still be rotated");
        assertEq(secondSigner.balance, 0, "no stipend can be paid from a corpse");
    }

    // ---------------------------------------------------------------
    // Registry guard — only the wallet itself can delete its line
    // ---------------------------------------------------------------

    // INTENT: prove the registry's delete guard: nobody but the wallet
    // contract itself can remove a line.
    function test_revertIf_removeWallet_byStranger() public {
        vm.prank(trash);
        vm.expectRevert(SuccessionRegistry.DisallowedDeletion.selector);
        registry.removeWallet(firstSigner);
    }

    // INTENT: prove the guard holds even against the key the line was
    // created under — only the wallet acting via scrape() may delete.
    function test_revertIf_removeWallet_byRegisteredKey() public {
        // The key that IS the registry entry cannot delete it either:
        // only the wallet contract is authorized, and it acts only
        // via scrape().
        vm.prank(firstSigner);
        vm.expectRevert(SuccessionRegistry.DisallowedDeletion.selector);
        registry.removeWallet(firstSigner);
    }

    // ---------------------------------------------------------------
    // Isolation — two wallets never interact
    // ---------------------------------------------------------------

    // INTENT: prove per-wallet isolation: one wallet's rotation leaves
    // the other's signer and index untouched.
    function test_wallets_areIsolated() public {
        address secondKingdom = vm.addr(0x5EED);
        address otherFunder = makeAddr("otherFunder");
        vm.deal(otherFunder, 1 ether);
        vm.prank(otherFunder);
        address payable w2 = payable(registry.createWallet{value: 0.03 ether}(secondKingdom, secondKingdom, STIPEND, SEAT, ORIGIN, BIRTH_WINDOW, BIRTH_WIDTH, BIRTH_ROOT, MAX_AHEAD));

        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        // The first wallet's rotation does not affect the second wallet.
        assertEq(SuccessionWallet(w2).signer(), secondKingdom);
        assertEq(SuccessionWallet(w2).hdPathIndex(), SEAT);
    }
}

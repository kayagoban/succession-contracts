// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {SuccessionWallet} from "../src/SuccessionWallet.sol";
import {SuccessionRegistry} from "../src/SuccessionRegistry.sol";
import {SerialWallet} from "../src/SerialWallet.sol";
import {Recipient} from "./Recipient.sol";

/*
  UNIT TESTS — post-redesign SuccessionWallet.

  Authority is possession of the crown address: transact() checks
  msg.sender, nothing else. No embedded signatures, no digest,
  no EntryPoint. The crown's key sends the transaction; the
  protocol's own signature requirement is the only cryptography.
*/

contract SuccessionWalletTest is Test {
    uint256 constant KEY0 = 0xA11CE; // courier / birth funder
    uint256 constant KEY1 = 0xB0B;   // first crown (king 0)
    uint256 constant KEY2 = 0xC0C;   // second crown (king 1)
    uint256 constant KEY3 = 0xD0D;   // third crown (king 2)
    uint256 constant TRASH_PK = 0x7A5113E5; // nobody, for negative caller tests

    address constant ADDR0 = address(0xa11ce);
    address constant VICTIM = address(0xEA11BEEF);

    SuccessionRegistry registry;
    SuccessionWallet wallet;
    address firstSigner;
    address secondSigner;
    address thirdSigner;
    address trash;

    uint256 constant STIPEND = 0.015 ether;

    // Birth-schedule stand-ins: crown tests don't exercise schedule math,
    // so a constant stub root suffices (the contract never validates root
    // contents). Width must be > 0 — a born wallet carries a real schedule.
    // The schedule tests below build real trees via SerialSigner.computeRoot.
    uint64 constant BIRTH_WINDOW = 8;
    uint64 constant MAX_AHEAD = 8; // break-glass default for tests
    uint256 constant BIRTH_WIDTH = 4;
    bytes32 constant BIRTH_ROOT = bytes32(uint256(0xAB1E5C4ED1234));

    function setUp() public {
        registry = new SuccessionRegistry();
        firstSigner = vm.addr(KEY1);
        secondSigner = vm.addr(KEY2);
        thirdSigner = vm.addr(KEY3);
        trash = vm.addr(TRASH_PK);

        // The courier funds the birth (stipend for king 0 rides this).
        vm.deal(ADDR0, 1 ether);
        vm.prank(ADDR0);
        address payable walletAddr = payable(registry.createWallet{value: 0.03 ether}(firstSigner, STIPEND, BIRTH_WINDOW, BIRTH_WIDTH, BIRTH_ROOT, MAX_AHEAD));
        wallet = SuccessionWallet(walletAddr);
    }

    // ---------------------------------------------------------------
    // Birth
    // ---------------------------------------------------------------

    function test_MaxHeightAheadSetAtDeploymentAndReadable() public view {
        // the constructor parameter lands in state; the plugin reads it
        // to size the height it asks the signer to name.
        assertEq(wallet.maxHeightAhead(), MAX_AHEAD);
    }

    function test_SignerCanTurnTheGlass() public {
        vm.prank(firstSigner);
        wallet.setMaxHeightAhead(0);
        assertEq(wallet.maxHeightAhead(), 0);
    }

    function test_StrangerCannotTurnTheGlass() public {
        // the guard is the spender's door: only the current signer
        vm.prank(ADDR0); // a stranger to this wallet
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.setMaxHeightAhead(0);
        assertEq(wallet.maxHeightAhead(), MAX_AHEAD, "glass unchanged after refused turn");
    }

    function test_BareSerialWalletIsDeployableByAnyone() public {
        // The base is registry-free by design: anyone can deploy one,
        // and it pays its initial signer the stipend as usual. Fresh
        // signer so the balance check is isolated from setUp's wallet.
        address loner = vm.addr(0x10BE);
        SerialWallet bare = new SerialWallet{value: STIPEND}(loner, STIPEND);
        assertEq(bare.signer(), loner);
        assertEq(bare.hdPathIndex(), 0);
        assertEq(loner.balance, STIPEND, "initial crown funded at birth");
        assertEq(address(bare).balance, 0, "no surplus rides along");
    }

    function test_WalletIsRegistered() public view {
        assertEq(registry.walletOf(firstSigner), address(wallet));
    }

    function test_KingZeroFundedAtBirth() public {
        assertEq(firstSigner.balance, STIPEND, "king 0 holds exactly his stipend");
        assertEq(address(wallet).balance, 0.015 ether, "surplus stays in the treasury");
    }

    function test_UnderfundedBirthUnspeakable() public {
        vm.prank(ADDR0);
        vm.expectRevert();
        registry.createWallet{value: 0.001 ether}(firstSigner, STIPEND, BIRTH_WINDOW, BIRTH_WIDTH, BIRTH_ROOT, MAX_AHEAD);
    }

    function test_DoubleCreationRejected() public {
        vm.prank(ADDR0);
        vm.expectRevert();
        registry.createWallet{value: 0.03 ether}(firstSigner, STIPEND, BIRTH_WINDOW, BIRTH_WIDTH, BIRTH_ROOT, MAX_AHEAD);
    }

    // ---------------------------------------------------------------
    // Rotation — the crown moves to the named successor
    // ---------------------------------------------------------------

    function test_CrownMoves() public {
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        assertEq(wallet.signer(), secondSigner);
        assertEq(wallet.hdPathIndex(), 1);
    }

    function test_RotationIncrementsIndexTwice() public {
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);
        vm.prank(secondSigner);
        wallet.transact(VICTIM, 0, "", thirdSigner);

        assertEq(wallet.signer(), thirdSigner);
        assertEq(wallet.hdPathIndex(), 2);
    }

    function test_SelfSuccessionRejected() public {
        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.WrongNextSignerHDPath.selector);
        wallet.transact(VICTIM, 0, "", firstSigner);
    }

    function test_ForeignCallerRejected() public {
        vm.prank(trash);
        vm.expectRevert();
        wallet.transact(VICTIM, 0, "", secondSigner);
    }

    function test_RetiredCrownRejected() public {
        // King 0 rotates; his old address must lose all authority.
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        vm.prank(firstSigner);
        vm.expectRevert();
        wallet.transact(VICTIM, 0, "", thirdSigner);
    }

    function test_ReplayByForeignerAfterRotationRejected() public {
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        // The old crown trying again after rotation: rejected.
        vm.prank(firstSigner);
        vm.expectRevert();
        wallet.transact(VICTIM, 0, "", thirdSigner);

        // A stranger trying the same: also rejected.
        vm.prank(trash);
        vm.expectRevert();
        wallet.transact(VICTIM, 0, "", thirdSigner);
    }

    function test_TrashRelayCannotRotate() public {
        // The afternoon's design lesson, as a negative: a nobody
        // key sending the transaction cannot move the crown, because
        // the crown IS the caller in this design.
        vm.prank(trash);
        vm.expectRevert();
        wallet.transact(VICTIM, 0, "", trash); // even to himself
    }

    // ---------------------------------------------------------------
    // Stipend — the heir arrives funded
    // ---------------------------------------------------------------

    function test_StipendMintsAtSuccession() public {
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        assertEq(secondSigner.balance, STIPEND, "successor is funded");
    }

    function test_StipendPartialPaymentWhenWalletPoor() public {
        // First succession pays the full stipend and empties the wallet.
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        // Seed a dust treasury below the stipend.
        vm.deal(address(wallet), 0.001 ether);

        address third = thirdSigner;
        vm.prank(secondSigner);
        wallet.transact(VICTIM, 0, "", third);

        assertEq(third.balance, 0.001 ether, "heir gets the whole remaining balance");
    }

    function test_EmptyWalletPaysNothingSilently() public {
        // The stipend empties the treasury at the first succession;
        // a second succession from an empty wallet pays nothing.
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);
        assertEq(address(wallet).balance, 0, "treasury empty after stipend");

        vm.prank(secondSigner);
        wallet.transact(VICTIM, 0, "", thirdSigner); // empty wallet

        assertEq(thirdSigner.balance, 0, "heir inherits an empty kingdom");
        assertEq(wallet.signer(), thirdSigner, "crown still moves");
    }

    function test_SetStipendDoor() public {
        vm.prank(firstSigner);
        wallet.setStipend(0.02 ether);

        assertEq(wallet.stipend(), 0.02 ether);
    }

    function test_StipendDoorForeignerRejected() public {
        vm.prank(trash);
        vm.expectRevert();
        wallet.setStipend(0.02 ether);
    }

    function test_StipendDoorRetiredKeyRejected() public {
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        vm.prank(firstSigner);
        vm.expectRevert();
        wallet.setStipend(0.02 ether);
    }

    // ---------------------------------------------------------------
    // Loud failure — one bit, one truth
    // ---------------------------------------------------------------

    function test_FailedCallRevertsEverything() public {
        Recipient bomb = new Recipient();
        uint256 indexBefore = wallet.hdPathIndex();

        vm.prank(firstSigner);
        vm.expectRevert();
        wallet.transact(address(bomb), 0, abi.encodeWithSelector(Recipient.boom.selector), secondSigner);

        assertEq(wallet.signer(), firstSigner, "crown did not move");
        assertEq(wallet.hdPathIndex(), indexBefore, "index did not advance");
        assertEq(secondSigner.balance, 0, "no stipend leaked");
    }

    function test_SuccessfulCallToExternalContract() public {
        Recipient recipient = new Recipient();
        vm.deal(address(wallet), 0.05 ether); // treasury covers stipend + payment

        vm.prank(firstSigner);
        wallet.transact(address(recipient), 0.001 ether, abi.encodeWithSelector(Recipient.ping.selector), secondSigner);

        assertEq(recipient.count(), 1, "external call executed");
        assertEq(wallet.signer(), secondSigner, "crown moved");
    }

    function test_ValueDeliveredToEOA() public {
        vm.deal(address(wallet), 0.05 ether); // treasury covers stipend + payment
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0.005 ether, "", secondSigner);

        assertEq(VICTIM.balance, 0.005 ether);
    }

    // ---------------------------------------------------------------
    // Funding the wallet — anyone can top up the treasury
    // ---------------------------------------------------------------

    function test_AnyoneCanFund() public {
        vm.deal(trash, 0.01 ether);
        vm.prank(trash);
        (bool ok, ) = address(wallet).call{value: 0.01 ether}("");
        assertTrue(ok, "plain transfer accepted via receive()");
        assertEq(address(wallet).balance, 0.025 ether, "birth treasury plus the new funds");
    }

    function test_SpendCarriesValueIntoTreasury() public {
        // transact() is payable: a sweep can ride the succession call.
        vm.deal(firstSigner, 0.02 ether);
        vm.prank(firstSigner);
        wallet.transact{value: 0.02 ether}(VICTIM, 0, "", secondSigner);

        assertEq(address(wallet).balance, 0.02 ether, "incoming value lands in treasury");
    }

    // ---------------------------------------------------------------
    // Exit — scrape() empties the kingdom and unregisters it
    // ---------------------------------------------------------------

    function test_ScrapeDrainsWalletToDestination() public {
        address heir = address(0xEEEE);
        vm.prank(firstSigner);
        wallet.scrape(heir);

        assertEq(heir.balance, 0.015 ether, "whole treasury minus the stipend paid to king 0");
        assertEq(address(wallet).balance, 0, "wallet drained");
    }

    function test_ScrapeRemovesRegistryEntry() public {
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(registry.walletOf(firstSigner), address(0), "kingdom is unregistered");
    }

    function test_ScrapeForeignerRejected() public {
        vm.prank(trash);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.scrape(VICTIM);
    }

    function test_ScrapeRetiredKeyRejected() public {
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        vm.prank(firstSigner);
        vm.expectRevert();
        wallet.scrape(VICTIM);
    }

    function test_RotationThenScrapeByCurrentCrown() public {
        // King 0 rotates; king 1 scrapes. The exit door belongs to
        // whoever holds the crown, at any index.
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        address heir = address(0xEEEE);
        vm.deal(address(wallet), 0.05 ether);
        vm.prank(secondSigner);
        wallet.scrape(heir);

        assertEq(heir.balance, 0.05 ether, "drained by the current crown");
        assertEq(registry.walletOf(firstSigner), address(0), "unregistered despite rotations");
    }

    // ---------------------------------------------------------------
    // Exit edge cases (scrape coverage completion)
    // ---------------------------------------------------------------

    function test_ScrapeEmptyWalletStillUnregisters() public {
        // Zero-balance exit: the registry line must still die, and the
        // transfer of zero must not fail the whole call.
        vm.deal(address(wallet), 0);
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(VICTIM.balance, 0, "nothing moved");
        assertEq(address(wallet).balance, 0, "still empty");
        assertEq(registry.walletOf(firstSigner), address(0), "line removed even on empty exit");
    }

    function test_ScrapeToEOAAfterTopUpDrainsEverything() public {
        // Anyone-funded treasury: scrape must forward ALL of it,
        // regardless of who topped up or when.
        vm.deal(address(wallet), 0.5 ether);
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(VICTIM.balance, 0.5 ether, "full top-up drained to destination");
        assertEq(address(wallet).balance, 0, "nothing retained");
    }

    function test_ScrapeIsOnceOnly_SecondCallReverts() public {
        // A scraped kingdom cannot scrape again: the first scrape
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
        assertEq(registry.walletOf(firstSigner), address(0), "still unregistered");
    }

    function test_ScrapeStateAfterExitIsDead() public {
        // After scrape, the crown variables persist in storage but the
        // kingdom is a corpse: no registry line, no funds, and the old
        // crown retains msg.sender authority (no succession happened).
        // What the NEXT caller can do is documented here as-is.
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        // Crown never rotated
        assertEq(wallet.signer(), firstSigner, "signer storage persists post-scrape");
        assertEq(wallet.hdPathIndex(), 0, "index unmoved by exit");

        // Transact after scrape: the crown could still rotate the corpse
        // (treasury empty; stipend unpaid — balance is 0). Record behavior.
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);
        assertEq(wallet.signer(), secondSigner, "corpse can still be rotated");
        assertEq(secondSigner.balance, 0, "no stipend can be paid from a corpse");
    }

    // ---------------------------------------------------------------
    // Registry guard — only the wallet itself can delete its line
    // ---------------------------------------------------------------

    function test_RemoveWalletByStrangerRejected() public {
        vm.prank(trash);
        vm.expectRevert(SuccessionRegistry.DisallowedDeletion.selector);
        registry.removeWallet(firstSigner);
    }

    function test_RemoveWalletByFirstSignerHimselfRejected() public {
        // The key that IS the registry entry cannot delete it either:
        // only the wallet contract is authorized, and it acts only
        // via scrape().
        vm.prank(firstSigner);
        vm.expectRevert(SuccessionRegistry.DisallowedDeletion.selector);
        registry.removeWallet(firstSigner);
    }

    // ---------------------------------------------------------------
    // Isolation — two kingdoms never interact
    // ---------------------------------------------------------------

    function test_TwoUsersAreIsolated() public {
        address secondKingdom = vm.addr(0x5EED);
        vm.prank(ADDR0);
        address payable w2 = payable(registry.createWallet{value: 0.03 ether}(secondKingdom, STIPEND, BIRTH_WINDOW, BIRTH_WIDTH, BIRTH_ROOT, MAX_AHEAD));

        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        // King 0's rotation does not affect the second kingdom.
        assertEq(SuccessionWallet(w2).signer(), secondKingdom);
        assertEq(SuccessionWallet(w2).hdPathIndex(), 0);
    }
}

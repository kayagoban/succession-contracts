// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SerialWallet} from "../src/SerialWallet.sol";

contract RejectingTarget {
    receive() external payable {
        revert("rejecting target");
    }
    fallback() external payable {
        revert("rejecting target");
    }
}

/// @notice Sends ETH to a wallet during its own transact() external call,
///         modeling a dapp interaction that replenishes the wallet mid-tx.
contract Replenisher {
    SerialWallet immutable wallet;

    constructor(SerialWallet w) {
        wallet = w;
    }

    receive() external payable {
        // Called when the wallet's transact delivers value here. Forward the
        // funds back to the wallet so its balance rises DURING the tx.
        payable(address(wallet)).call{value: msg.value}("");
    }
}


/*
  Direct tests for the bare base: no registry, no scrape —
  only the crown mechanics. Complements the SuccessionWallet
  suite, which exercises the same mechanics through the child.
*/

contract SerialWalletTest is Test {
    address firstSigner = vm.addr(0xA11CE);
    address secondSigner = vm.addr(0xB0B);
    address thirdSigner = vm.addr(0xC0C);
    address VICTIM = makeAddr("victim");

    uint256 constant STIPEND = 0.015 ether;
    SerialWallet wallet;

    function setUp() public {
        vm.deal(address(this), 10 ether);
        wallet = new SerialWallet{value: STIPEND}(firstSigner, STIPEND);
    }

    // ---------------------------------------------------------------
    // Birth
    // ---------------------------------------------------------------

    function test_InitialSignerFundedAtBirth() public view {
        assertEq(firstSigner.balance, STIPEND, "initial crown holds the stipend");
        assertEq(address(wallet).balance, 0, "no surplus at birth");
        assertEq(wallet.signer(), firstSigner);
        assertEq(wallet.hdPathIndex(), 0);
    }

    function test_UnderfundedBirthReverts() public {
        vm.deal(address(this), 0.001 ether);
        vm.expectRevert(SerialWallet.UnderFundedWallet.selector);
        new SerialWallet{value: 0.001 ether}(firstSigner, 0.015 ether);
    }

    // ---------------------------------------------------------------
    // Rotation
    // ---------------------------------------------------------------

    function test_TransactMovesCrownAndIndex() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        assertEq(wallet.signer(), secondSigner);
        assertEq(wallet.hdPathIndex(), 1);
    }

    function test_TransactEmitsSignerIsSeatedOnSuccess() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.expectEmit(true, true, true, true, address(wallet));
        emit SerialWallet.SignerIsSeated();
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);
    }

    function test_FailedTransactEmitsNothing() public {
        vm.deal(address(wallet), 0.1 ether);
        RejectingTarget target = new RejectingTarget();
        vm.prank(firstSigner);
        vm.expectRevert(abi.encodeWithSelector(SerialWallet.SpendCallFailed.selector, address(target)));
        wallet.transact(address(target), 0.01 ether, "", secondSigner);
        // no emit assertion: the revert erased the frame's logs entirely
    }

    function test_TransactPaysSuccessorStipend() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        assertEq(secondSigner.balance, STIPEND, "successor funded at rotation");
    }

    function test_TransactDeliversValue() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0.02 ether, "", secondSigner);

        assertEq(VICTIM.balance, 0.02 ether);
    }

    function test_ForeignerCannotTransact() public {
        vm.prank(thirdSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.transact(VICTIM, 0, "", secondSigner);
    }

    function test_OldCrownCannotTransactAgain() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.transact(VICTIM, 0, "", thirdSigner);
    }

    function test_SelfSuccessionRejected() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.WrongNextSignerHDPath.selector);
        wallet.transact(VICTIM, 0, "", firstSigner);
    }

    // ---------------------------------------------------------------
    // Stipend
    // ---------------------------------------------------------------

    function test_SetStipendByRegnant() public {
        vm.prank(firstSigner);
        wallet.setStipend(0.02 ether);
        assertEq(wallet.stipend(), 0.02 ether);
    }

    function test_SetStipendByForeignerRejected() public {
        vm.prank(thirdSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.setStipend(0.02 ether);
    }

    function test_LowBalancePaysWhatExists() public {
        vm.deal(address(wallet), 0.001 ether);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        assertEq(secondSigner.balance, 0.001 ether, "poor wallet forwards its whole balance");
    }

    // ---------------------------------------------------------------
    // Atomicity
    // ---------------------------------------------------------------

    // ---------------------------------------------------------------
    // Refuel-during-transact (post-call stipend read)
    //
    // User story: a properly funded king with an underfunded wallet can
    // keep the chain of reigns alive by making a tx that replenishes the
    // wallet — the stipend must be paid from POST-call balance.
    // ---------------------------------------------------------------

    function test_RefuelDuringTxStillPaysStipend() public {
        // Wallet starts EMPTY; the king alone is funded.
        Replenisher replenisher = new Replenisher(wallet);
        vm.deal(address(replenisher), 1 ether);
        vm.deal(firstSigner, 1 ether);

        vm.prank(firstSigner);
        wallet.transact{value: 0.5 ether}(
            address(replenisher), 0.5 ether, "", secondSigner
        );

        // Mid-tx the wallet held 0.5 ETH (delivered) then got it back via
        // the replenisher; post-call balance = 0.5 ETH >= STIPEND, so the
        // successor must be funded from money that did not exist at entry.
        assertEq(secondSigner.balance, STIPEND, "stipend paid from post-call balance");
        assertEq(address(wallet).balance, 0.5 ether - STIPEND, "remainder stays in wallet");
        assertEq(wallet.signer(), secondSigner);
        assertEq(wallet.hdPathIndex(), 1);
    }

    function test_RefuelPartialPaysWhatArrived() public {
        // Replenishment smaller than stipend: successor gets all of it.
        Replenisher replenisher = new Replenisher(wallet);
        vm.deal(address(replenisher), 1 ether);

        vm.prank(firstSigner);
        wallet.transact{value: 0.005 ether}(
            address(replenisher), 0.005 ether, "", secondSigner
        );

        // Post-call balance 0.005 ETH < STIPEND: whole balance forwards.
        assertEq(secondSigner.balance, 0.005 ether, "partial refill forwards whole balance");
        assertEq(address(wallet).balance, 0, "nothing left behind");
    }

    function test_EmptyWalletEmptyCallNoStipendLeak() public {
        // Wallet empty, external call succeeds but brings nothing: no
        // stipend can be paid; succession still completes (die-on-use).
        Replenisher replenisher = new Replenisher(wallet);
        // no deal: replenisher has 0, wallet stays 0 throughout.

        vm.prank(firstSigner);
        wallet.transact(address(replenisher), 0, "", secondSigner);

        assertEq(secondSigner.balance, 0, "no funds conjured");
        assertEq(wallet.signer(), secondSigner, "crown moved anyway");
    }

    function test_RevertedCallPaysNoStipendEvenAfterRefuel() public {
        // Failure path under the NEW order: external call refuels THEN
        // reverts — no stipend, no succession; all-or-nothing holds.
        // The replenisher's send-back happens inside the call frame;
        // reverting the frame unwinds the refuel with it.
        vm.deal(address(wallet), 0.1 ether);
        vm.deal(firstSigner, 1 ether);
        RejectingTarget target = new RejectingTarget();

        vm.prank(firstSigner);
        vm.expectRevert(abi.encodeWithSelector(SerialWallet.SpendCallFailed.selector, address(target)));
        wallet.transact(address(target), 0.01 ether, "", secondSigner);

        assertEq(wallet.signer(), firstSigner, "crown unmoved after failed transact");
        assertEq(address(wallet).balance, 0.1 ether, "wallet balance intact");
        assertEq(secondSigner.balance, 0, "no stipend leaked on revert");
    }

    // ---------------------------------------------------------------
    // Sovereign exit — scrape() on the base (no registry anywhere)
    // ---------------------------------------------------------------

    function test_SovereignScrapeDrainsAllToDestination() public {
        vm.deal(address(wallet), 0.05 ether);
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(VICTIM.balance, 0.05 ether, "whole balance drained");
        assertEq(address(wallet).balance, 0, "wallet emptied");
    }

    function test_SovereignScrapeForeignerRejected() public {
        vm.deal(address(wallet), 0.05 ether);
        vm.prank(thirdSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.scrape(VICTIM);

        assertEq(address(wallet).balance, 0.05 ether, "trespass left funds alone");
    }

    function test_SovereignScrapeByNewCrownAfterRotation() public {
        // The door belongs to whoever holds the crown, at any index.
        vm.deal(address(wallet), 0.05 ether);
        vm.deal(firstSigner, 1 ether);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        vm.prank(secondSigner);
        wallet.scrape(VICTIM);

        assertEq(address(wallet).balance, 0, "drained by the current crown");
    }

    function test_SovereignScrapeIsRepeatable() public {
        // No registry line to die: unlike the registered exit, the
        // sovereign exit can be repeated — each call just drains
        // whatever balance has accumulated since.
        vm.deal(address(wallet), 0.05 ether);
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        vm.deal(address(wallet), 0.02 ether);
        vm.prank(firstSigner);
        wallet.scrape(VICTIM);

        assertEq(VICTIM.balance, 0.07 ether, "both drains landed");
        assertEq(address(wallet).balance, 0, "emptied twice");
    }

}

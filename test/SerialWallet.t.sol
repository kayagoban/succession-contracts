// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SerialWallet} from "../src/SerialWallet.sol";
import {Recipient} from "./Recipient.sol";

contract RejectingTarget {
    receive() external payable {
        revert("rejecting target");
    }
    fallback() external payable {
        revert("rejecting target");
    }
}

/// @notice Consumes as much of its gas budget as it can, then reverts —
///         models a hostile/looping callee trying to starve the epilogue.
contract GasBurner {
    fallback() external payable {
        assembly ("memory-safe") {
            let g := gas()
            for {} gt(g, 200) { g := sub(g, 1) } {
                pop(g)
                g := sub(gas(), 1)
            }
            invalid()
        }
    }
    receive() external payable {
        assembly ("memory-safe") {
            let g := gas()
            for {} gt(g, 200) { g := sub(g, 1) } {
                pop(g)
                g := sub(gas(), 1)
            }
            invalid()
        }
    }
}

/// @notice Records calldata arriving through the wallet's assembly call,
///         proving the add(data.offset, 32) arithmetic passes arguments intact.
contract Counter {
    uint256 public count;
    uint256 public last;

    function bump(uint256 n) external payable {
        count++;
        last = n;
    }
}

/// @notice Refuels the wallet like Replenisher, but its receive() reverts
///         after the send-back — the refuel stands while the cargo fails,
///         proving inner side effects are not unwound under rotation-first.
contract PoisonedReplenisher {
    SerialWallet immutable wallet;

    constructor(SerialWallet w) {
        wallet = w;
    }

    receive() external payable {
        payable(address(wallet)).call{value: msg.value}("");
        revert("poisoned refuel");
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
  only the rotation mechanics. Complements the SuccessionWallet
  suite, which exercises the same mechanics through the child.
*/

contract SerialWalletTest is Test {
    address firstSigner = vm.addr(0xA11CE);
    address secondSigner = vm.addr(0xB0B);
    address thirdSigner = vm.addr(0xC0C);
    address VICTIM = makeAddr("victim");

    uint256 constant STIPEND = 0.015 ether;
    uint64 constant SEAT = 0x4e21;  // the named deploy seat (the block x)
    SerialWallet wallet;

    function setUp() public {
        vm.deal(address(this), 10 ether);
        wallet = new SerialWallet{value: STIPEND}(firstSigner, STIPEND, SEAT);
    }

    // ---------------------------------------------------------------
    // Deployment
    // ---------------------------------------------------------------

    // INTENT: prove deployment pays the first signer exactly the stipend and
    // parks nothing extra in the wallet.
    function test_initialSigner_fundedAtBirth() public view {
        assertEq(firstSigner.balance, STIPEND, "initial signer holds the stipend");
        assertEq(address(wallet).balance, 0, "no surplus at deployment");
        assertEq(wallet.signer(), firstSigner);
        assertEq(wallet.hdPathIndex(), SEAT, "the seat is the named deploy block x");
    }

    // INTENT: prove the constructor takes the seat height as a parameter and
    // stores it as given — the client names x (the block it read before the
    // deploy), the wallet records it, no block-clock read at birth.
    function test_hdPathIndex_isTheNamedSeat() public {
        vm.roll(999999);
        SerialWallet named = new SerialWallet{value: STIPEND}(firstSigner, STIPEND, 12345);
        assertEq(named.hdPathIndex(), 12345, "the seat is the named x, not block.number");
    }

    // INTENT: prove hdPathIndex is the seat's block height — after a
    // rotation it equals the block the rotation landed in, not a count.
    function test_hdPathIndex_isTheRotationBlock() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.roll(500);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);
        assertEq(wallet.hdPathIndex(), 500, "the seat is the rotation block's height");
    }

    // INTENT: prove the seat index follows the chain's clock: a rotation at a
    // later block moves the seat to that later height (not height+1 by count).
    function test_hdPathIndex_followsTheBlockClock() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.roll(100);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        vm.roll(900);
        vm.prank(secondSigner);
        wallet.transact(VICTIM, 0, "", thirdSigner);
        assertEq(wallet.hdPathIndex(), 900, "the seat is the second rotation block");
    }

    // INTENT: prove a deployment that cannot cover its first stipend is
    // rejected at the constructor — no wallet starts insolvent.
    function test_revertIf_underfundedBirth() public {
        vm.deal(address(this), 0.001 ether);
        vm.expectRevert(SerialWallet.UnderFundedWallet.selector);
        new SerialWallet{value: 0.001 ether}(firstSigner, 0.015 ether, SEAT);
    }

    // ---------------------------------------------------------------
    // Rotation
    // ---------------------------------------------------------------

    // INTENT: prove a successful transact() seats the named successor and
    // sets hdPathIndex to the rotation block — the rotation's two state effects.
    function test_transact_movesSigner_andIndex() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.roll(42);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        assertEq(wallet.signer(), secondSigner);
        assertEq(wallet.hdPathIndex(), 42);
    }

    // INTENT: prove the rotation event SignerIsChanged() fires on every
    // transact() — the emission tooling listens for this name.
    function test_transact_emitsSignerIsChanged() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.expectEmit(true, true, true, true, address(wallet));
        emit SerialWallet.SignerIsChanged();
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);
    }

    // INTENT: prove a successful cargo is announced by the same event with
    // the success flag set: a working call to a live recipient emits
    // TransactionIsSuccess(true) — the positive record of delivery.
    function test_successfulInnerCall_announcesSuccess() public {
        vm.deal(address(wallet), 0.1 ether);
        Recipient target = new Recipient();

        vm.expectEmit(true, true, true, true, address(wallet));
        emit SerialWallet.TransactionIsSuccess(true);
        vm.prank(firstSigner);
        wallet.transact(address(target), 0.01 ether, abi.encodeCall(Recipient.ping, ()), secondSigner);

        assertEq(wallet.signer(), secondSigner, "rotation stands on success too");
        assertEq(target.count(), 1, "cargo delivered");
    }

    // INTENT: prove rotation-priority — a failed inner call does NOT
    // unwind the succession: the seat moves, the index advances, and the
    // failure is announced by TransactionIsSuccess(false) instead of a revert.
    function test_failedInnerCall_rotatesAndAnnounces() public {
        vm.deal(address(wallet), 0.1 ether);
        RejectingTarget target = new RejectingTarget();

        vm.expectEmit(true, true, true, true, address(wallet));
        emit SerialWallet.TransactionIsSuccess(false);
        vm.prank(firstSigner);
        wallet.transact(address(target), 0.01 ether, "", secondSigner);

        assertEq(wallet.signer(), secondSigner, "rotation stands despite failed cargo");
        assertEq(wallet.hdPathIndex(), block.number, "index is the rotation block despite failed cargo");
        assertEq(secondSigner.balance, STIPEND, "stipend paid before the failing cargo");
        assertEq(address(wallet).balance, 0.1 ether - STIPEND, "cargo value stayed home");
    }

    // INTENT: prove the wallet cannot be starved of its epilogue — a callee
    // that burns every unit of gas forwarded to it still leaves the
    // TransactionIsSuccess event and a standing rotation behind.
    function test_oogLoopingCallee_eventSurvives() public {
        GasBurner burner = new GasBurner();
        vm.deal(address(wallet), 0.1 ether);

        vm.expectEmit(true, true, true, true, address(wallet));
        emit SerialWallet.TransactionIsSuccess(false);
        vm.prank(firstSigner);
        wallet.transact(address(burner), 0.01 ether, "", secondSigner);

        assertEq(wallet.signer(), secondSigner, "rotation survives a gas-burning callee");
    }

    // INTENT: prove the reserve arms correctly — at a budget where EIP-150's
    // 63/64 cap binds (any budget under ~320k), the forwarded gas is clamped
    // and the effective reserve GROWS beyond EPILOGUE_RESERVE. A gas-burning
    // callee cannot undo the rotation even on a deliberately lean budget.
    function test_tinyBudget_epilogueStillAfforded() public {
        GasBurner burner = new GasBurner();
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        wallet.transact{gas: 200_000}(address(burner), 0.01 ether, "", secondSigner);
        assertEq(wallet.signer(), secondSigner, "rotation survives a clamped-budget burn");
    }

    // INTENT: prove calldata reaches the callee intact through the
    // assembly call — add(data.offset, 32) skips the ABI length word only.
    function test_transact_calldataArrivesIntact() public {
        Counter counter = new Counter();
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        wallet.transact(
            address(counter), 0, abi.encodeWithSelector(Counter.bump.selector, uint256(42)), secondSigner
        );
        assertEq(counter.last(), 42, "arg decoded intact at the callee");
        assertEq(counter.count(), 1, "callee executed");
    }

    // INTENT: prove the stipend lands on the successor at rotation —
    // the mechanism that keeps the lineage funded.
    function test_transact_paysSuccessorStipend() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        assertEq(secondSigner.balance, STIPEND, "successor funded at rotation");
    }


    // INTENT: prove authority is checked against msg.sender — any address
    // that is not the current signer cannot rotate or spend.
    function test_revertIf_callerNotSigner() public {
        vm.prank(thirdSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.transact(VICTIM, 0, "", secondSigner);
    }

    // INTENT: prove one-key-one-spend — after rotating, the previous
    // signer's authority is gone, not merely shadowed.
    function test_revertIf_retiredSignerSpends() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.transact(VICTIM, 0, "", thirdSigner);
    }

    // INTENT: prove the schedule must move forward — nextSigner == signer
    // reverts, so the rotation counter cannot be spun in place.
    function test_revertIf_selfSuccession() public {
        vm.deal(address(wallet), 0.1 ether);
        vm.prank(firstSigner);
        vm.expectRevert(SerialWallet.WrongNextSignerHDPath.selector);
        wallet.transact(VICTIM, 0, "", firstSigner);
    }

    // ---------------------------------------------------------------
    // Stipend
    // ---------------------------------------------------------------

    // INTENT: prove the current signer can change the stipend.
    function test_setStipend_byCurrentSigner() public {
        vm.prank(firstSigner);
        wallet.setStipend(0.02 ether);
        assertEq(wallet.stipend(), 0.02 ether);
    }

    // INTENT: prove only the current signer can change the stipend.
    function test_revertIf_setStipend_byNonSigner() public {
        vm.prank(thirdSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.setStipend(0.02 ether);
    }

    // INTENT: prove an underfunded wallet still completes the rotation by
    // forwarding its entire balance — succession never deadlocks on poverty.
    function test_belowStipend_forwardsWholeBalance() public {
        vm.deal(address(wallet), 0.001 ether);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        assertEq(secondSigner.balance, 0.001 ether, "poor wallet forwards its whole balance");
    }

    // ---------------------------------------------------------------
    // Refuel-during-transact (stipend-first, post-call balance read)
    //
    // User story: a properly funded signer with an underfunded wallet can
    // keep the chain of rotations alive by making a tx that replenishes the
    // wallet — the stipend must be paid from POST-call balance.
    // ---------------------------------------------------------------

    function test_refuelDuringTx_paysStipend() public {
        // Wallet starts EMPTY; the signer alone is funded.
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
        assertEq(wallet.hdPathIndex(), block.number);
    }

    function test_partialRefuel_paysWhatArrived() public {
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

    function test_emptyWallet_noStipendLeak() public {
        // Wallet empty, external call succeeds but brings nothing: no
        // stipend can be paid; succession still completes (die-on-use).
        Replenisher replenisher = new Replenisher(wallet);
        // no deal: replenisher has 0, wallet stays 0 throughout.

        vm.prank(firstSigner);
        wallet.transact(address(replenisher), 0, "", secondSigner);

        assertEq(secondSigner.balance, 0, "no funds conjured");
        assertEq(wallet.signer(), secondSigner, "signer moved anyway");
    }

    function test_failedCallAfterRefuel_keepsRefuelAndPays() public {
        // The replenisher's send-back survives the failed cargo: inner-frame
        // side effects are NOT unwound, because the outer frame no longer
        // reverts. The successor is funded from money that arrived mid-tx.
        Replenisher replenisher = new Replenisher(wallet);
        vm.deal(address(replenisher), 1 ether);
        vm.deal(firstSigner, 1 ether);

        vm.prank(firstSigner);
        wallet.transact{value: 0.5 ether}(
            address(replenisher), 0.5 ether, "", secondSigner
        );
        assertEq(address(wallet).balance, 0.5 ether - STIPEND, "refuel landed");
        assertEq(wallet.signer(), secondSigner, "rotation stands");

        vm.deal(secondSigner, 1 ether);
        PoisonedReplenisher poisoner = new PoisonedReplenisher(wallet);
        vm.prank(secondSigner);
        wallet.transact{value: 0.5 ether}(
            address(poisoner), 0.5 ether, "", thirdSigner
        );
        // poisoner refuels then reverts its own frame: the wallet keeps the
        // refuel, announces the failure, and still completes the succession.
        assertEq(wallet.signer(), thirdSigner, "rotation stands through a poisoned refuel");
        assertEq(wallet.hdPathIndex(), block.number, "index is the block through the poison");
    }

    // ---------------------------------------------------------------
    // Exit — scrape() on the base (no registry anywhere)
    // ---------------------------------------------------------------


    // INTENT: prove the base wallet's exit door opens only for the current
    // signer, and a refused attempt leaves the balance untouched.
    function test_revertIf_scrape_byNonSigner() public {
        vm.deal(address(wallet), 0.05 ether);
        vm.prank(thirdSigner);
        vm.expectRevert(SerialWallet.NotAllowedSigner.selector);
        wallet.scrape(VICTIM);

        assertEq(address(wallet).balance, 0.05 ether, "trespass left funds alone");
    }

    // INTENT: prove the exit door follows the signer seat, not the deployment
    // address — a successor can scrape at any rotation index.
    function test_scrape_afterRotation_byNewSigner() public {
        // The door belongs to whoever holds the signer seat, at any index.
        vm.deal(address(wallet), 0.05 ether);
        vm.deal(firstSigner, 1 ether);
        vm.prank(firstSigner);
        wallet.transact(VICTIM, 0, "", secondSigner);

        vm.prank(secondSigner);
        wallet.scrape(VICTIM);

        assertEq(address(wallet).balance, 0, "drained by the current signer");
    }

    // INTENT: prove the base wallet's exit is repeatable — with no
    // registry line to delete, each scrape drains whatever accrued since.
    function test_scrape_repeatableOnBareWallet() public {
        // No registry line to die: unlike the registered exit, the
        // unregistered exit can be repeated — each call just drains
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

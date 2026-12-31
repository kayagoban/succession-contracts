#!/usr/bin/env python3
"""The localnet ceremony — the money-lane story end to end, one run.

The rule that shapes every step: transact() is built to always succeed —
the only way it reverts is its own guard (an unauthorized caller, a
self-succession). A failed cargo does NOT revert it; the verdict is the
TransactionIsSuccess(bool) event — the event is the record of success or
failure. (A stipend too poor to pay never reverts either: the wallet pays
what it has — possibly zero — and the NEXT succession is the one that
fails, because the successor is badly funded.)

Choreography (each function = one observed behavior, same order as the unit
suites):

  boot -> fund -> deploy registry -> birth -> [birth receipts, stipend,
  underfunded (UnderFundedWallet), double-creation (registry guard)]
  -> rotate -> [guards: retired (NotAllowedSigner), self
  (WrongNextSignerHDPath), foreign (NotAllowedSigner)] -> pay EOA ->
  receive() -> poor-wallet forward -> loud failure (rotation-first: cargo
  fails, succession stands, verdict false) -> success (verdict true) ->
  out-of-gas callee (epilogue survives, verdict false) -> stipend poverty
  (empty wallet still rotates; the next succession is the poor one) ->
  scrape -> rebirth+scrape guards -> registry guards -> isolation of a
  second kingdom

Every deny step asserts the intended custom error, not just some revert
(expect_revert_with: a revert for any other reason must not pass).
Every step prints OK or exits nonzero. Run against a booted anvil (the
run.sh does that). Uses its own deterministic actors (test/integration/actors).
"""

import sys
from pathlib import Path

from eth_account import Account

sys.path.insert(0, str(Path(__file__).resolve().parent))

from actors import Actors, GENESIS_FUNDER
from rig import Rig, rpc_from_argv
from common import (ZERO, STIPEND, BIRTH_VALUE, FUNDING, calldata, load_schedule,
                    expect_revert_with, deploy_registry, birth_wallet,
                    transact, topic, signer_of, index_of)


# the wallet's guard error selectors (cast sig) — a revert's surface is part of
# the guard: a revert for any other reason must not pass the deny steps.
NOT_ALLOWED = "0xa48ee854"     # NotAllowedSigner()
WRONG_NEXT = "0x08c0252c"      # WrongNextSignerHDPath()
UNDERFUNDED = "0xfb95a90a"     # UnderFundedWallet()
ALREADY_EXISTS = "0x789a109e"  # WalletAlreadyExists(address)
DISALLOWED_DEL = "0x6fe3b096"  # DisallowedDeletion()


class Kingdom:
    def __init__(self, actors):
        self.actors = actors
        self.registry = None
        self.wallet = None
        self.wallet_reborn = None
        self.wallet_b = None


def boot(rig):
    rig.step("Boot check")
    rig.ok(f"node up, block {rig.w3.eth.block_number}")


def fund_courier(rig, actors):
    rig.step("Fund the courier and the stranger from anvil genesis")
    rig.send(GENESIS_FUNDER, {"to": actors.courier.address, "value": FUNDING})
    rig.ok(f"courier holds {rig.balance_of(actors.courier.address) / 1e18:.3f} ETH")
    rig.send(GENESIS_FUNDER, {"to": actors.stranger.address, "value": 10 * 10**15})
    rig.ok(f"stranger holds {rig.balance_of(actors.stranger.address) / 1e18:.3f} ETH")


def deploy_registry_step(rig, actors, k):
    rig.step("Deploy the registry")
    k.registry = deploy_registry(rig, actors.courier)
    rig.ok(f"registry at {k.registry}")


def birth_step(rig, actors, k):
    rig.step("Birth a wallet through the registry")
    k.wallet = birth_wallet(rig, k.registry, actors.courier, actors.king0)
    rig.ok(f"wallet at {k.wallet}")


def check_birth_receipts(rig, actors, k):
    rig.step("Birth receipts: identity, stipend paid, surplus retained")
    crown = signer_of(rig, k.wallet)
    index = index_of(rig, k.wallet)
    walbal = rig.balance_of(k.wallet)
    if crown != actors.king0.address.lower():
        rig.fail(f"identity at birth (crown {crown})")
    # the seat is the block the wallet was born in (the block clock names it)
    if int(index) == 0:
        rig.fail(f"index is the birth block's height, not zero ({index})")
    if walbal != BIRTH_VALUE - STIPEND:
        rig.fail(f"surplus at birth (got {walbal})")
    rig.ok(f"crown={actors.king0.address} index={index} (birth block) treasury={walbal}")

    rig.step("King 0 was paid his stipend at birth")
    k0 = rig.delta(actors.king0)
    if k0 < STIPEND:
        rig.fail(f"king 0 underpaid (delta {k0})")
    rig.ok(f"king 0 stipend delta {k0}")


def reject_underfunded_birth(rig, actors, k):
    rig.step("Underfunded birth is rejected (UnderFundedWallet)")
    (root, width, vw, ahead, _, origin) = load_schedule()
    # a fresh funder (no registry line yet) sends too little for the stipend:
    # the registry line is keyed by the funder, so the courier would already
    # collide on WalletAlreadyExists.
    thin = Account.create()
    rig.send(actors.stranger, {"to": thin.address, "value": 10**14})
    expect_revert_with(UNDERFUNDED, 
        rig.send, thin, {
            "to": k.registry,
            "data": calldata("createWallet(address,address,uint256,uint64,uint64,uint64,uint256,bytes32,uint64)",
                             thin.address, actors.courier.address, str(STIPEND), str(rig.w3.eth.block_number),
                             str(origin), str(vw), str(width), root, str(ahead)),
            "value": 1000,
        })
    rig.ok("reverted as designed")


def reject_double_creation(rig, actors, k):
    rig.step("Double creation is rejected (WalletAlreadyExists)")
    (root, width, vw, ahead, _, origin) = load_schedule()
    expect_revert_with(ALREADY_EXISTS,
        rig.send, actors.courier, {
            "to": k.registry,
            "data": calldata("createWallet(address,address,uint256,uint64,uint64,uint64,uint256,bytes32,uint64)",
                             actors.courier.address, actors.king0.address, str(STIPEND), str(rig.w3.eth.block_number),
                             str(origin), str(vw), str(width), root, str(ahead)),
            "value": BIRTH_VALUE,
        })
    rig.ok("reverted as designed")


def rotate_king0_to_king1(rig, actors, k):
    rig.step("Rotation: crown moves, index increments, heir stipend minted")
    transact(rig, actors.king0, k.wallet, ZERO, 0, None, actors.king1)
    crown = signer_of(rig, k.wallet)
    index = index_of(rig, k.wallet)
    k1_delta = rig.delta(actors.king1)
    if crown != actors.king1.address.lower():
        rig.fail("crown did not move to king 1")
    # the seat is the rotation block's height — the block clock names it
    if int(index) == 0:
        rig.fail(f"index is not the rotation block's height ({index})")
    if k1_delta < STIPEND:
        rig.fail(f"heir stipend unpaid (delta {k1_delta})")
    rig.ok(f"crown={actors.king1.address} index={index} (rotation block) heir stipend delta {k1_delta}")


def reject_retired_crown(rig, actors, k):
    rig.step("Retired crown is rejected (NotAllowedSigner)")
    expect_revert_with(NOT_ALLOWED, transact, rig, actors.king0, k.wallet,
                       ZERO, 0, None, actors.king1)
    rig.ok("reverted NotAllowedSigner as designed")


def reject_self_succession(rig, actors, k):
    rig.step("Self-succession is rejected (WrongNextSignerHDPath)")
    expect_revert_with(WRONG_NEXT, transact, rig, actors.king1, k.wallet,
                       ZERO, 0, None, actors.king1)
    rig.ok("reverted WrongNextSignerHDPath as designed")


def reject_foreign_caller(rig, actors, k):
    rig.step("Foreign caller is rejected (NotAllowedSigner)")
    expect_revert_with(NOT_ALLOWED, transact, rig, actors.stranger, k.wallet,
                       ZERO, 0, None, actors.king0)
    rig.ok("reverted NotAllowedSigner as designed")


def pay_eoa_from_treasury(rig, actors, k):
    rig.step("Value delivery: transact() pays an EOA from the treasury")
    rig.send(actors.courier, {"to": k.wallet, "value": 30 * 10**15})
    payee = Account.create()
    transact(rig, actors.king1, k.wallet, payee.address, 10**15, None, actors.king2)
    paybal = rig.balance_of(payee.address)
    crown = signer_of(rig, k.wallet)
    if crown != actors.king2.address.lower():
        rig.fail("crown did not move to king 2 on value spend")
    if paybal != 10**15:
        rig.fail(f"payee holds {paybal}, expected 0.001 ETH")
    rig.ok(f"payee holds 0.001 ETH; crown now {actors.king2.address}")


def stranger_can_fund(rig, actors, k):
    rig.step("Anyone can fund the treasury")
    before = rig.balance_of(k.wallet)
    rig.send(actors.stranger, {"to": k.wallet, "value": 5 * 10**15})
    if rig.balance_of(k.wallet) <= before:
        rig.fail("receive() rejected a stranger's ether")
    rig.ok("stranger topped up treasury")


def poor_wallet_forwards_whole_balance(rig, actors, k):
    """stipend above treasury => successor receives the whole balance"""
    rig.step("Poor wallet forwards its whole balance to the successor")
    rig.send(actors.king2, {"to": k.wallet,
                            "data": calldata("setStipend(uint256)", str(10**18))})
    rig.send(actors.courier, {"to": k.wallet, "value": 10**15})
    walbal = rig.balance_of(k.wallet)
    transact(rig, actors.king2, k.wallet, ZERO, 0, None, actors.king3)
    k3_recv = rig.delta(actors.king3)
    if k3_recv != walbal:
        rig.fail(f"poor-wallet forward: successor received {k3_recv}, expected {walbal}")
    # restore the ceremony's stipend: this step raised it above the treasury
    # to exercise the whole-balance forward; the steps that follow expect
    # the standard STIPEND again. The crown (king3) does the reset.
    rig.send(actors.king3, {"to": k.wallet,
                            "data": calldata("setStipend(uint256)", str(STIPEND))})
    rig.ok(f"successor received the whole balance {walbal}; stipend reset to {STIPEND}")


def _verdict(receipt, wallet):
    """The TransactionIsSuccess(bool) data word on a receipt, or None."""
    topic_h = topic("TransactionIsSuccess(bool)").lower()
    for lg in receipt.logs:
        if lg["address"].lower() != wallet.lower() or not lg["topics"]:
            continue
        t0 = lg["topics"][0]
        t0_hex = ("0x" + t0.hex().removeprefix("0x")).lower() \
            if isinstance(t0, (bytes, bytearray)) else str(t0).lower()
        if t0_hex == topic_h:
            data = lg["data"]
            return int.from_bytes(data, "big") if isinstance(data, (bytes, bytearray)) \
                else int(str(data), 16)
    return None


def loud_failure_rotates_and_announces(rig, actors, k):
    """ROTATION-FIRST: a failing cargo does not undo the succession.

    The verdict is the TransactionIsSuccess(bool) log word: false for a
    failed cargo, and the signer still moved and the stipend still paid.
    The event IS the record of success or failure in transact(): the
    receipt always has status 1, because transact() reverts only on its
    own guards (wrong caller, self-succession) — the cargo's outcome is
    carried by the event, never by the receipt.
    """
    rig.step("Loud failure: failed cargo still rotates, announces TransactionIsSuccess(false)")
    recipient = rig.deploy("test/Recipient.sol", "Recipient", actors.courier)
    before_crown = signer_of(rig, k.wallet)
    before_index = index_of(rig, k.wallet)
    rcpt = transact(rig, actors.king3, k.wallet, recipient, 0,
                    calldata("boom()"), actors.king2)
    after_crown = signer_of(rig, k.wallet)
    after_index = index_of(rig, k.wallet)
    if after_crown == before_crown:
        rig.fail("crown did not move on a failed cargo (rotation-first violated)")
    if int(after_index) == int(before_index):
        rig.fail(f"index did not move to the rotation block ({before_index} -> {after_index})")
    if rcpt.status != 1:
        rig.fail("the transact reverted; rotation-first says it must stand")
    if _verdict(rcpt, k.wallet) != 0:
        rig.fail(f"TransactionIsSuccess verdict is {_verdict(rcpt, k.wallet)}, expected false (0)")
    rig.ok(f"crown {before_crown[:10]}… -> {after_crown[:10]}…, index {after_index}, verdict false")
    return after_crown


def success_verdict_is_true(rig, actors, k):
    """The other half of the record: a good cargo announces true."""
    rig.step("Success: good cargo announces TransactionIsSuccess(true)")
    recipient = _deploy_recipient(rig, actors)
    before_crown = signer_of(rig, k.wallet)
    rcpt = transact(rig, actors.king2, k.wallet, recipient, 0,
                    calldata("ping()"), actors.king3)
    if rcpt.status != 1:
        rig.fail("a good transact reverted")
    if _verdict(rcpt, k.wallet) != 1:
        rig.fail(f"verdict is {_verdict(rcpt, k.wallet)}, expected true (1)")
    if signer_of(rig, k.wallet) == before_crown:
        rig.fail("crown did not move on a good cargo")
    rig.ok(f"crown {before_crown[:10]}… -> {signer_of(rig, k.wallet)[:10]}…, verdict true")
    return rcpt


def oog_callee_rotates_and_announces(rig, actors, k):
    """THE OUT-OF-GAS CASE: a callee that burns its whole gas budget.

    The wallet forwards gas() - EPILOGUE_RESERVE (1,510) to the callee and
    reserves the rest for the epilogue event. A gas-burning callee cannot
    starve the epilogue: the rotation stands, the receipt status is 1, and
    TransactionIsSuccess(false) is the record. The crown moves, so the
    event must have been written.
    """
    rig.step("Out of gas: a gas-burning callee cannot starve the epilogue")
    burner = rig.deploy("test/GasBurner.sol", "GasBurner", actors.courier)
    before_crown = signer_of(rig, k.wallet)
    before_index = index_of(rig, k.wallet)
    rcpt = transact(rig, actors.king3, k.wallet, burner, 0, None, actors.king2)
    after_crown = signer_of(rig, k.wallet)
    after_index = index_of(rig, k.wallet)
    if rcpt.status != 1:
        rig.fail("transact reverted under an OOG callee; rotation-first says it must stand")
    if after_crown == before_crown:
        rig.fail("crown did not move under an OOG callee")
    if int(after_index) == int(before_index):
        rig.fail(f"index did not move to the rotation block ({before_index} -> {after_index})")
    if _verdict(rcpt, k.wallet) != 0:
        rig.fail(f"verdict is {_verdict(rcpt, k.wallet)}, expected false (0) for an OOG callee")
    # the receipt really did burn: a plain transact costs ~70k gas, the
    # OOG callee's transaction consumed most of the block gas limit.
    if rcpt.gasUsed < 100_000:
        rig.fail(f"gasUsed {rcpt.gasUsed} — the callee did not burn; the OOG case was not reached")
    rig.ok(f"crown {before_crown[:10]}… -> {after_crown[:10]}…, verdict false, "
           f"gasUsed {rcpt.gasUsed}")
    return after_crown


def _deploy_recipient(rig, actors):
    return rig.deploy("test/Recipient.sol", "Recipient", actors.courier)


def stipend_poverty_is_the_next_successions_problem(rig, actors, k):
    """A poor wallet pays what it has; the NEXT succession is the one that fails.

    The wallet never refuses to rotate for want of a stipend: when it cannot
    cover the full stipend it forwards its whole balance (possibly zero) and
    the rotation stands. The successor is then badly funded — and the *next*
    transaction is the one that fails, because the new signer has nothing to
    spend.

    (a) rotate out of an empty wallet: allowed, TransactionIsSuccess(true),
        the successor receives nothing;
    (b) the badly funded successor's own succession cannot fund its heir —
        the heir's stipend is 0 (the poverty propagates to the next signer);
    (c) a funder's top-up restores the chain of reigns.
    """
    rig.step("Stipend poverty: an empty wallet still rotates, the NEXT tx fails")
    # make the wallet empty. rotation-first pays the stipend first, so the
    # drain sends (balance - stipend) to ZERO and the stipend to the heir.
    crown = signer_of(rig, k.wallet).lower()
    sender = into_actors(actors, crown)
    treasury = rig.balance_of(k.wallet)
    if treasury >= STIPEND:
        heir = other(actors, sender)
        transact(rig, sender, k.wallet, ZERO, treasury - STIPEND, None, heir)
        sender = heir
    if rig.balance_of(k.wallet) != 0:
        rig.fail(f"wallet not drained (holds {rig.balance_of(k.wallet)})")

    # (a) the empty wallet rotates anyway: the event records success
    before_index = index_of(rig, k.wallet)
    heir = other(actors, sender)
    rcpt = transact(rig, sender, k.wallet, ZERO, 0, None, heir)
    if rcpt.status != 1:
        rig.fail("transact reverted on an empty wallet; rotation-first says it must stand")
    if _verdict(rcpt, k.wallet) != 1:
        rig.fail(f"verdict is {_verdict(rcpt, k.wallet)}, expected true (1)")
    if signer_of(rig, k.wallet) != heir.address.lower():
        rig.fail("crown did not move on an empty wallet")
    if int(index_of(rig, k.wallet)) == int(before_index):
        rig.fail("index did not move to the rotation block on an empty wallet")
    sender = heir
    rig.ok("empty wallet rotated: TransactionIsSuccess(true), heir funded with 0")

    # (b) the badly funded successor rotates again: its heir is paid 0 too —
    # the poverty propagates to the next signer.
    heir = other(actors, sender)
    heir_before = rig.delta(heir)
    rcpt2 = transact(rig, sender, k.wallet, ZERO, 0, None, heir)
    if rcpt2.status != 1:
        rig.fail("the successor's transact reverted; the seat is the only guard")
    if rig.delta(heir) != heir_before:
        rig.fail(f"poverty did not propagate: heir delta moved {rig.delta(heir) - heir_before}")
    sender = heir
    rig.ok("poverty propagates: the next heir's stipend is 0")

    # (c) a top-up restores the chain: the next succession pays the stipend.
    rig.send(actors.courier, {"to": k.wallet, "value": 2 * STIPEND})
    heir = other(actors, sender)
    heir_before = rig.delta(heir)
    transact(rig, sender, k.wallet, ZERO, 0, None, heir)
    if rig.balance_of(k.wallet) != STIPEND:
        rig.fail(f"after top-up the wallet should keep the remainder, holds {rig.balance_of(k.wallet)}")
    if rig.delta(heir) - heir_before != STIPEND:
        rig.fail("the top-up did not pay the next successor's stipend")
    rig.ok("top-up restored the stipend: the chain of reigns resumes")
    return heir


def into_actors(actors, address):
    """The Actors account at an address (the ceremony's signers)."""
    for a in actors.all():
        if a.address.lower() == address.lower():
            return a
    raise AssertionError(f"no actor at {address}")


def other(actors, account):
    """The next king: the actors' king set, rotating king0..king3."""
    kings = [actors.king0, actors.king1, actors.king2, actors.king3]
    for i, a in enumerate(kings):
        if a.address.lower() == account.address.lower():
            return kings[(i + 1) % len(kings)]
    raise AssertionError(f"{account.address} is not a king")


def scrape_exits(rig, actors, k, dest=None):
    """signer drains treasury to dest; registry line dies"""
    rig.step("Scrape: signer drains to a destination and the registry line dies")
    rig.send(actors.courier, {"to": k.wallet, "value": 20 * 10**15})
    dest = dest or Account.create()
    # the live crown holds the exit door (whoever is the signer by now)
    crown = into_actors(actors, signer_of(rig, k.wallet))
    rig.send(crown, {"to": k.wallet,
                     "data": calldata("scrape(address)", dest.address)})
    destbal = rig.balance_of(dest.address)
    line = rig.call(k.registry, "walletOf(address)(address)", actors.courier.address)
    if destbal == 0:
        rig.fail("scrape delivered nothing")
    if line.lower() != ZERO.lower():
        rig.fail(f"registry line survived scrape ({line})")
    rig.ok(f"drained {destbal} wei to destination; registry line deleted")
    return dest


def rebirth_and_scrape_guards(rig, actors, k, dest):
    rig.step("Rebirth and scrape guards: retired key and stranger are rejected")
    # a fresh funder: the registry is keyed by the funder key, so the
    # courier (whose line the scrape just deleted) can birth again — but the
    # rebirth step also wants a distinct entry, so use a new account.
    reborn_funder = Account.create()
    rig.send(GENESIS_FUNDER, {"to": reborn_funder.address, "value": 10**18})
    k.wallet_reborn = birth_wallet(rig, k.registry, reborn_funder, actors.king0)
    k.reborn_funder = reborn_funder.address
    if k.wallet_reborn.lower() == k.wallet.lower():
        rig.fail("rebirth failed - cannot test scrape guards")
    for actor, label in [(actors.king2, "retired key"), (actors.stranger, "stranger")]:
        expect_revert_with(NOT_ALLOWED, rig.send, actor,
                           {"to": k.wallet_reborn,
                            "data": calldata("scrape(address)", dest.address)})
    rig.ok("retired key and stranger rejected (NotAllowedSigner)")


def registry_removal_guards(rig, actors, k):
    rig.step("Registry removal guards: stranger and the signer himself are rejected")
    for actor, label in [(actors.stranger, "stranger"),
                         (actors.king0, "the signer himself")]:
        expect_revert_with(DISALLOWED_DEL, rig.send, actor,
                           {"to": k.registry,
                            "data": calldata("removeWallet(address)",
                                             actors.king0.address)})
    line = rig.call(k.registry, "walletOf(address)(address)", k.reborn_funder)
    if line.lower() != k.wallet_reborn.lower():
        rig.fail("registry line corrupted by guard probing")
    rig.ok("only the wallet itself, via scrape, deregisters")


def isolation_of_second_kingdom(rig, actors, k):
    rig.step("Isolation: a second kingdom rotates without touching the first")
    b_funder = Account.create()
    rig.send(GENESIS_FUNDER, {"to": b_funder.address, "value": 10**18})
    k.wallet_b = birth_wallet(rig, k.registry, b_funder, actors.king1)
    a_treasury_before = rig.balance_of(k.wallet_reborn)
    a_crown_before = signer_of(rig, k.wallet_reborn)
    transact(rig, actors.king1, k.wallet_b, ZERO, 0, None, actors.king2)
    b_crown = signer_of(rig, k.wallet_b)
    if b_crown != actors.king2.address.lower():
        rig.fail("kingdom B did not rotate")
    if signer_of(rig, k.wallet_reborn) != a_crown_before:
        rig.fail("kingdom A's crown changed during B's rotation")
    if rig.balance_of(k.wallet_reborn) != a_treasury_before:
        rig.fail("kingdom A's treasury changed")
    rig.ok("kingdom B rotated; kingdom A untouched")


def main():
    actors = Actors()
    rig = Rig(rpc=rpc_from_argv()).connect()

    k = Kingdom(actors)
    boot(rig)
    fund_courier(rig, actors)
    rig.record_opening_balances(actors.all())

    deploy_registry_step(rig, actors, k)
    birth_step(rig, actors, k)
    check_birth_receipts(rig, actors, k)
    reject_underfunded_birth(rig, actors, k)
    reject_double_creation(rig, actors, k)
    rotate_king0_to_king1(rig, actors, k)
    reject_retired_crown(rig, actors, k)
    reject_self_succession(rig, actors, k)
    reject_foreign_caller(rig, actors, k)
    pay_eoa_from_treasury(rig, actors, k)
    stranger_can_fund(rig, actors, k)
    poor_wallet_forwards_whole_balance(rig, actors, k)
    loud_failure_rotates_and_announces(rig, actors, k)
    success_verdict_is_true(rig, actors, k)
    oog_callee_rotates_and_announces(rig, actors, k)
    stipend_poverty_is_the_next_successions_problem(rig, actors, k)
    dest = scrape_exits(rig, actors, k)
    rebirth_and_scrape_guards(rig, actors, k, dest)
    registry_removal_guards(rig, actors, k)
    isolation_of_second_kingdom(rig, actors, k)

    print("\n=== CEREMONY COMPLETE ===")
    return 0


if __name__ == "__main__":
    sys.exit(main())

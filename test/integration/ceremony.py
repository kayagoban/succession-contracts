#!/usr/bin/env python3
"""The localnet ceremony — the money-lane story end to end, one run.

The contract now has two doors. transact() is the plain spending door: the
current signer calls, the key stays in charge — a failed cargo reverts the
transact (FailedTx), and nothing about the seat moves. lock() is the
handover: the current signer names the successor and proves that address is
the next entry in the committed key list (a Merkle proof against
transactionRoot); only then does the signer move, the index step, the
stipend get paid and SignerIsChanged get announced.

Choreography (each function = one observed behavior):

  boot -> fund -> deploy registry -> birth -> [birth receipts, stipend,
  underfunded (UnderFundedWallet), double-creation (registry guard)]
  -> transact pays an EOA (signer stays!) -> guards (retired/stranger
  NotAllowedSigner) -> lock: happy path + bad proof -> lock guards:
  a proof for the wrong position (BadProof), a foreign key with a proof of
  its own position -> poor wallet forwards whole balance -> an empty wallet
  still locks, the next lock is the poor one -> scrape -> rebirth+scrape
  guards -> registry guards -> isolation of a second kingdom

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
                    transact, lock, topic, signer_of, index_of, KeyTree)


# the wallet's guard error selectors (cast sig) — a revert's surface is part of
# the guard: a revert for any other reason must not pass the deny steps.
NOT_ALLOWED = "0xa48ee854"     # NotAllowedSigner()
BAD_PROOF = "0x7ca55c77"       # BadProof()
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
        self.tree = None


def boot(rig):
    rig.step("Boot check")
    rig.ok(f"node up, block {rig.w3.eth.block_number}")


def fund_courier(rig, actors):
    rig.step("Fund the courier, the stranger and the reserve keys from anvil genesis")
    rig.send(GENESIS_FUNDER, {"to": actors.courier.address, "value": FUNDING})
    rig.ok(f"courier holds {rig.balance_of(actors.courier.address) / 1e18:.3f} ETH")
    rig.send(GENESIS_FUNDER, {"to": actors.stranger.address, "value": 10 * 10**15})
    rig.ok(f"stranger holds {rig.balance_of(actors.stranger.address) / 1e18:.3f} ETH")
    # every committed key except the one the wallet is born to (king0) has to
    # send its own lock later, so each needs gas money of its own — the stipend
    # it receives is subject to the balance check and does not arrive until
    # after the lock it would send.
    for r in actors.kings()[1:]:
        rig.send(GENESIS_FUNDER, {"to": r.address, "value": 10**16})
    rig.ok(f"{len(actors.kings()) - 1} committed keys funded for gas")


def deploy_registry_step(rig, actors, k):
    rig.step("Deploy the registry")
    k.registry = deploy_registry(rig, actors.courier)
    rig.ok(f"registry at {k.registry}")


def birth_step(rig, actors, k):
    rig.step("Birth a wallet through the registry")
    k.tree = KeyTree(actors.kings())
    k.wallet = birth_wallet(rig, k.registry, actors.courier, actors.king0,
                            signers=actors.kings())
    rig.ok(f"wallet at {k.wallet}")


def check_birth_receipts(rig, actors, k):
    rig.step("Birth receipts: identity, stipend paid, surplus retained")
    crown = signer_of(rig, k.wallet)
    index = index_of(rig, k.wallet)
    walbal = rig.balance_of(k.wallet)
    if crown != actors.king0.address.lower():
        rig.fail(f"identity at birth (crown {crown})")
    if int(index) != 0:
        rig.fail(f"index should be 0 at birth, got {index}")
    if walbal != BIRTH_VALUE - STIPEND:
        rig.fail(f"surplus at birth (got {walbal})")
    rig.ok(f"crown={actors.king0.address} index={index} treasury={walbal}")

    rig.step("King 0 was paid his stipend at birth")
    k0 = rig.delta(actors.king0)
    if k0 < STIPEND:
        rig.fail(f"king 0 underpaid (delta {k0})")
    rig.ok(f"king 0 stipend delta {k0}")


def reject_underfunded_birth(rig, actors, k):
    rig.step("Underfunded birth is rejected (UnderFundedWallet)")
    (sched_root, width, vw, ahead, _, origin) = load_schedule()
    # a fresh funder (no registry line yet) sends too little for the stipend:
    # the registry line is keyed by the funder, so the courier would already
    # collide on WalletAlreadyExists.
    thin = Account.create()
    rig.send(actors.stranger, {"to": thin.address, "value": 10**14})
    root = "0x" + k.tree.root.hex()
    expect_revert_with(UNDERFUNDED,
        rig.send, thin, {
            "to": k.registry,
            "data": calldata(
                "createWallet(address,address,uint256,bytes32,uint64,uint32,uint64,uint64,uint256,bytes32,uint64)",
                thin.address, actors.courier.address, str(STIPEND), root,
                str(0), str(rig.block_number()), str(origin), str(vw), str(width), sched_root, str(ahead)),
            "value": 1000,
        })
    rig.ok("reverted as designed")


def reject_double_creation(rig, actors, k):
    rig.step("Double creation is rejected (WalletAlreadyExists)")
    (sched_root, width, vw, ahead, _, origin) = load_schedule()
    root = "0x" + k.tree.root.hex()
    expect_revert_with(ALREADY_EXISTS,
        rig.send, actors.courier, {
            "to": k.registry,
            "data": calldata(
                "createWallet(address,address,uint256,bytes32,uint64,uint32,uint64,uint64,uint256,bytes32,uint64)",
                actors.courier.address, actors.king0.address, str(STIPEND), root,
                str(0), str(rig.block_number()), str(origin), str(vw), str(width), sched_root, str(ahead)),
            "value": BIRTH_VALUE,
        })
    rig.ok("reverted as designed")


def transact_pays_eoa_and_keeps_signer(rig, actors, k):
    rig.step("transact(): the signer pays an EOA and the key stays in charge")
    payee = Account.create()
    before_index = index_of(rig, k.wallet)
    transact(rig, actors.king0, k.wallet, payee.address, 10**15)
    crown = signer_of(rig, k.wallet)
    if crown != actors.king0.address.lower():
        rig.fail(f"signer moved on a plain transact ({crown})")
    if int(index_of(rig, k.wallet)) != int(before_index):
        rig.fail("index moved on a plain transact")
    if rig.balance_of(payee.address) != 10**15:
        rig.fail(f"payee holds {rig.balance_of(payee.address)}, expected 0.001 ether")
    rig.ok(f"payee holds 0.001 ether; signer still {actors.king0.address}")


def reject_foreign_caller(rig, actors, k):
    rig.step("Foreign caller is rejected (NotAllowedSigner)")
    expect_revert_with(NOT_ALLOWED, transact, rig, actors.stranger, k.wallet,
                       ZERO, 0)
    rig.ok("reverted NotAllowedSigner as designed")


def lock_king0_to_king1(rig, actors, k):
    rig.step("lock(): signer moves, index steps, successor stipended")
    lock(rig, actors.king0, k.wallet, actors.king1, k.tree.proof(1))
    crown = signer_of(rig, k.wallet)
    index = index_of(rig, k.wallet)
    k1_delta = rig.delta(actors.king1)
    if crown != actors.king1.address.lower():
        rig.fail("signer did not move to king 1")
    if int(index) != 1:
        rig.fail(f"index should be 1 after one lock, got {index}")
    if k1_delta < STIPEND:
        rig.fail(f"successor stipend unpaid (delta {k1_delta})")
    rig.ok(f"crown={actors.king1.address} index={index} successor stipend delta {k1_delta}")


def reject_retired_signer(rig, actors, k):
    rig.step("Retired signer is rejected (NotAllowedSigner)")
    expect_revert_with(NOT_ALLOWED, transact, rig, actors.king0, k.wallet,
                       ZERO, 0)
    rig.ok("reverted NotAllowedSigner as designed")


def reject_lock_with_bad_proof(rig, actors, k):
    rig.step("lock() with a proof for the wrong position is rejected (BadProof)")
    # king1 is now the signer; the next position is 2 (king2). Present king2
    # with the proof for position 1 instead — a genuine proof, wrong slot.
    expect_revert_with(BAD_PROOF, lock, rig, actors.king1, k.wallet,
                       actors.king2, k.tree.proof(1))
    if signer_of(rig, k.wallet) != actors.king1.address.lower():
        rig.fail("a bad-proof lock still moved the signer")
    rig.ok("reverted BadProof as designed; signer unchanged")


def reject_lock_with_foreign_key(rig, actors, k):
    rig.step("lock() to an address outside the committed list is rejected (BadProof)")
    foreign = Account.create()
    # a well-formed proof for the right slot, but the leaf is a stranger's:
    # the committed root does not contain this address at position 2.
    expect_revert_with(BAD_PROOF, lock, rig, actors.king1, k.wallet,
                       foreign, k.tree.proof(2))
    if signer_of(rig, k.wallet) != actors.king1.address.lower():
        rig.fail("a foreign-key lock still moved the signer")
    rig.ok("reverted BadProof as designed; signer unchanged")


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
    rig.send(actors.king1, {"to": k.wallet,
                            "data": calldata("setStipend(uint256)", str(10**18))})
    rig.send(actors.courier, {"to": k.wallet, "value": 10**15})
    walbal = rig.balance_of(k.wallet)
    lock(rig, actors.king1, k.wallet, actors.king2, k.tree.proof(2))
    k2_recv = rig.delta(actors.king2)
    if k2_recv != walbal:
        rig.fail(f"poor-wallet forward: successor received {k2_recv}, expected {walbal}")
    # restore the ceremony's stipend: this step raised it above the treasury
    # to exercise the whole-balance forward; the steps that follow expect
    # the standard STIPEND again. The signer (king2) does the reset.
    rig.send(actors.king2, {"to": k.wallet,
                            "data": calldata("setStipend(uint256)", str(STIPEND))})
    rig.ok(f"successor received the whole balance {walbal}; stipend reset to {STIPEND}")


def empty_wallet_still_locks(rig, actors, k):
    """An empty wallet still locks; the successor just isn't funded."""
    rig.step("Empty wallet still locks; the successor is funded with 0")
    crown = signer_of(rig, k.wallet).lower()
    sender = into_actors(actors, crown)
    treasury = rig.balance_of(k.wallet)
    if treasury > 0:
        transact(rig, sender, k.wallet, ZERO, treasury)
    if rig.balance_of(k.wallet) != 0:
        rig.fail(f"wallet not drained (holds {rig.balance_of(k.wallet)})")

    heir = other(actors, sender)
    heir_before = rig.delta(heir)
    lock(rig, sender, k.wallet, heir, k.tree.proof(index_of_int(rig, k.wallet) + 1))
    if rig.delta(heir) != heir_before:
        rig.fail("an empty wallet paid its successor something")
    if signer_of(rig, k.wallet) != heir.address.lower():
        rig.fail("signer did not move on an empty wallet")
    rig.ok("empty wallet locked; successor funded with 0")
    return heir


def topup_restores_the_stipend(rig, actors, k, sender):
    """The unfunded successor lives on its gas money; a top-up pays the stipend."""
    rig.step("A top-up restores the chain: the next lock pays the stipend")
    # the successor got no stipend from the empty wallet, so the courier tops
    # up the WALLET (the stipend comes from there) and the sender is already
    # able to pay its own gas out of the funding it got at boot.
    rig.send(actors.courier, {"to": k.wallet, "value": 2 * STIPEND})
    heir = other(actors, sender)
    heir_before = rig.delta(heir)
    lock(rig, sender, k.wallet, heir, k.tree.proof(index_of_int(rig, k.wallet) + 1))
    if rig.balance_of(k.wallet) != STIPEND:
        rig.fail(f"after top-up the wallet should keep the remainder, holds {rig.balance_of(k.wallet)}")
    if rig.delta(heir) - heir_before != STIPEND:
        rig.fail("the top-up did not pay the next successor's stipend")
    rig.ok("top-up restored the stipend: the chain resumes")
    return heir


def index_of_int(rig, wallet):
    return int(index_of(rig, wallet))


def into_actors(actors, address):
    """The Actors account at an address (any committed key, or the workers)."""
    for a in actors.kings() + [actors.courier, actors.stranger]:
        if a.address.lower() == address.lower():
            return a
    raise AssertionError(f"no actor at {address}")


def other(actors, account):
    """The next key in the committed list after `account`."""
    keys = actors.kings()
    for i, a in enumerate(keys):
        if a.address.lower() == account.address.lower():
            return keys[i + 1]
    raise AssertionError(f"{account.address} is not in the committed list")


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
    k.wallet_reborn = birth_wallet(rig, k.registry, reborn_funder, actors.king0,
                                   signers=actors.kings())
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
    rig.step("Isolation: a second kingdom locks without touching the first")
    b_funder = Account.create()
    rig.send(GENESIS_FUNDER, {"to": b_funder.address, "value": 10**18})
    k.wallet_b = birth_wallet(rig, k.registry, b_funder, actors.king1,
                              signers=actors.kings()[1:5])
    a_treasury_before = rig.balance_of(k.wallet_reborn)
    a_crown_before = signer_of(rig, k.wallet_reborn)
    # kingdom B commits to the list starting at king1, so its first lock is
    # position 1 — king2.
    b_tree = KeyTree(actors.kings()[1:5])
    lock(rig, actors.king1, k.wallet_b, actors.king2, b_tree.proof(1))
    b_crown = signer_of(rig, k.wallet_b)
    if b_crown != actors.king2.address.lower():
        rig.fail("kingdom B did not lock")
    if signer_of(rig, k.wallet_reborn) != a_crown_before:
        rig.fail("kingdom A's crown changed during B's lock")
    if rig.balance_of(k.wallet_reborn) != a_treasury_before:
        rig.fail("kingdom A's treasury changed")
    rig.ok("kingdom B locked; kingdom A untouched")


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
    transact_pays_eoa_and_keeps_signer(rig, actors, k)
    reject_foreign_caller(rig, actors, k)
    lock_king0_to_king1(rig, actors, k)
    reject_retired_signer(rig, actors, k)
    reject_lock_with_bad_proof(rig, actors, k)
    reject_lock_with_foreign_key(rig, actors, k)
    stranger_can_fund(rig, actors, k)
    poor_wallet_forwards_whole_balance(rig, actors, k)
    sender = empty_wallet_still_locks(rig, actors, k)
    topup_restores_the_stipend(rig, actors, k, sender)
    dest = scrape_exits(rig, actors, k)
    rebirth_and_scrape_guards(rig, actors, k, dest)
    registry_removal_guards(rig, actors, k)
    isolation_of_second_kingdom(rig, actors, k)

    print("\n=== CEREMONY COMPLETE ===")
    return 0


if __name__ == "__main__":
    sys.exit(main())

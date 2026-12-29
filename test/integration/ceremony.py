#!/usr/bin/env python3
"""The localnet ceremony — the money-lane story end to end, one run.

Choreography (each function = one observed behavior, same order as the unit
suites):

  boot -> fund -> deploy registry -> birth -> [birth receipts, stipend,
  underfunded, double-creation] -> rotate -> [guards: retired, self, foreign]
  -> pay EOA -> receive() -> poor-wallet -> loud failure (rotation-first:
  cargo fails, succession stands and the verdict is the TransactionIsSuccess
  log word) -> scrape -> rebirth+scrape guards -> registry guards -> isolation
  of a second kingdom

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
                    expect_revert, deploy_registry, birth_wallet, transact, topic,
                    signer_of, index_of)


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
    if index != "0":
        rig.fail(f"index nonzero at birth ({index})")
    if walbal != BIRTH_VALUE - STIPEND:
        rig.fail(f"surplus at birth (got {walbal})")
    rig.ok(f"crown={actors.king0.address} index=0 treasury={walbal}")

    rig.step("King 0 was paid his stipend at birth")
    k0 = rig.delta(actors.king0)
    if k0 < STIPEND:
        rig.fail(f"king 0 underpaid (delta {k0})")
    rig.ok(f"king 0 stipend delta {k0}")


def reject_underfunded_birth(rig, actors, k):
    rig.step("Underfunded birth is rejected")
    (root, width, vw, ahead, _) = load_schedule()
    expect_revert(
        rig.send, actors.courier, {
            "to": k.registry,
            "data": calldata("createWallet(address,uint256,uint64,uint256,bytes32,uint64)",
                             actors.courier.address, str(STIPEND), str(vw),
                             str(width), root, str(ahead)),
            "value": 1000,
        })
    rig.ok("reverted as designed")


def reject_double_creation(rig, actors, k):
    rig.step("Double creation is rejected")
    (root, width, vw, ahead, _) = load_schedule()
    expect_revert(
        rig.send, actors.courier, {
            "to": k.registry,
            "data": calldata("createWallet(address,uint256,uint64,uint256,bytes32,uint64)",
                             actors.king0.address, str(STIPEND), str(vw),
                             str(width), root, str(ahead)),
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
    if index != "1":
        rig.fail(f"index did not increment ({index})")
    if k1_delta < STIPEND:
        rig.fail(f"heir stipend unpaid (delta {k1_delta})")
    rig.ok(f"crown={actors.king1.address} index=1 heir stipend delta {k1_delta}")


def reject_retired_crown(rig, actors, k):
    rig.step("Retired crown is rejected")
    expect_revert(transact, rig, actors.king0, k.wallet, ZERO, 0, None, actors.king1)
    rig.ok("reverted as designed")


def reject_self_succession(rig, actors, k):
    rig.step("Self-succession is rejected")
    expect_revert(transact, rig, actors.king1, k.wallet, ZERO, 0, None, actors.king1)
    rig.ok("reverted as designed")


def reject_foreign_caller(rig, actors, k):
    rig.step("Foreign caller is rejected")
    expect_revert(transact, rig, actors.stranger, k.wallet, ZERO, 0, None, actors.king0)
    rig.ok("reverted as designed")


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
    rig.ok(f"successor received the whole balance {walbal}")


def loud_failure_rotates_and_announces(rig, actors, k):
    """ROTATION-FIRST: a failing cargo does not undo the succession.

    The verdict is the TransactionIsSuccess(bool) log word: false for a
    failed cargo, and the signer still moved and the stipend still paid.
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
    if int(after_index) != int(before_index) + 1:
        rig.fail(f"index did not advance on a failed cargo ({before_index} -> {after_index})")
    if rcpt.status != 1:
        rig.fail("the transact reverted; rotation-first says it must stand")
    # the verdict log word: TransactionIsSuccess(false) — the event carries
    # no indexed args; the data is the ABI-encoded bool (0 = false).
    topic_h = topic("TransactionIsSuccess(bool)").lower()
    verdict = None
    for lg in rcpt.logs:
        if lg["address"].lower() != k.wallet.lower() or not lg["topics"]:
            continue
        t0 = lg["topics"][0]
        t0_hex = ("0x" + t0.hex().removeprefix("0x")).lower() if isinstance(t0, (bytes, bytearray)) else str(t0).lower()
        if t0_hex == topic_h:
            data = lg["data"]
            verdict = int.from_bytes(data, "big") if isinstance(data, (bytes, bytearray)) else int(str(data), 16)
            break
    if verdict is None:
        rig.fail("no TransactionIsSuccess log on the failed-cargo receipt")
    if verdict != 0:
        rig.fail(f"TransactionIsSuccess verdict is {verdict}, expected false (0)")
    rig.ok(f"crown {before_crown[:10]}… -> {after_crown[:10]}…, index {after_index}, verdict false")
    return after_crown


def scrape_exits(rig, actors, k, dest=None):
    """signer drains treasury to dest; registry line dies"""
    rig.step("Scrape: signer drains to a destination and the registry line dies")
    rig.send(actors.courier, {"to": k.wallet, "value": 20 * 10**15})
    dest = dest or Account.create()
    # the current signer after the failed-cargo rotation is king2
    rig.send(actors.king2, {"to": k.wallet,
                            "data": calldata("scrape(address)", dest.address)})
    destbal = rig.balance_of(dest.address)
    line = rig.call(k.registry, "walletOf(address)(address)", actors.king0.address)
    if destbal == 0:
        rig.fail("scrape delivered nothing")
    if line.lower() != ZERO.lower():
        rig.fail(f"registry line survived scrape ({line})")
    rig.ok(f"drained {destbal} wei to destination; registry line deleted")
    return dest


def rebirth_and_scrape_guards(rig, actors, k, dest):
    rig.step("Rebirth and scrape guards: retired key and stranger are rejected")
    k.wallet_reborn = birth_wallet(rig, k.registry, actors.courier, actors.king0)
    if k.wallet_reborn.lower() == k.wallet.lower():
        rig.fail("rebirth failed - cannot test scrape guards")
    for actor, label in [(actors.king2, "retired key"), (actors.stranger, "stranger")]:
        expect_revert(rig.send, actor,
                      {"to": k.wallet_reborn,
                       "data": calldata("scrape(address)", dest.address)})
    rig.ok("retired key and stranger rejected")


def registry_removal_guards(rig, actors, k):
    rig.step("Registry removal guards: stranger and the signer himself are rejected")
    for actor, label in [(actors.stranger, "stranger"),
                         (actors.king0, "the signer himself")]:
        expect_revert(rig.send, actor,
                      {"to": k.registry,
                       "data": calldata("removeWallet(address)",
                                        actors.king0.address)})
    line = rig.call(k.registry, "walletOf(address)(address)", actors.king0.address)
    if line.lower() != k.wallet_reborn.lower():
        rig.fail("registry line corrupted by guard probing")
    rig.ok("only the wallet itself, via scrape, deregisters")


def isolation_of_second_kingdom(rig, actors, k):
    rig.step("Isolation: a second kingdom rotates without touching the first")
    k.wallet_b = birth_wallet(rig, k.registry, actors.courier, actors.king1)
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
    dest = scrape_exits(rig, actors, k)
    rebirth_and_scrape_guards(rig, actors, k, dest)
    registry_removal_guards(rig, actors, k)
    isolation_of_second_kingdom(rig, actors, k)

    print("\n=== CEREMONY COMPLETE ===")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""The refuel-during-transact story on a live localnet.

A properly funded signer with an empty wallet keeps the chain alive.

Under the new design a plain transact() moves value out and leaves the key
in charge; a follow-up lock() then pays the successor's stipend out of the
wallet's balance. So the story is:

  - the wallet is drained to zero; the signer calls transact() aimed at the
    Refueler with the whole attached value as the cargo;
  - the Refueler bounces that value straight back to the wallet during the
    cargo call — the wallet's balance rises mid-tx;
  - after the call the wallet holds the value again, which funds the NEXT
    lock's stipend — the chain of reigns survives.

Mirrors the unit story (test/SerialWallet.t.sol, Replenisher).
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from actors import Actors, GENESIS_FUNDER
from rig import Rig, rpc_from_argv
from common import (ZERO, STIPEND, BIRTH_VALUE, calldata, deploy_registry,
                    birth_wallet, transact, lock, signer_of, index_of, KeyTree)


def main():
    actors = Actors()
    rig = Rig(rpc=rpc_from_argv()).connect()

    rig.step("Fund courier and the key list from anvil genesis")
    rig.send(GENESIS_FUNDER, {"to": actors.courier.address,
                              "value": BIRTH_VALUE + 10**17})
    # king0 is the signer that attaches the refuel value, so it needs enough
    # to attach it and still keep gas for the lock that follows.
    rig.send(GENESIS_FUNDER, {"to": actors.king0.address,
                              "value": 4 * STIPEND + 2 * 10**16})
    rig.send(GENESIS_FUNDER, {"to": actors.king1.address,
                              "value": 4 * STIPEND + 2 * 10**16})
    for k in actors.kings()[1:]:
        rig.send(GENESIS_FUNDER, {"to": k.address, "value": 10**16})
    # the actors are the same derived keys every scenario uses; record the
    # opening balances after the funding so every receipt below is a DELTA.
    rig.record_opening_balances(actors.all())

    rig.step("Deploy registry and birth a fresh wallet")
    tree = KeyTree(actors.kings())
    registry = deploy_registry(rig, actors.courier)
    wallet = birth_wallet(rig, registry, actors.courier, actors.king0,
                          signers=actors.kings())
    crown = signer_of(rig, wallet)
    if crown != actors.king0.address.lower():
        rig.fail(f"signer is {crown}, expected {actors.king0.address}")
    rig.ok(f"fresh wallet {wallet} born to king0")

    rig.step("Drain the wallet to zero (underfund it deliberately)")
    treasury = rig.balance_of(wallet)
    if treasury < STIPEND:
        rig.fail(f"wallet too poor to drain (holds {treasury}, stipend {STIPEND})")
    # move the whole treasury out with a plain transact — the key stays in charge.
    transact(rig, actors.king0, wallet, ZERO, treasury)
    if rig.balance_of(wallet) != 0:
        rig.fail(f"wallet not drained after full-balance spend "
                 f"(holds {rig.balance_of(wallet)})")
    rig.ok("wallet drained to zero; king0 still the signer")

    rig.step("Deploy the Refueler target (bounces value back to the wallet)")
    refueler = rig.deploy_with_args("test/Refueler.sol", "Refueler",
                                    actors.courier,
                                    constructor_args=[wallet])
    rig.ok(f"refueler at {refueler}")

    rig.step("THE STORY: empty wallet, funded signer, refueling transact")
    # attach the value with the spend — msg.value lands in the wallet, the
    # cargo forwards it to the Refueler, which bounces it straight back.
    # The signer only holds what it was given at birth plus its gas money,
    # so the attachment comes out of that, not a made-up constant.
    attach = rig.balance_of(actors.king0.address) - 10**16  # keep gas for later
    if attach < STIPEND:
        rig.fail(f"signer too poor to refuel (holds {rig.balance_of(actors.king0.address)})")
    rig.send(actors.king0, {
        "to": wallet,
        "value": attach,
        "data": calldata("transact(address,uint256,bytes)",
                         refueler, str(attach), "0x"),
    })

    rig.step("Receipts: the wallet is refueled by the transact")
    walbal = rig.balance_of(wallet)
    if walbal != attach:
        rig.fail(f"wallet holds {walbal}, expected {attach} (refueled)")
    if signer_of(rig, wallet) != actors.king0.address.lower():
        rig.fail("signer moved on a plain transact")
    rig.ok(f"story HOLDS: wallet retains {walbal / 1e18:.4f} ETH (refueled)")

    rig.step("The refueled balance funds the NEXT handover")
    # the lock pays the stipend out of the wallet's balance, which only the
    # refuel left solvent.
    lock(rig, actors.king0, wallet, actors.king1, tree.proof(1))
    k1bal = rig.delta(actors.king1)
    if k1bal != STIPEND:
        rig.fail(f"king1 stipend delta is {k1bal}, expected {STIPEND}")
    if signer_of(rig, wallet) != actors.king1.address.lower():
        rig.fail("signer did not pass to king1")
    if rig.balance_of(wallet) != attach - STIPEND:
        rig.fail(f"wallet holds {rig.balance_of(wallet)}, expected {attach - STIPEND}")
    rig.ok("chain of reigns ALIVE: king1 in charge and stipended")

    print()
    print("INTEGRATION PASS: refuel-during-transact holds on live localnet")
    return 0


if __name__ == "__main__":
    sys.exit(main())

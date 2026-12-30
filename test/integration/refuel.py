#!/usr/bin/env python3
"""The refuel-during-transact story on a live localnet.

A properly funded king with an empty wallet keeps the chain of reigns alive.

Under the rotation-first design `transact()` pays the successor's stipend
BEFORE the cargo (from the balance the call brings in), then runs the cargo
under the wallet's remaining balance. So the story is:

  - king1 signs transact{value: 4*STIPEND} aimed at the Refueler, with the
    cargo value 3*STIPEND (what remains after the stipend is paid first).
  - the Refueler bounces the 3*STIPEND back to the wallet during the cargo
    call — the wallet's balance rises mid-tx.
  - after the call the wallet still holds 3*STIPEND, which funds the NEXT
    succession's stipend (king2 -> king3) — the chain of reigns survives.

Mirrors the unit story (test/SerialWallet.t.sol, Replenisher).
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from actors import Actors, GENESIS_FUNDER
from rig import Rig, rpc_from_argv
from common import (ZERO, STIPEND, BIRTH_VALUE, calldata, deploy_registry,
                    birth_wallet, transact, signer_of, index_of)


def main():
    actors = Actors()
    rig = Rig(rpc=rpc_from_argv()).connect()
    # the actors are the same derived keys every scenario uses; record the
    # opening balances so every receipt below is a DELTA, not an absolute.
    rig.record_opening_balances([actors.courier, actors.king0, actors.king1,
                                 actors.king2, actors.king3, actors.stranger])

    rig.step("Fund courier and king1 from anvil genesis")
    rig.send(GENESIS_FUNDER, {"to": actors.courier.address,
                              "value": BIRTH_VALUE + 10**17})
    rig.send(GENESIS_FUNDER, {"to": actors.king1.address,
                              "value": 4 * STIPEND + 2 * 10**16})

    rig.step("Deploy registry and birth a fresh wallet")
    registry = deploy_registry(rig, actors.courier)
    wallet = birth_wallet(rig, registry, actors.courier, actors.king0)
    crown = signer_of(rig, wallet)
    if crown != actors.king0.address.lower():
        rig.fail(f"crown is {crown}, expected {actors.king0.address}")
    rig.ok(f"fresh wallet {wallet} crowned at king0")

    rig.step("Drain the wallet to zero (underfund it deliberately)")
    # rotation-first: the stipend to the successor is paid BEFORE the cargo,
    # so to leave the wallet empty after the succession the cargo takes
    # balance - stipend. (king0's transact pays king1 the stipend, then
    # sends the rest to DEAD: king1 becomes signer of an empty wallet.)
    treasury = rig.balance_of(wallet)
    if treasury < STIPEND:
        rig.fail(f"wallet too poor to drain (holds {treasury}, stipend {STIPEND})")
    transact(rig, actors.king0, wallet, ZERO, treasury - STIPEND, None, actors.king1)
    if rig.balance_of(wallet) != 0:
        rig.fail(f"wallet not drained after full-balance spend "
                 f"(holds {rig.balance_of(wallet)})")
    crown = signer_of(rig, wallet)
    if crown != actors.king1.address.lower():
        rig.fail(f"crown did not pass to king1 ({crown})")
    rig.ok("wallet drained; king1 signer over an empty wallet")

    rig.step("Deploy the Refueler target (bounces value back to the wallet)")
    refueler = rig.deploy_with_args("test/Refueler.sol", "Refueler",
                                    actors.courier,
                                    constructor_args=[wallet])
    rig.ok(f"refueler at {refueler}")

    rig.step("THE STORY: empty wallet, funded king, refueling transact")
    # attach 4*STIPEND; the stipend (paid first) takes STIPEND, the cargo
    # carries what is left (3*STIPEND) and the Refueler bounces it back.
    attached = 4 * STIPEND
    cargo = attached - STIPEND
    rig.send(actors.king1, {
        "to": wallet,
        "value": attached,
        "data": calldata("transact(address,uint256,bytes,address)",
                         refueler, str(cargo), "0x",
                         actors.king2.address),
    })

    rig.step("Receipts: succession landed, cargo refueled the wallet")
    crown = signer_of(rig, wallet)
    if crown != actors.king2.address.lower():
        rig.fail(f"crown did not pass to king2 ({crown})")
    # the seat is the rotation block's height — nonzero, and the block the
    # transact landed in
    idx = int(index_of(rig, wallet))
    if idx == 0 or idx != rig.w3.eth.block_number:
        rig.fail(f"hdPathIndex is {idx}, expected the rotation block {rig.w3.eth.block_number}")
    k2bal = rig.delta(actors.king2)
    if k2bal != STIPEND:
        rig.fail(f"king2 delta {k2bal}, expected exactly STIPEND {STIPEND}")
    walbal = rig.balance_of(wallet)
    if walbal != attached - STIPEND:
        rig.fail(f"wallet holds {walbal}, expected {attached - STIPEND}")
    rig.ok(f"story HOLDS: king2 stipended {STIPEND / 1e18:.4f} ETH,"
           f" wallet retains {walbal / 1e18:.4f} ETH (refueled)")

    rig.step("The refueled balance funds the NEXT succession")
    # king2 rotates to king3 using wallet funds — possible ONLY because the
    # refuel left the wallet solvent (it pays the stipend first, then 0 cargo).
    transact(rig, actors.king2, wallet, ZERO, 0, None, actors.king3)
    k3bal = rig.delta(actors.king3)
    if k3bal != STIPEND:
        rig.fail(f"king3 stipend delta is {k3bal}, expected {STIPEND}")
    crown = signer_of(rig, wallet)
    if crown != actors.king3.address.lower():
        rig.fail(f"crown did not pass to king3 ({crown})")
    rig.ok("chain of reigns ALIVE: king3 crowned and stipended")

    print()
    print("INTEGRATION PASS: refuel-during-transact holds on live localnet")
    return 0


if __name__ == "__main__":
    sys.exit(main())

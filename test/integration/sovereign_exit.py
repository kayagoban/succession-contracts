#!/usr/bin/env python3
"""The sovereign-exit story on a live localnet.

A registry-less SerialWallet — the sovereign wallet — exits: the current
signer drains the whole balance to a destination, repeatable, with no
registry line anywhere. The registered override (SuccessionWallet.scrape)
keeps its atomic registry death; this proves the BASE exit that the override
widens.

Mirrors the unit story (test/SerialWallet.t.sol, sovereign scrape tests).
Redeployment is part of the test: a bare SerialWallet is deployed fresh on
every run, so the suite exercises the current bytecode whatever it is.
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from actors import Actors, GENESIS_FUNDER
from rig import Rig, rpc_from_argv
from common import (STIPEND, calldata, expect_revert_with, transact, lock,
                    signer_of, index_of, KeyTree)

DEST = "0x000000000000000000000000000000000000dEaD"

# the scrape guard's error selector (cast sig "NotAllowedSigner()")
NOT_ALLOWED = "0xa48ee854"


def main():
    actors = Actors()
    rig = Rig(rpc=rpc_from_argv()).connect()

    rig.step("Fund the founder and the key list from anvil genesis")
    rig.send(GENESIS_FUNDER, {"to": actors.king0.address, "value": 10**17})
    for k in actors.kings()[1:]:
        rig.send(GENESIS_FUNDER, {"to": k.address, "value": 10**16})

    rig.step("Deploy a bare SerialWallet (current bytecode, no registry)")
    tree = KeyTree(actors.kings())
    wallet = rig.deploy_with_args(
        "src/SerialWallet.sol", "SerialWallet", actors.king0,
        constructor_args=[actors.king0.address, "0x" + tree.root.hex(),
                          str(STIPEND), str(rig.block_number())],
        value=STIPEND)
    rig.ok(f"sovereign wallet at {wallet}")

    rig.step("Birth receipts: signer, index, stipend paid")
    crown = signer_of(rig, wallet)
    if crown != actors.king0.address.lower():
        rig.fail(f"signer is {crown}, expected {actors.king0.address}")
    if index_of(rig, wallet) != "0":
        rig.fail(f"index is {index_of(rig, wallet)}, expected 0")
    if rig.balance_of(actors.king0.address) < STIPEND:
        rig.fail("founder stipend missing")
    rig.ok(f"signer={crown} index=0 founder paid")

    rig.step("Fund the wallet treasury")
    rig.send(GENESIS_FUNDER, {"to": wallet, "value": 4 * STIPEND})
    if rig.balance_of(wallet) != 4 * STIPEND:
        rig.fail("top-up did not land")

    rig.step("Lock once: the new signer holds the exit door")
    lock(rig, actors.king0, wallet, actors.king1, tree.proof(1))
    crown = signer_of(rig, wallet)
    if crown != actors.king1.address.lower():
        rig.fail(f"signer did not pass to king1 ({crown})")
    if index_of(rig, wallet) != "1":
        rig.fail(f"index is {index_of(rig, wallet)}, expected 1")
    rig.ok("lock landed; the new signer holds the exit door")

    rig.step("THE STORY: sovereign scrape by the current signer")
    bal_before = rig.balance_of(wallet)
    dest_before = rig.balance_of(DEST)
    rig.send(actors.king1, {"to": wallet,
                            "data": calldata("scrape(address)", DEST)})
    if rig.balance_of(wallet) != 0:
        rig.fail(f"wallet not drained (holds {rig.balance_of(wallet)})")
    if rig.balance_of(DEST) - dest_before != bal_before:
        rig.fail("drain did not land at the destination")
    rig.ok(f"sovereign exit: {bal_before} wei drained to destination")

    rig.step("Sovereign exit is repeatable (no registry line to die)")
    rig.send(GENESIS_FUNDER, {"to": wallet, "value": STIPEND})
    rig.send(actors.king1, {"to": wallet,
                            "data": calldata("scrape(address)", DEST)})
    if rig.balance_of(wallet) != 0:
        rig.fail(f"second scrape failed (wallet holds {rig.balance_of(wallet)})")
    rig.ok("second exit drained the new balance — repeatable, as designed")

    rig.step("Foreign scrape rejected by the signer guard (NotAllowedSigner)")
    expect_revert_with(NOT_ALLOWED, rig.send, actors.stranger,
                       {"to": wallet, "data": calldata("scrape(address)", DEST)})
    rig.ok("reverted NotAllowedSigner as designed")

    print()
    print("INTEGRATION PASS: sovereign exit holds on live localnet")
    return 0


if __name__ == "__main__":
    sys.exit(main())

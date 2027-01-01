#!/usr/bin/env python3
"""The SignerIsChanged announcement on a live localnet.

The wallet announces every handover itself (event SignerIsChanged()), so a
watcher hears a succession regardless of which transaction carried it — and
the handover is now lock(), not a spend.

The story: a bare SerialWallet is deployed fresh (current bytecode) and
locks twice. Each lock's receipt carries exactly the SignerIsChanged topic
at the wallet's address, and an eth_getLogs sweep over both handovers finds
both announcements — the read the plugin's watcher performs.

Mirrors the unit story (test/SerialWallet.t.sol, the lock event test).
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from actors import Actors, GENESIS_FUNDER
from rig import Rig, rpc_from_argv
from common import STIPEND, lock, topic, signer_of, KeyTree

DEST = "0x000000000000000000000000000000000000dEaD"


def _hx(t):
    h = t.hex() if hasattr(t, "hex") else str(t)
    return h if h.startswith("0x") else "0x" + h


def main():
    actors = Actors()
    rig = Rig(rpc=rpc_from_argv()).connect()

    TOPIC = _hx(topic("SignerIsChanged()"))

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

    rig.step("Lock once (index 0 -> 1)")
    rcpt1 = lock(rig, actors.king0, wallet, actors.king1, tree.proof(1))
    if signer_of(rig, wallet) != actors.king1.address.lower():
        rig.fail("signer did not pass to king1")

    rig.step("Receipt 1: exactly one SignerIsChanged in the tx's logs")
    topics1 = [_hx(lg["topics"][0]) for lg in rcpt1.logs
               if lg["address"].lower() == wallet.lower() and lg["topics"]]
    if topics1.count(TOPIC) != 1:
        rig.fail(f"handover 1: {topics1.count(TOPIC)} SignerIsChanged logs, expected 1")
    rig.ok(f"first handover announced: {TOPIC[:18]}… at wallet address")

    rig.step("Lock again (index 1 -> 2)")
    rcpt2 = lock(rig, actors.king1, wallet, actors.king2, tree.proof(2))
    if signer_of(rig, wallet) != actors.king2.address.lower():
        rig.fail("signer did not pass to king2")

    rig.step("Receipt 2: exactly one announcement again")
    topics2 = [_hx(lg["topics"][0]) for lg in rcpt2.logs
               if lg["address"].lower() == wallet.lower() and lg["topics"]]
    if topics2.count(TOPIC) != 1:
        rig.fail(f"handover 2: {topics2.count(TOPIC)} SignerIsChanged logs, expected 1")
    rig.ok("second handover announced")

    rig.step("THE WATCHER'S READ: eth_getLogs sweep finds every handover")
    logs = rig.w3.eth.get_logs({
        "fromBlock": 0, "toBlock": "latest",
        "address": rig.w3.to_checksum_address(wallet),
        "topics": [TOPIC],
    })
    blocks = sorted(lg["blockNumber"] for lg in logs)
    if len(logs) != 2:
        rig.fail(f"get_logs found {len(logs)} SignerIsChanged logs, expected 2")
    if blocks != [rcpt1.blockNumber, rcpt2.blockNumber]:
        rig.fail(f"announcement blocks {blocks} do not match receipts "
                 f"{[rcpt1.blockNumber, rcpt2.blockNumber]}")
    rig.ok(f"the watcher's query hears every handover: blocks {blocks}")

    print()
    print("INTEGRATION PASS: SignerIsChanged announced on silicon, hearable by get_logs")
    return 0


if __name__ == "__main__":
    sys.exit(main())

"""Shared ceremony vocabulary for the integration suite.

Registry deploy, wallet birth, the one-press transact, the schedule fixture,
event topics and the revert-expectation helper — the pieces every scenario
imports so the suite speaks one dialect (the contracts').
"""

import json
import subprocess
from pathlib import Path

ZERO = "0x" + "00" * 20

# the schedule fixture: a real mined schedule over the mock message lane, its
# vanilla root computed by the library's own builder (and by the contract's
# SerialRootBuilder). The wallet's schedule is inert for the money-lane
# scenarios — only the serial message scenario exercises it.
FIXTURE_PATH = Path(__file__).resolve().parent.parent / "fixtures" / "schedule-mock.json"

# money-lane constants (the ceremony's founding stipend and birth value)
STIPEND = 25 * 10**15          # 0.025 ETH
BIRTH_VALUE = 4 * STIPEND      # birth stipend + 3 successions
FUNDING = int(0.50 * 10**18)   # courier top-up per run


def calldata(fn_sig, *args):
    """ABI-encode a function call via cast; returns 0x hex."""
    out = subprocess.run(
        ["cast", "calldata", fn_sig, *[str(a) for a in args]],
        capture_output=True, text=True, check=True)
    return out.stdout.strip()


def load_schedule():
    """(root, width, validity_window, max_height_ahead, addresses) from the fixture."""
    f = json.loads(FIXTURE_PATH.read_text())
    addrs = [a for _, a in f["addresses"]]
    return (f["root"], f["width"], f["validity_window"],
            f["max_height_ahead"], addrs)


def topic(sig: str) -> str:
    """keccak256(text) as a plain 0x string — the topic a log carries."""
    out = subprocess.run(["cast", "keccak", sig],
                         capture_output=True, text=True, check=True)
    return out.stdout.strip()


def expect_revert(fn, *args, **kwargs):
    """Run fn(*args): return the message if it REVERTS, raise if it does not.

    A bare try/except would pass on any incidental failure; this at least
    distinguishes 'the call reverted' from 'the call succeeded', which is the
    only thing the deny-steps assert.
    """
    try:
        fn(*args, **kwargs)
    except Exception as exc:  # noqa: BLE001 — the revert is the point
        return str(exc)
    raise AssertionError("call succeeded where a revert was required")


def expect_revert_with(selector: str, fn, *args, **kwargs):
    """expect_revert, and prove the revert is the intended one.

    selector: 4-byte selector as 0x-prefixed hex (cast sig "NotAllowedSigner()").
    The error surface of a guard is part of its contract; a revert for any
    other reason (an out-of-gas, a different guard) must not pass.
    """
    msg = expect_revert(fn, *args, **kwargs)
    if selector.lower().removeprefix("0x") not in msg.lower():
        raise AssertionError(
            f"revert was not the intended error {selector}: {msg}")
    return msg


def deploy_registry(rig, deployer):
    """Deploy the SuccessionRegistry; returns its address."""
    return rig.deploy("src/SuccessionRegistry.sol", "SuccessionRegistry", deployer)


def birth_wallet(rig, registry, funder, first_signer, value=BIRTH_VALUE):
    """funder calls registry.createWallet(first_signer, ...); returns the wallet."""
    (root, width, validity_window, max_ahead, _addrs) = load_schedule()
    rig.send(funder, {
        "to": registry,
        "data": calldata(
            "createWallet(address,uint256,uint64,uint256,bytes32,uint64)",
            first_signer.address, str(STIPEND), str(validity_window),
            str(width), root, str(max_ahead)),
        "value": value,
    })
    return rig.call(registry, "walletOf(address)(address)", first_signer.address)


def transact(rig, sender, wallet, to, value, data, successor):
    """the one-press: rotation + cargo in a single call; successor is an Account."""
    cd = calldata("transact(address,uint256,bytes,address)",
                  to, str(value), data if data else "0x", successor.address)
    return rig.send(sender, {"to": wallet, "data": cd})


def signer_of(rig, wallet):
    return rig.call(wallet, "signer()(address)").lower()


def index_of(rig, wallet):
    return rig.call(wallet, "hdPathIndex()(uint64)")

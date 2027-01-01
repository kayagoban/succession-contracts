"""Shared ceremony vocabulary for the integration suite.

Registry deploy, wallet birth, the spending transact, the proof-gated lock,
the schedule fixture, event topics and the revert-expectation helper — the
pieces every scenario imports so the suite speaks one dialect (the
contracts').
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
    """(root, width, validity_window, max_height_ahead, addresses, origin) from the fixture.

    `origin` is the fixture's scheduleOrigin: the block at which the schedule
    begins (and the leaf base: windowStart(i) = origin + i*validityWindow).
    The wallet is deployed with THIS origin — the block clock names the leaf,
    so the fixture's leaves are only valid for the origin it was mined at.
    """
    f = json.loads(FIXTURE_PATH.read_text())
    addrs = [a for _, a in f["addresses"]]
    return (f["root"], f["width"], f["validity_window"],
            f["max_height_ahead"], addrs, f["scheduleOrigin"])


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


# ---------------------------------------------------------------------------
# the wallet key list: the tree SerialWallet.lock verifies
# ---------------------------------------------------------------------------

def wallet_leaf_hash(address: str, index: int) -> bytes:
    """keccak256(keccak256(abi.encode(address)) ++ uint32(index)).

    The position-bound leaf: the address hashed the way the contract does
    (keccak256 of the 32-byte ABI word), then the 4-byte index appended.
    """
    from eth_utils import keccak
    abi = bytes.fromhex("0" * 24 + address.lower().removeprefix("0x").rjust(40, "0"))
    return keccak(keccak(abi) + index.to_bytes(4, "big"))


def node_hash(a: bytes, b: bytes) -> bytes:
    """keccak256(concat(sorted(a, b))) — the pair ordered by value."""
    from eth_utils import keccak
    x, y = (a, b) if a < b else (b, a)
    return keccak(x + y)


def wallet_tree(addresses):
    """(root, leaves) for an ordered list of key addresses."""
    if not addresses:
        raise ValueError("empty key list")
    if (len(addresses) & (len(addresses) - 1)) != 0:
        raise ValueError(f"key list width {len(addresses)} is not a power of two")
    leaves = [wallet_leaf_hash(a, i) for i, a in enumerate(addresses)]
    level = list(leaves)
    while len(level) > 1:
        level = [node_hash(level[i], level[i + 1])
                 for i in range(0, len(level), 2)]
    return level[0], leaves


def wallet_proof(leaves, index: int):
    """The bottom-up sibling array for leaf `index` over `leaves`."""
    width = len(leaves)
    if not (0 <= index < width):
        raise ValueError(f"index {index} outside width {width}")
    siblings = []
    level = list(leaves)
    idx = index
    while len(level) > 1:
        siblings.append(level[idx ^ 1])
        level = [node_hash(level[i], level[i + 1])
                 for i in range(0, len(level), 2)]
        idx >>= 1
    return siblings


def proof_arg(siblings):
    """A bytes32[] literal for cast calldata."""
    return "[" + ",".join("0x" + s.hex() for s in siblings) + "]"


def deploy_registry(rig, deployer):
    """Deploy the SuccessionRegistry; returns its address."""
    return rig.deploy("src/SuccessionRegistry.sol", "SuccessionRegistry", deployer)


def birth_wallet(rig, registry, courier, first_signer, registry_key=None,
                 value=BIRTH_VALUE, signers=None):
    """courier calls registry.createWallet(registry_key, first_signer, ...).

    The registry is keyed by the EXPLICIT registry_key — the pointer address
    the mnemonic's canonical HDPath m/44'/60'/0'/0/0 derives. It is not the
    courier (msg.sender) who pays the tx. Default: same as the courier (a
    localnet convenience — callers wanting the wild split pass a distinct key).

    `signers` is the ordered key list the wallet commits to (its Merkle root
    is transactionRoot); the caller passes the actors' king set so lock()
    proofs can be built from the same list.
    """
    (sched_root, width, validity_window, max_ahead, _addrs, origin) = load_schedule()
    signers = signers or [first_signer]
    root, _leaves = wallet_tree([a.address for a in signers])
    key = registry_key or courier.address
    # the block height read at deployment — the derivation's family segment.
    # Callers that need a repeatable value pass block_origin explicitly.
    block_origin = rig.block_number()
    rig.send(courier, {
        "to": registry,
        "data": calldata(
            "createWallet(address,address,uint256,bytes32,uint64,uint32,uint64,uint64,uint256,bytes32,uint64)",
            key, first_signer.address, str(STIPEND), "0x" + root.hex(),
            str(0), str(block_origin), str(origin), str(validity_window), str(width),
            sched_root, str(max_ahead)),
        "value": value,
    })
    return rig.call(registry, "walletOf(address)(address)", key)


def transact(rig, sender, wallet, to, value, data=None):
    """The plain spending door: the current signer calls, the key stays."""
    cd = calldata("transact(address,uint256,bytes)",
                  to, str(value), data if data else "0x")
    return rig.send(sender, {"to": wallet, "data": cd})


def lock(rig, sender, wallet, next_signer, proof):
    """The handover: the current signer proves the successor's position."""
    cd = calldata("lock(address,bytes32[])", next_signer.address, proof_arg(proof))
    return rig.send(sender, {"to": wallet, "data": cd})


class KeyTree:
    """The committed key list for one wallet, and the proofs over it.

    Built from the ordered addresses a wallet was deployed with; proof for
    position `i` is what lock() verifies when handing over to key `i`.
    """

    def __init__(self, addresses):
        self.addresses = [a.address if hasattr(a, "address") else a
                          for a in addresses]
        self.root, self.leaves = wallet_tree(self.addresses)

    def proof(self, index):
        return wallet_proof(self.leaves, index)

    def address_at(self, index):
        return self.addresses[index]


def signer_of(rig, wallet):
    return rig.call(wallet, "signer()(address)").lower()


def index_of(rig, wallet):
    return rig.call(wallet, "hdPathIndex()(uint32)")

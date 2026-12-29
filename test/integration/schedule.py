"""The vanilla schedule tree, Python side — the oracle for the integration
suite.

The dialect (the same one SerialSigner verifies):

    leaf hash   = keccak256( keccak256( abi.encode(["address"], [addr]) ) )
    branch hash = keccak256( concat( sorted(a, b) ) )    (by value)
    root        = the single top hash of the fixed-order level fold
    leafIndex   = 0-based; window w  <->  leafIndex w

The fold and proof here are the reference reading of the dialect, written
independently of the contracts (the suite's whole point is to catch drift).

Usage:  root, leaves = build_schedule(addresses);  proof = proof_for(leaves, i)
"""

from eth_utils import keccak


def leaf_hash(address: str) -> bytes:
    """keccak256(keccak256(abi.encode(["address"], [address])))."""
    abi = bytes.fromhex("0" * 24 + address.lower().removeprefix("0x").rjust(40, "0"))
    return keccak(keccak(abi))


def node_hash(a: bytes, b: bytes) -> bytes:
    """keccak256(concat(sorted(a, b))) — the pair ordered by value."""
    x, y = (a, b) if a < b else (b, a)
    return keccak(x + y)


def build_schedule(addresses):
    """Fold the addresses into (root, leaf_hashes). Width must be 2^n."""
    n = len(addresses)
    if n == 0 or (n & (n - 1)) != 0:
        raise ValueError(f"schedule width {n} is not a power of two")
    leaves = [leaf_hash(a) for a in addresses]
    level = list(leaves)
    while len(level) > 1:
        level = [node_hash(level[i], level[i + 1])
                 for i in range(0, len(level), 2)]
    return level[0], leaves


def proof_for(leaves, leaf_index: int):
    """The bottom-up sibling array for leaf_index over the leaf-hash list."""
    width = len(leaves)
    if not (0 <= leaf_index < width):
        raise ValueError(f"leafIndex {leaf_index} outside width {width}")
    siblings = []
    level = list(leaves)
    idx = leaf_index
    while len(level) > 1:
        siblings.append(level[idx ^ 1])
        level = [node_hash(level[i], level[i + 1])
                 for i in range(0, len(level), 2)]
        idx >>= 1
    return siblings


def verify(proof, root: bytes, leaf: bytes) -> bool:
    """Fold a proof against the root (the same check the contract runs)."""
    cur = leaf
    for sib in proof:
        cur = node_hash(cur, sib)
    return cur == root

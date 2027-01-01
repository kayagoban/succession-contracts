#!/usr/bin/env python3
"""The serial message lane on a live localnet — the SerialSigner story.

Deploy a SuccessionWallet with the fixture's schedule (the vanilla root over
the mock message lane), then, all inside the schedule's 8 windows:

  1. a correctly built blob verifies: isValidSerialSignature TRUE
  2. the window the height names is the leaf that signed: a blob carrying a
     different window's leafIndex is refused (the leaf-window binding)
  3. the height is bound into the digest: the same blob at a different height
     is refused
  4. the signature is over the schedule digest: a blob signed by the wrong key
     is refused
  5. the ceiling: a height > now + maxHeightAhead is refused; tightening the
     ceiling to 0 kills the pending look-ahead while height == now verifies
  6. a stale window dies: after rolling the chain past the window, the blob
     is refused (replay dead by physics)
  7. window arithmetic: windowOf / windowStart round-trip at the boundaries

The blob is built by the Python oracle (test/integration/schedule.py), an
independent reading of the dialect — the suite's point is to catch drift.
"""

import sys
from pathlib import Path

from eth_account import Account
from eth_account.hdaccount import HDPath, seed_from_mnemonic
from eth_utils import keccak

sys.path.insert(0, str(Path(__file__).resolve().parent))

from actors import Actors, GENESIS_FUNDER
from rig import Rig, rpc_from_argv
from common import (calldata, load_schedule, expect_revert_with)
from schedule import proof_for

# the mock message-lane mnemonic the schedule fixture was mined from
# (succession-plugin/src/mock-device.js MOCK_MNEMONIC — disposable test
# material, no value, never used for money).
MOCK_MNEMONIC = ("phrase add glad truly deposit slogan palace defy brief coin "
                 "brush bargain call law drink jazz sun strategy harbor athlete "
                 "buyer idea indicate above")
MESSAGE_LANE = "m/44'/60'/23571113'/0'/0/"   # block-clock stem: leaf = windowStart(i)

# the verifier's one error: every invalid blob reverts BadBlobFormat().
BAD_BLOB = "0x71d8a7a8"   # cast sig "BadBlobFormat()"

WINDOW = 3  # the window the happy-path blob signs for


def digest(height: int, message: bytes) -> bytes:
    """keccak256(abi.encode("SerialSigner", height, message)).

    A string is ABI-encoded with an offset word, a length word and its padded
    body — NOT a bare right-padded word. eth_abi does it the way abi.encode
    does.
    """
    from eth_abi import encode
    return keccak(encode(["string", "uint64", "bytes32"],
                         ["SerialSigner", height, message]))


def sign_digest(acct, digest_bytes: bytes) -> bytes:
    """Raw ECDSA over the 32-byte digest (what ECDSA.recover reads).

    NOT sign_message: that wraps the digest in the EIP-191 personal prefix.
    """
    return acct.unsafe_sign_hash(digest_bytes).signature


def blob_tuple(height, serial_key, signature, leaf_index, width, siblings):
    """The SerialBlob struct as a tuple literal for cast calldata."""
    sib = "[" + ",".join("0x" + s.hex() for s in siblings) + "]"
    return f"({height},{serial_key},0x{signature.hex()},{leaf_index},{width},{sib})"


def verify_call(rig, wallet, message: bytes, blob_args) -> bool:
    """eth_call isValidSerialSignature; returns True when it returns true,
    raises the revert message otherwise (the contract reverts on invalid)."""
    out = rig.call(
        wallet,
        "isValidSerialSignature(bytes32,(uint64,address,bytes,uint256,uint256,bytes32[]))(bool)",
        "0x" + message.hex(), blob_args)
    return out.strip().lower() in ("true", "0x01", "1")


def main():
    actors = Actors()
    rig = Rig(rpc=rpc_from_argv()).connect()

    root, width, validity_window, max_ahead, addrs, origin = load_schedule()
    root = bytes.fromhex(root.removeprefix("0x"))

    rig.step("Fund a founder from anvil genesis")
    rig.send(GENESIS_FUNDER, {"to": actors.king0.address, "value": 10**17})

    rig.step("Deploy a SuccessionWallet with the fixture schedule inscribed")
    # the message-lane scenario needs a wallet that also satisfies the money
    # half's constructor: a transactionRoot over a committed key list. Any
    # well-formed list does; the actors' kings stand in for it.
    from common import KeyTree
    tree = KeyTree(actors.kings())
    wallet = rig.deploy_with_args(
        "src/SuccessionWallet.sol", "SuccessionWallet", actors.king0,
        constructor_args=[actors.king0.address, actors.king0.address, str(0),
                          "0x" + tree.root.hex(), str(0),
                          str(rig.block_number()),
                          str(origin), str(validity_window),
                          str(width), "0x" + root.hex(), str(max_ahead)],
        value=0)
    rig.ok(f"wallet at {wallet}")

    # scheduleOrigin is the block the schedule begins — the value the
    # constructor was given (createWallet's arg), not the block the tx
    # landed in. Anchor the arithmetic on the origin the wallet holds.
    deploy_height = int(rig.call(wallet, "scheduleOrigin()(uint64)"))
    if deploy_height < 1:
        rig.fail(f"scheduleOrigin is {deploy_height}, expected a block height")
    rig.ok(f"scheduleOrigin={deploy_height} validityWindow={validity_window}")

    seed = seed_from_mnemonic(MOCK_MNEMONIC, "")

    # the leaf index is the window's first block: windowStart(i) =
    # scheduleOrigin + i*validityWindow (the block clock names the leaf)
    def key_for(index: int):
        height = deploy_height + index * validity_window
        acct = Account.from_key(HDPath(MESSAGE_LANE + str(height)).derive(seed))
        if acct.address.lower() != addrs[index].lower():
            rig.fail(f"fixture key mismatch at window {index}: derived {acct.address} "
                     f"at {MESSAGE_LANE}{height}, fixture {addrs[index]}")
        return acct

    # --- 1. happy path: window 3's key signs at a height inside window 3
    rig.step("1. A correctly built blob verifies")
    height = deploy_height + WINDOW * validity_window + 1
    rig.mine_to(height)
    message = keccak(b"the mortality rehearsal")
    acct = key_for(WINDOW)
    from schedule import leaf_hash
    leaves = [leaf_hash(a) for a in addrs]
    sibs = proof_for(leaves, WINDOW)
    sig = sign_digest(acct, digest(height, message))
    blob = blob_tuple(height, acct.address, sig, WINDOW, width, sibs)
    if not verify_call(rig, wallet, message, blob):
        rig.fail("valid blob did not verify")
    rig.ok(f"window {WINDOW} at height {height}: verified TRUE")

    # --- 2. the leaf-window binding: a different window's leafIndex is refused
    rig.step("2. The leaf-window binding: wrong leafIndex is refused")
    bad = blob_tuple(height, acct.address, sig, WINDOW - 1, width, sibs)
    expect_revert_with(BAD_BLOB, verify_call, rig, wallet, message, bad)
    rig.ok("wrong leafIndex rejected")

    # --- 3. the height is bound into the digest
    rig.step("3. Height binding: the same blob at a different height is refused")
    bad_h = blob_tuple(height + 1, acct.address, sig, WINDOW, width, sibs)
    expect_revert_with(BAD_BLOB, verify_call, rig, wallet, message, bad_h)
    rig.ok("height-bound digest rejected the replay")

    # --- 4. wrong key
    rig.step("4. Wrong signer: a blob signed by a foreign key is refused")
    foreign = Account.from_key(keccak(b"foreign"))
    fsig = sign_digest(foreign, digest(height, message))
    bad_k = blob_tuple(height, foreign.address, fsig, WINDOW, width, sibs)
    expect_revert_with(BAD_BLOB, verify_call, rig, wallet, message, bad_k)
    rig.ok("foreign signer rejected")

    # --- 5. the ceiling: a height > now + maxHeightAhead is refused
    rig.step("5. The ceiling: a height beyond maxHeightAhead is refused")
    now_h = int(rig.w3.eth.block_number)
    cur_window = (now_h - deploy_height) // validity_window
    win_end = deploy_height + (cur_window + 1) * validity_window - 1
    if win_end <= now_h:
        rig.fail("current window has no future block to test the ceiling")
    cur_acct = key_for(cur_window)
    cur_sibs = proof_for(leaves, cur_window)
    look_sig = sign_digest(cur_acct, digest(win_end, message))
    look_blob = blob_tuple(win_end, cur_acct.address, look_sig, cur_window, width, cur_sibs)
    # with the roomy fixture ceiling (1000 blocks) this look-ahead is legal
    if not verify_call(rig, wallet, message, look_blob):
        rig.fail("look-ahead inside the fixture ceiling did not verify")
    # the signer tightens the ceiling to 0: the same blob must now revert
    rig.send(actors.king0, {"to": wallet,
                            "data": calldata("setMaxHeightAhead(uint64)", "0")})
    expect_revert_with(BAD_BLOB, verify_call, rig, wallet, message, look_blob)
    rig.ok("ceiling 0 refuses the look-ahead")
    # a height at now (inside the window, at the ceiling) still verifies
    now_sig = sign_digest(cur_acct, digest(now_h, message))
    now_blob = blob_tuple(now_h, cur_acct.address, now_sig, cur_window, width, cur_sibs)
    if not verify_call(rig, wallet, message, now_blob):
        rig.fail("height==now blob did not verify at ceiling 0")
    rig.ok("height == now verifies at ceiling 0")

    # --- 6. stale window: roll past the window and the blob dies
    rig.step("6. Stale window: the blob dies after its window closes")
    stale_height = deploy_height + (WINDOW + 5) * validity_window + 1
    rig.mine_to(stale_height)
    expect_revert_with(BAD_BLOB, verify_call, rig, wallet, message, blob)
    rig.ok("stale-window blob rejected after its window closed")

    # --- 7. window arithmetic
    rig.step("7. Window arithmetic: windowOf / windowStart round-trip")
    w_said = int(rig.call(wallet, "windowOf(uint64)(uint64)", str(stale_height)))
    want = (stale_height - deploy_height) // validity_window
    if w_said != want:
        rig.fail(f"windowOf({stale_height}) = {w_said}, expected {want}")
    start = int(rig.call(wallet, "windowStart(uint64)(uint64)", str(want)))
    if start != deploy_height + want * validity_window:
        rig.fail(f"windowStart({want}) = {start}")
    rig.ok(f"windowOf({stale_height})={w_said}, windowStart({w_said})={start}")

    print()
    print("INTEGRATION PASS: the serial message lane holds on live localnet")
    return 0


if __name__ == "__main__":
    sys.exit(main())

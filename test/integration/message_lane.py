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
  6. schedule renewal: transactWithGraftedRoot installs a fresh root, and the
     new tree verifies while the old-root blob is dead
  7. a stale window dies: after rolling the chain past the window, the blob
     is refused (replay dead by physics)
  8. window arithmetic: windowOf / windowStart round-trip at the boundaries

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
from common import (calldata, load_schedule, expect_revert_with, ZERO)
from schedule import build_schedule, proof_for

# the mock message-lane mnemonic the schedule fixture was mined from
# (succession-plugin/src/mock-device.js MOCK_MNEMONIC — disposable test
# material, no value, never used for money).
MOCK_MNEMONIC = ("phrase add glad truly deposit slogan palace defy brief coin "
                 "brush bargain call law drink jazz sun strategy harbor athlete "
                 "buyer idea indicate above")
MESSAGE_LANE = "m/44'/60'/23571113'/0/"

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

    root, width, validity_window, max_ahead, addrs = load_schedule()
    root = bytes.fromhex(root.removeprefix("0x"))

    rig.step("Fund a founder from anvil genesis")
    rig.send(GENESIS_FUNDER, {"to": actors.king0.address, "value": 10**17})

    rig.step("Deploy a SuccessionWallet with the fixture schedule inscribed")
    wallet = rig.deploy_with_args(
        "src/SuccessionWallet.sol", "SuccessionWallet", actors.king0,
        constructor_args=[actors.king0.address, str(0), str(validity_window),
                          str(width), "0x" + root.hex(), str(max_ahead)],
        value=0)
    rig.ok(f"wallet at {wallet}")

    deploy_height = int(rig.w3.eth.block_number)
    dwell = int(rig.call(wallet, "deployHeight()(uint64)"))
    if dwell != deploy_height:
        rig.fail(f"deployHeight is {dwell}, expected {deploy_height}")
    rig.ok(f"deployHeight={deploy_height} validityWindow={validity_window}")

    seed = seed_from_mnemonic(MOCK_MNEMONIC, "")

    def key_for(index: int):
        acct = Account.from_key(HDPath(MESSAGE_LANE + str(index)).derive(seed))
        if acct.address.lower() != addrs[index].lower():
            rig.fail(f"fixture key mismatch at {index}: derived {acct.address}, "
                     f"fixture {addrs[index]}")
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

    # --- 6. schedule renewal: transactWithGraftedRoot installs a fresh root
    rig.step("6. Schedule renewal: transactWithGraftedRoot installs a fresh root")
    # a brand-new schedule: the same 8 addresses in a rotated order (a
    # replacement tree, not an append). The new root must be what proves.
    shuffled = [addrs[(i + 1) % width] for i in range(width)]
    new_root, new_leaves = build_schedule(shuffled)
    if new_root == root:
        rig.fail("shuffled schedule produced the same root")
    # the crown grafts the new root and rotates to king1 in one call
    rig.send(actors.king0, {
        "to": wallet,
        "data": calldata("transactWithGraftedRoot(address,uint256,bytes,address,uint256,bytes32)",
                         ZERO, "0", "0x", actors.king1.address,
                         str(width), "0x" + new_root.hex()),
    })
    live_root = rig.call(wallet, "serialRoot()(bytes32)").lower()
    if live_root != "0x" + new_root.hex():
        rig.fail(f"serialRoot after graft is {live_root}, expected 0x{new_root.hex()}")
    # the OLD-root blob is now dead (the root it proved against is gone)
    expect_revert_with(BAD_BLOB, verify_call, rig, wallet, message, now_blob)
    # a blob for the NEW tree at cur_window verifies
    new_sibs = proof_for(new_leaves, cur_window)
    new_acct = Account.from_key(HDPath(MESSAGE_LANE + str(idx_of(addrs, shuffled[cur_window]))).derive(seed))
    new_sig = sign_digest(new_acct, digest(now_h, message))
    new_blob = blob_tuple(now_h, new_acct.address, new_sig, cur_window, width, new_sibs)
    if not verify_call(rig, wallet, message, new_blob):
        rig.fail("new-root blob did not verify after the graft")
    rig.ok("graft installed the new root; the new tree verifies, the old root is dead")

    # --- 7. stale window: roll past the window and the blob dies
    rig.step("7. Stale window: the blob dies after its window closes")
    stale_height = deploy_height + (WINDOW + 5) * validity_window + 1
    rig.mine_to(stale_height)
    expect_revert_with(BAD_BLOB, verify_call, rig, wallet, message, new_blob)
    rig.ok("stale-window blob rejected after its window closed")

    # --- 8. window arithmetic
    rig.step("8. Window arithmetic: windowOf / windowStart round-trip")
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


def idx_of(addrs, addr):
    for i, a in enumerate(addrs):
        if a.lower() == addr.lower():
            return i
    raise ValueError(f"{addr} not in addrs")


if __name__ == "__main__":
    sys.exit(main())

"""Rig — everything that talks to the local chain, plus the step ledger.

One instance per run. `send` signs and waits and refuses to swallow a revert;
`deploy` retries transient flakiness; `expect_revert` proves that a forbidden
action actually reverts (and fails the suite if it does not).
"""

import re
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

from web3 import Web3

# the repo root: test/integration/rig.py -> ../../.. -> repo root (3 levels up)
REPO = Path(__file__).resolve().parent.parent.parent
FORGE = Path.home() / ".foundry" / "bin" / "forge"


def rpc_from_argv() -> str:
    """--rpc URL (optional); default http://localhost:8545."""
    import argparse
    ap = argparse.ArgumentParser(add_help=False)
    ap.add_argument("--rpc", default="http://localhost:8545")
    ns, _ = ap.parse_known_args()
    return ns.rpc


class CeremonyFailure(Exception):
    pass


@dataclass
class Rig:
    rpc: str = "http://localhost:8545"
    w3: Web3 = None
    step_no: int = 0
    opening_balances: dict = field(default_factory=dict)

    # ---------------- reporting ledger

    def step(self, title):
        self.step_no += 1
        print(f"\n== {self.step_no}. {title}")

    def ok(self, msg):
        print(f"OK: {msg}")

    def fail(self, msg):
        print(f"FAILED: {msg}")
        sys.exit(1)

    # ---------------- chain plumbing

    def connect(self):
        self.w3 = Web3(Web3.HTTPProvider(self.rpc))
        if not self.w3.is_connected():
            raise ConnectionError(f"node not reachable on {self.rpc}")
        return self

    def send(self, account, tx):
        """sign + send + wait; a revert is an exception, never a shrug"""
        tx.setdefault("chainId", self.w3.eth.chain_id)
        tx.setdefault("nonce",
                      self.w3.eth.get_transaction_count(account.address, "pending"))
        tx.setdefault("gas", self._estimate_gas(account, tx))
        if "gasPrice" not in tx and "maxFeePerGas" not in tx:
            base = self.w3.eth.get_block("latest").get("baseFeePerGas", 10**9)
            tx.setdefault("maxFeePerGas", base * 2 + 10**9)
            tx.setdefault("maxPriorityFeePerGas", 10**9)
        signed = account.sign_transaction(tx)
        h = self.w3.eth.send_raw_transaction(signed.raw_transaction)
        receipt = self.w3.eth.wait_for_transaction_receipt(h)
        if receipt.status == 0:
            raise RuntimeError(
                f"tx reverted in block {receipt.blockNumber}: "
                f"{receipt.transactionHash.hex()}")
        print(f"[tx] {receipt.transactionHash.hex()} to={tx['to']}"
              f" block={receipt.blockNumber}")
        return receipt

    def _estimate_gas(self, account, tx):
        estimate = {k: v for k, v in tx.items()
                    if k not in ("maxFeePerGas", "maxPriorityFeePerGas",
                                 "gas", "nonce", "chainId", "type")}
        estimate["from"] = account.address
        return self.w3.eth.estimate_gas(estimate)

    def call(self, to, fn_sig, *args):
        """read-only call via cast; returns raw output"""
        out = subprocess.run(
            ["cast", "call", "--rpc-url", self.rpc, to, fn_sig,
             *[str(a) for a in args]],
            capture_output=True, text=True)
        if out.returncode != 0:
            raise RuntimeError(
                f"cast call {fn_sig} on {to} failed: {out.stderr.strip()}")
        return out.stdout.strip()

    @staticmethod
    def calldata(fn_sig, *args):
        out = subprocess.run(
            ["cast", "calldata", fn_sig, *[str(a) for a in args]],
            capture_output=True, text=True, check=True)
        return out.stdout.strip()

    # ---------------- deployment

    def deploy(self, sol_path, contract, deployer, retries=3):
        """forge create (path relative to the repo root); returns the address."""
        cmd = [str(FORGE), "create", f"{sol_path}:{contract}",
               "--rpc-url", self.rpc, "--private-key",
               "0x" + deployer.key.hex(), "--broadcast",
               "--root", str(REPO)]
        out = None
        for attempt in range(1, retries + 1):
            out = subprocess.run(cmd, capture_output=True, text=True)
            if out.returncode == 0:
                break
            err = (out.stderr.strip().splitlines()[-1]
                   if out.stderr.strip() else "no stderr")
            print(f"[deploy attempt {attempt} failed: {err}]")
        else:
            raise RuntimeError(
                f"deploy failed after {retries} attempts:\n{out.stdout}{out.stderr}")
        m = re.search(r"Deployed to:\s+(0x[0-9a-fA-F]{40})", out.stdout)
        if not m:
            raise RuntimeError(
                f"no deploy address in forge output:\n{out.stdout}{out.stderr}")
        return m.group(1)

    def deploy_with_args(self, sol_path, contract, deployer, constructor_args,
                         value=None, retries=3):
        """forge create with constructor args; returns the deployed address."""
        base = [str(FORGE), "create", f"{sol_path}:{contract}",
                "--rpc-url", self.rpc, "--private-key",
                "0x" + deployer.key.hex(), "--broadcast",
                "--root", str(REPO)]
        if value is not None:
            base += ["--value", str(value)]
        cmd = base + ["--constructor-args"] + [str(a) for a in constructor_args]
        out = None
        for attempt in range(1, retries + 1):
            out = subprocess.run(cmd, capture_output=True, text=True)
            if out.returncode == 0:
                break
            err = (out.stderr.strip().splitlines()[-1]
                   if out.stderr.strip() else "no stderr")
            print(f"[deploy attempt {attempt} failed: {err}]")
        else:
            raise RuntimeError(
                f"deploy failed after {retries} attempts:\n{out.stdout}{out.stderr}")
        m = re.search(r"Deployed to:\s+(0x[0-9a-fA-F]{40})", out.stdout)
        if not m:
            raise RuntimeError(
                f"no deploy address in forge output:\n{out.stdout}{out.stderr}")
        return m.group(1)

    # ---------------- balance accounting

    def balance_of(self, addr):
        return self.w3.eth.get_balance(addr)

    def block_number(self):
        return self.w3.eth.block_number

    def mine_to(self, height: int):
        """Mine empty blocks until block.number == height (anvil only)."""
        cur = self.w3.eth.block_number
        if height < cur:
            raise ValueError(f"mine_to: height {height} behind current block {cur}")
        if height > cur:
            r = self.w3.provider.make_request("anvil_mine", [height - cur])
            if "error" in r:
                raise RuntimeError(r["error"])
        return self.w3.eth.block_number

    def record_opening_balances(self, accounts):
        for a in accounts:
            self.opening_balances[a.address] = self.balance_of(a.address)

    def delta(self, account_or_addr):
        addr = (account_or_addr.address
                if hasattr(account_or_addr, "address") else account_or_addr)
        return self.balance_of(addr) - self.opening_balances.get(addr, 0)

# Succession Contracts

Five Solidity contracts implementing the Succession protocol's on-chain
half: an expiring-key wallet and its block-clock signature schedule.

**STATUS: REFERENCE IMPLEMENTATION. NOT AUDITED. NOT PRODUCTION. TESTNET ONLY.**

## Why

A normal wallet reuses one key forever. Once a key signs a transaction, its
public key is public record, permanently. If elliptic-curve signatures are
ever broken, every address with history is exposed. These contracts do not
try to protect the exposed key. Each key is used once: it signs one spend,
names its successor, and is never trusted again.

## The contracts

**`src/SerialSigner.sol`** *(abstract)* — the message-key protocol: message
keys that die by block. At birth one Merkle-Mountain-Range root is inscribed,
committing to the leaf-hash of every message key the wallet will ever have.
Leaf *i* is the key for schedule window *i*; each key's signature stays valid
for `validityWindow` blocks, then dies. Verification is view-only and writes
nothing. The height travels inside the signed digest, so a blob stolen from
block *N* cannot be replayed at block *N+k*. Has knowledge but no authority —
an inheriting contract contributes the spending authority and the birth wiring.

**`src/SerialRootBuilder.sol`** *(abstract)* — the on-chain reference for
schedule-tree folding: `computeRoot` folds addresses onto the MMR and returns
the full (root, width, peaks) state. Pure, callable by anyone, zero storage.
Independent off-chain implementations reproduce this function's output
bit-for-bit — the off-chain builder's correctness is checked against it,
never trusted apart from it. Also owns `verifyMinedArtifact`, the cheap
on-chain spot-check of a mined artifact, and `emptyRoot`, the canonical
birth seed.

**`src/SerialWallet.sol`** *(abstract)* — the base wallet: one lineage, one
door. Each spend rotates the signer to a fresh, device-derived successor.
Nothing here knows how keys are born; a subclass supplies the derivation.

**`src/SuccessionWallet.sol`** — the deployable wallet. State is one address
and one counter, packed in a single storage slot. `spend()` is the only
function that moves funds. The signature commits to the full operation:
destination, amount, call data, the next address, both indices, this
contract's address, and the chain id — a signature is valid for exactly one
operation on one chain. The wallet accepts creation only from the registry,
whose address is hardcoded.

**`src/SuccessionRegistry.sol`** — deploys wallets and stores one lookup:
creator's address → wallet address. Anyone can find their wallet by asking
the registry with their own address. The registry takes no owner parameter:
the transaction itself proves who is calling, so a wallet cannot be created
under someone else's name.

A confirmed spend advances the lineage even if the transfer failed. `spend()`
deliberately does not revert when the destination rejects the ETH: the
signature is public from the moment the transaction is submitted, so the key
dies either way and the funds remain in the wallet, spendable by the
successor. Verify the recipient's balance, not the receipt — wallet software
and explorers report the transaction as successful.

## Build and test

Requires [Foundry](https://book.getfoundry.sh/).

```sh
forge install          # populates lib/ from .gitmodules (forge-std, OpenZeppelin)
forge build
forge test             # the full suite
```

## The tests

Six net files, one property per test (91 tests total):

| File | What it pins |
|---|---|
| `test/SerialSigner.t.sol` | 25 tests: window math, digest binding, inclusion proofs, the leaf-window wedge, replay death |
| `test/SerialWallet.t.sol` | 21 tests: the base wallet's rotation, refuel-during-transact, stipend reads |
| `test/SuccessionWallet.t.sol` | 38 tests: mutating any signed field fails, replays fail, dead keys fail, only the registry can create a wallet, zero and self successors rejected, anyone can fund, exit edge cases |
| `test/SerialSignerFuzz.t.sol` | 4 fuzz properties over the signer's window/proof arithmetic |
| `test/FixtureRootCalc.t.sol` | the root-construction fixture oracle |
| `test/GasAB.t.sol` | the ERC-1271 A/B gas isolation (1271 dispatch costs ≈0 per tx) |

Shared helpers live in `test/helpers/`; `test/fixtures/` carries the schedule
mock. `test/SerialWitness.sol` is the test-only reachability shim.

## Dependencies

- [`deps/solidity-mmr`](https://github.com/wanseob/solidity-mmr) — the Merkle
  Mountain Range dialect, vendored at `deps/` (MIT, © 2019 Wanseob Lim). Four
  contracts; `MMR.sol` is the one the protocol consumes.
- [OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts)
  v5.1.0 (git submodule, `lib/`) — ECDSA recovery.
- [forge-std](https://github.com/foundry-rs/forge-std) v1.17.0 (git submodule,
  `lib/`) — the test harness.

## Licence

MIT — see `LICENSE`. Third-party components keep their own licences (noted
there and in their directories).

The off-chain reference implementations live in the sibling repos:
[`succession-library-js`](https://github.com/kayagoban/succession-library-js)
(protocol core) and
[`succession-plugin`](https://github.com/kayagoban/succession-plugin)
(the browser extension reference client).

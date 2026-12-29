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

Message signatures have the same exposure, in a different place: a key that
signs a login, permit, or attestation today is still the key that signed it
tomorrow, and signatures are public. The same answer applies — keys that
expire by construction. The wallet rotates its spend key on every use; the
message keys expire on a fixed schedule of block-height windows, committed
to by one inscribed Merkle root.

## The contracts

**`src/SerialSigner.sol`** *(abstract)* — the message-key protocol: message
keys that die by block. At deployment one vanilla Merkle root is inscribed,
committing to the leaf-hash of every message key the wallet will ever have.
Leaf *i* is the key for schedule window *i*; each key's signature stays valid
for `validityWindow` blocks, then dies. Verification is view-only and writes
nothing. The height travels inside the signed digest, so a blob stolen from
block *N* cannot be replayed at block *N+k*. Has knowledge but no authority —
an inheriting contract contributes the spending authority and the deployment wiring.

**`src/SerialRootBuilder.sol`** *(abstract)* — the on-chain reference for
schedule-tree folding: `computeRoot` folds a power-of-two list of leaf hashes
into one root (the vanilla dialect: leaf = double-keccak of the ABI-encoded
address, node = keccak of the sorted pair, root = the single top hash).
Pure, callable by anyone, zero storage. Independent off-chain
implementations reproduce this function's output bit-for-bit — the off-chain
builder's correctness is checked against it, never trusted apart from it.
Also owns `verifyMinedArtifact`, the cheap on-chain spot-check of a mined
artifact.

**`src/SerialWallet.sol`** *(abstract)* — the base wallet: one lineage, one
door. Each spend rotates the signer to a fresh, device-derived successor.
Nothing here knows how keys are deployed; a subclass supplies the derivation.
`transact()` is **rotation-first** (Dec 26 redesign; the one-sentence law:
nothing after the demotion can revert the demotion): checks (caller is
signer, successor ≠ signer), then the demotion is unconditional —
`signer = nextSigner`, `SignerIsChanged()`, `hdPathIndex++` — then the
stipend is delivered to the successor before the cargo call, then the cargo
runs under a gas budget of `gas() − EPILOGUE_RESERVE` (1,510: 1.5× the LOG2
cost of the single verdict event, so no callee can starve the announcement),
and the outcome is announced as **`TransactionIsSuccess(bool)`** (one LOG2,
no indexed args, the verdict in the data word; the exactly-one invariant is
tautological — one event per transact that reaches the cargo call). A
failed cargo leaves the value in the wallet, held by the successor. Every
attempt consumes one rotation, success or not.

**`src/SuccessionWallet.sol`** — the deployable wallet, composing the
schedule with the rotation wallet at one address, deployed through the registry.
State is one address and one counter, packed in a single storage slot.
`transact()` is the only function that moves funds, and it is payable: the
current signer names the destination, value, calldata, and the successor.
Authentication is possession: `msg.sender` is both the authorization and the
rotation — one key, one spend. The signer seat moves *before* the external
call executes, so a reentrant call from the callee meets the new signer, not
the old one; and because rotation is first, that move stands even when the
cargo call fails. The wallet accepts creation only from the registry, whose
address is hardcoded.

**`src/SuccessionRegistry.sol`** — deploys wallets and stores one lookup:
creator's address → wallet address. Anyone can find their wallet by asking
the registry with their own address. The registry takes no owner parameter:
the transaction itself proves who is calling, so a wallet cannot be created
under someone else's name.

A failed external call does NOT revert the succession. The rotation is
unconditional — receipt `status` is always 1 — and the verdict is the
`TransactionIsSuccess(bool)` log word: `true` delivered, `false` the cargo
failed (the value stays in the wallet, held by the successor). A receipt
with no outcome event is a transaction that reverted before the cargo call
(e.g. `NotAllowedSigner`). `receipt.status` is necessary but not
sufficient. The tests pin the rotation-first semantics from both
directions: a successful inner call announces `true`; a failed one (a
rejecting target, a gas-burning loop) still rotates, still announces
`false`, and the epilogue event survives a callee that burns its whole
forwarded budget (`test_oogLoopingCallee_eventSurvives`).

## Build and test

Requires [Foundry](https://book.getfoundry.sh/).

```sh
forge install          # populates lib/ from .gitmodules (forge-std, OpenZeppelin)
forge build
forge test             # the full suite
```

Bring-up: deploy the registry once with

```sh
forge script script/DeployRegistry.s.sol --rpc-url $RPC_URL --broadcast
```

It prints the `REGISTRY_ADDRESS` — the front door of the system. Wallet
funders then call `createWallet()` on it to deploy wallets, each funder
funding a specific first signer and a specific mined schedule. The script
deploys the registry only: it creates no wallets, mints no keys, and
touches no schedule.

## The localnet integration suite

The unit tests run in Foundry's VM. The integration suite runs the same
bytecode on a live local chain (anvil) through the real JSON-RPC and the
real deployment path (`forge create`), so the deployed contracts are
exercised end to end.

One command, zero flags:

```sh
bash test/integration/run.sh
```

It boots a fresh anvil, runs `forge test`, then every scenario:

| File | Story |
|---|---|
| `test/integration/ceremony.py` | the money-lane story: registry → birth → rotation → guards (each asserts its custom error) → value delivery → receive() → poor-wallet → failed cargo (rotation-first: the succession stands, `TransactionIsSuccess(false)`) → success (`true`) → out-of-gas callee (the epilogue survives, `false`) → stipend poverty (an empty wallet still rotates; the next succession is the poor one) → scrape → rebirth guards → registry guards → isolation |
| `test/integration/refuel.py` | refuel-during-transact: an empty wallet, a funded signer, a Refueler target that bounces the cargo back mid-tx |
| `test/integration/sovereign_exit.py` | the registry-free `SerialWallet` exit: scrape to a destination, repeatable, foreign scrape refused |
| `test/integration/coronation.py` | the `SignerIsChanged()` announcement: exactly one per rotation, and the `eth_getLogs` watcher read finds them |
| `test/integration/message_lane.py` | the `SerialSigner` story: a blob over the vanilla schedule root verifies; wrong leafIndex / wrong height / wrong signer refused; the ceiling; `transactWithGraftedRoot` renewal; stale-window death; window arithmetic |

Supporting files: `test/integration/rig.py` (chain plumbing, step ledger,
deploy), `test/integration/actors.py` (deterministic actors — anvil's
well-known mnemonic, no env file), `test/integration/schedule.py` (the
vanilla-tree oracle, an independent Python reading of the dialect),
`test/integration/common.py` (shared ceremony vocabulary).

Requirements: Foundry (`anvil`, `cast`, `forge` on `PATH`), Python 3 with
`web3`, `eth-account`, `eth-abi`, `eth-utils`. The suite is
self-contained: no env file, no private keys, no wallet of value — the
actors derive from anvil's default mnemonic and every run redeploys the
contracts from the repo's current source.

## The tests

Seven test files, 95 tests. The explanations live in the tests themselves:
every test carries an `// INTENT:` comment directly above it stating what
it proves — read the files, they are written to be read. This section is
the map.

What is deliberately *not* tested: the Ethereum blockchain's own guaranteed
behaviors. A test that `call{value}` delivers value, or that `transfer`
sends the balance, would only re-assert the EVM's specification and prove
nothing about this protocol. Every net below pins a behavior of *these
contracts* — a decision, a rule, or a guard — not a property of the chain
they run on.

| File | Tests | What it pins |
|---|---|---|
| `test/SerialSigner.t.sol` | 25 | the verification protocol: window math, digest binding, inclusion proofs, the leaf-window wedge, replay death, canonical root construction |
| `test/SerialWallet.t.sol` | 23 | the base wallet's rotation mechanics: seats, stipends, rotation-first failure (the verdict announced either way), the 1,510 epilogue reserve against a gas-burning callee, refuel-during-transact, the registry-free exit |
| `test/SuccessionWallet.t.sol` | 36 | the composed wallet and its registry: deployment, rotation, stipend, failed inner call rotates and announces, funding, exit and unregistration, authority guards, isolation |
| `test/SerialSignerFuzz.t.sol` | 4 | property-based tests over the proof algebra (below) |
| `test/GasAB.t.sol` | 2 | differential equivalence: the production wallet against an independent baseline clone, driven through the same script (history: the file began as an ERC-1271 gas A/B; the ≈0 per-tx verdict and the 300k out-of-gas trace are recorded in its header) |
| `test/VanillaSpike.t.sol` | 6 | the vanilla-Merkle hashing conventions pinned against the JS side (leaf/node/root recipes, the OZ `MerkleProof` interop) |
| `test/E2ESerialBlob.t.sol` | 1 | the JS library's fast and slow blobs verified by the contract's `isValidSerialSignature` |

Division of labor: `SerialSigner.t.sol` tests the *verification protocol*
against a Solidity-built oracle tree (`test/SerialWitness.sol`, the same
vanilla dialect the contract verifies); `SuccessionWallet.t.sol` tests the
*wiring* — who may rotate, who may exit, what the registry does.

### The fuzz properties

The four fuzz tests run over randomized trees, keys, heights, and messages
— every run a fresh schedule:

- **P1 honest blob verifies** — round trip: an honestly built blob always
  verifies, on any tree shape. Includes a self-check that the library's
  verifier accepts what its own generator produced, so a failure is never
  mis-attributed to our verifier.
- **P2 every single-field mutation rejects** — the strongest cheap property
  an authentication path has: height ±1, foreign key, one flipped signature
  bit, wrong leaf position, width lied up or down, one flipped sibling,
  plus seeded random mutations — each must flip verification
  to reject.
- **P3 window boundaries** — `windowOf`/`windowStart` agree at every edge:
  first block, last block, next window's first block, interior.
- **P4 ceiling boundaries** — a height exactly `now + max` admits, one past
  rejects, a zero ceiling admits the current block only.

These properties exist because two bugs in this exact area (the 1-based
leaf ordinal off-by-one; the leaf-window wedge) were found by hand, and
each of these properties would have caught them automatically.

### Utility scripts (not part of the suite)

- `script/DeployRegistry.s.sol` — the bring-up deployer: deploys the
  registry, prints its address. Documented under Build and test above.
- `test/integration/schedule.py` — the vanilla-tree oracle. Reads the
  fixture's addresses and folds the root itself (independent of the
  Solidity fold); if the fixture root ever drifts, it fails loudly.

Supporting cast (imported by the nets): `test/Recipient.sol` (a target
contract that accepts or rejects calls), `test/Refueler.sol` (bounces ETH
back to the wallet mid-transaction, modeling refuel-during-spend),
`test/WalletA1271Baseline.sol` (the independent baseline clone for the
differential test), `test/SerialWitness.sol` (the vanilla tree oracle,
exposing proofs), and `test/fixtures/` (schedule material for integration
runs).

## Dependencies

Everything below is consumed by the contracts at build time; the exact
functions used are named so a reviewer can audit the real surface rather
than the whole library.

### The vanilla Merkle dialect — no external library

The schedule commitment is a plain, fixed-width Merkle tree (OZ
`StandardMerkleTree` conventions, no `solidity-mmr`):

    leaf hash   = keccak256( keccak256( abi.encode(["address"], [addr]) ) )
    branch hash = keccak256( concat( sorted(a, b) ) )    (by value)
    root        = the single top hash of the fixed-order level fold
    leafIndex   = 0-based; window w  <->  leafIndex w

`SerialSigner` verifies membership with OpenZeppelin's
`MerkleProof.verify(siblings, serialRoot, leaf)`; `SerialRootBuilder`
computes the root with the same recipes. No library from `deps/` is imported
anymore (`deps/solidity-mmr` is a leftover from the MMR era).

### `lib/openzeppelin-contracts` — OpenZeppelin Contracts v5.1.0 (git submodule)

Exactly one function:

- `ECDSA.recover(digest, signature)` — **production**, in
  `isValidSerialSignature`: recovers the signer address from the ECDSA
  signature over the bound digest, with the library's malleability and
  short-signature guards. Nothing else from OpenZeppelin is imported.

### `lib/forge-std` — Foundry's standard library v1.17.0 (git submodule)

Test-only surface: `Test` (the base contract with `setUp`/assertions),
`console2`, and the cheatcodes (`vm.roll`, `vm.prank`, `vm.sign`, `vm.deal`,
`vm.addr`, `vm.expectRevert`, `vm.expectEmit`, `makeAddr`) exercised through
it. Ships no production bytecode.

## Licence

MIT — see `LICENSE`. Third-party components keep their own licences (noted
there and in their directories).

The off-chain reference implementations live in the sibling repos:
[`succession-library-js`](https://github.com/kayagoban/succession-library-js)
(protocol core) and
[`succession-plugin`](https://github.com/kayagoban/succession-plugin)
(the browser extension reference client). The companion ERC drafts are
*Block-Clock Signature Schedule* (this repository's `SerialSigner` /
`SerialRootBuilder`) and *Rotation-Mandated Wallet* (`SerialWallet` /
`SuccessionWallet`).

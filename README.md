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

**`src/SuccessionWallet.sol`** — the deployable wallet, composing the
schedule with the rotation wallet at one address, born through the registry.
State is one address and one counter, packed in a single storage slot.
`transact()` is the only function that moves funds, and it is payable: the
current signer names the destination, value, calldata, and the successor.
Authentication is possession: `msg.sender` is both the authorization and the
rotation — one key, one spend. The signer seat moves *before* the external
call executes, so a reentrant call from the callee meets the new signer, not
the old one. The wallet accepts creation only from the registry, whose
address is hardcoded.

**`src/SuccessionRegistry.sol`** — deploys wallets and stores one lookup:
creator's address → wallet address. Anyone can find their wallet by asking
the registry with their own address. The registry takes no owner parameter:
the transaction itself proves who is calling, so a wallet cannot be created
under someone else's name.

A failed external call reverts the whole succession (`SpendCallFailed`): the
signer does not move, the counter does not advance, no stipend leaks. The
all-or-nothing rule is what keeps the wallet from demoting a key that just
proved unable to pay for its own transmission — the tests pin it from both
directions, including the subtle one where the external call replenishes the
wallet mid-transaction and the stipend is paid from money that did not exist
at entry.

## Build and test

Requires [Foundry](https://book.getfoundry.sh/).

```sh
forge install          # populates lib/ from .gitmodules (forge-std, OpenZeppelin)
forge build
forge test             # the full suite
```

## The tests

Six test files, 91 tests. Every test pins one property; the list below says,
in one sentence each, what each test proves. File-level note: the
`SerialSigner.t.sol` suite tests the *verification protocol* against a
Solidity-built oracle tree (the same MMR library the contract uses, grown
with the library's own `append`); the `SuccessionWallet.t.sol` suite tests
the *wiring* — who may rotate, who may exit, what the registry does.

### `test/SerialSigner.t.sol` — the verification protocol (25 tests)

**Window arithmetic**

- `test_windowOf_basic` — a height inside window *i* maps to *i*; the window's last block and the next window's first block land in different windows.
- `test_windowStart_roundtrip` — `windowStart(i)` is the first block of window *i*, and feeding it back through `windowOf` returns *i*.

**Digest binding**

- `test_serialDigest_binds_height_and_message` — the signed digest changes when the height changes and when the message changes; neither can be swapped after signing.

**The honest path**

- `test_valid_serial_signature_happy_path` — a blob signed by the current window's key, with that window's leaf proof, verifies.

**The ceiling (`maxHeightAhead`)**

- `test_ceiling_admits_height_within_max_ahead` — a height exactly `maxHeightAhead` blocks ahead of now verifies (equality admits).
- `test_ceiling_reverts_height_beyond_max_ahead` — one block past the ceiling reverts, even though the height is still inside the current window.
- `test_break_glass_tightening_kills_pending_blob` — lowering the ceiling retroactively kills a blob that verified before the change (the dial is read at verification time).
- `test_break_glass_loosening_restores_acceptance` — raising the ceiling admits a height that was beyond the old one.
- `test_zero_ceiling_admits_current_height_only` — ceiling 0 is legal and strictest: a height one block ahead of now reverts; a height at now verifies.

**Expired keys, future keys, impostors, replays**

- `test_oldwindow_key_signs_current_height_reverts` — **the attack the design exists to kill**: the private key of a long-expired window, honestly signing a digest at the *current* height with its own (still-valid-membership) leaf proof, is rejected. Membership alone would pass; the leaf-must-equal-the-named-window binding is what rejects it.
- `test_correct_window_leaf_still_verifies_after_binding` — the binding clause doesn't wound the honest path.
- `test_stale_window_reverts` — a blob signed for a past window is rejected once the chain has moved on.
- `test_future_window_reverts` — a blob signed for a window ahead of the chain's current one is rejected.
- `test_wrong_signer_reverts` — a blob naming a key that isn't in the schedule at all is rejected.
- `test_replayed_message_new_height_reverts` — the identical captured blob, presented after its window has passed, is rejected (replay is dead by construction, not by tracking).

**Tree extension (grafting)**

- `test_graft_extends_and_old_root_dies` — folding new window-keys onto the inscribed tree produces exactly the root that appending those keys to a real tree produces; the old root is replaced.

**Consensus-canonicality: the two things that must never drift**

- `test_append_order_is_load_bearing` — the same addresses folded in a different order produce a *different* root; "appended in window order" is therefore a consensus rule, and this test is its witness.
- `test_leaf_packing_is_load_bearing` — a leaf hashed from the raw 20-byte address (instead of the canonical 32-byte `abi.encode` form) fails membership; the packing convention is consensus, and the wrong packing dies loudly.

**Life across a root replacement**

- `test_continuity_across_graft` — the product's central user story in six beats: a pre-replacement blob verifies against the birth root; the root is replaced by folding in the next generation's keys (and the folded root equals the append-built root); the old blob now dies against the new root; a *fresh* proof for the same old window built against the new tree verifies (old windows are immutable history — proofs are position-based); a new-generation blob verifies against the new root; and new-generation leaf positions lie outside the old tree's node range by construction, so they could never have verified against the birth root.

**Constructor guard**

- `test_zero_stride_reverts` — a schedule whose window length is zero cannot be constructed.

**The reference root construction (`computeRoot`)**

- `test_empty_root_is_defined` — the birth seed is a derivable value, not a hard-coded constant.
- `test_computeRoot_birth_builds_tree_from_addresses` — folding the test keys from zero state yields exactly the root the library's own append-built tree yields.
- `test_computeRoot_chunked_equals_oneshot` — building in batches (each call's output feeding the next) gives the identical root to a one-shot build; chunked off-chain construction composes.
- `test_computeRoot_matches_rollUp_on_renewal` — extending the live tree's state via `computeRoot` equals the library's own `rollUp` on the same state.

**Scale**

- `test_large_scale_offline_build_and_validate` — the full dapp story at 5,000 keys: build the root in chunks via `computeRoot`, inscribe it, produce a signed blob for a window three-quarters up the schedule, verify it against an independently built oracle tree, then flip one byte of the proof and watch verification die.

### `test/SerialWallet.t.sol` — the base wallet's rotation mechanics (21 tests)

- `test_InitialSignerFundedAtBirth` — the first signer holds exactly the stipend; the wallet holds no surplus at birth.
- `test_UnderfundedBirthReverts` — deploying a wallet that cannot fund its first signer's stipend is rejected.
- `test_TransactMovesCrownAndIndex` — a spend moves the signer to the named successor and advances the rotation counter.
- `test_TransactEmitsSignerIsSeatedOnSuccess` — every successful rotation emits `SignerIsSeated()` (the event tooling filters on).
- `test_FailedTransactEmitsNothing` — a failed spend reverts the whole transaction; nothing is emitted because nothing happened.
- `test_TransactPaysSuccessorStipend` — the successor arrives funded.
- `test_TransactDeliversValue` — the spend delivers its ETH to the destination.
- `test_ForeignerCannotTransact` — only the current signer can spend.
- `test_OldCrownCannotTransactAgain` — after rotating, the previous signer has no authority (one key, one spend).
- `test_SelfSuccessionRejected` — rotating to yourself is rejected (the schedule must move forward).
- `test_SetStipendByRegnant` — the current signer can change the stipend.
- `test_SetStipendByForeignerRejected` — nobody else can.
- `test_LowBalancePaysWhatExists` — if the wallet holds less than the stipend, the successor gets the whole balance (a poor wallet never deadlocks).
- `test_RefuelDuringTxStillPaysStipend` — the stipend is paid from the *post-call* balance: if the external call itself replenishes the wallet mid-transaction, money that did not exist at entry funds the successor.
- `test_RefuelPartialPaysWhatArrived` — a partial replenishment funds the successor with whatever arrived.
- `test_EmptyWalletEmptyCallNoStipendLeak` — an empty wallet that earns nothing still completes the rotation, paying no stipend and creating no funds.
- `test_RevertedCallPaysNoStipendEvenAfterRefuel` — if the external call refuels *then* reverts, the refuel unwinds with it: no stipend, no rotation, all-or-nothing.
- `test_SovereignScrapeDrainsAllToDestination` — `scrape` moves the entire balance out.
- `test_SovereignScrapeForeignerRejected` — only the current signer can exit.
- `test_SovereignScrapeByNewCrownAfterRotation` — the exit door belongs to whoever holds the signer seat, at any rotation count.
- `test_SovereignScrapeIsRepeatable` — on the registry-free base wallet, exit can be repeated; each call drains whatever accumulated since.

### `test/SuccessionWallet.t.sol` — the composed wallet and its registry (38 tests)

**Birth and the ceiling's guard**

- `test_MaxHeightAheadSetAtDeploymentAndReadable` — the ceiling chosen at deployment is readable in state (tooling reads it to size its challenges).
- `test_SignerCanTurnTheGlass` — the current signer can change the ceiling.
- `test_StrangerCannotTurnTheGlass` — nobody else can, and a refused change leaves the value untouched (the guard is the spender's door).
- `test_BareSerialWalletIsDeployableByAnyone` — the base wallet can be deployed standalone, registry-free, and funds its first signer as usual.
- `test_WalletIsRegistered` — creating a wallet records creator → wallet in the registry.
- `test_KingZeroFundedAtBirth` — the first signer holds exactly the stipend; the rest of the birth funding stays in the treasury.
- `test_UnderfundedBirthUnspeakable` — the registry refuses to create a wallet that cannot fund its first stipend.
- `test_DoubleCreationRejected` — one creator, one wallet.

**Rotation**

- `test_CrownMoves` / `test_RotationIncrementsIndexTwice` — each spend moves the signer and advances the counter, through two successions.
- `test_SelfSuccessionRejected` — rotating to yourself is rejected.
- `test_ForeignCallerRejected` — a stranger cannot spend.
- `test_RetiredCrownRejected` — the previous signer's authority ends at the rotation.
- `test_ReplayByForeignerAfterRotationRejected` — neither the retired key nor a stranger can replay the rotation.
- `test_TrashRelayCannotRotate` — a nobody key cannot move the signer even naming itself as successor: possession *is* authentication.

**Stipend**

- `test_StipendMintsAtSuccession` — the successor arrives funded.
- `test_StipendPartialPaymentWhenWalletPoor` — a treasury below the stipend forwards its whole balance.
- `test_EmptyWalletPaysNothingSilently` — an empty treasury still completes the rotation, silently paying nothing.
- `test_SetStipendDoor` / `test_StipendDoorForeignerRejected` / `test_StipendDoorRetiredKeyRejected` — the stipend dial belongs to the current signer only.

**Loud failure and external calls**

- `test_FailedCallRevertsEverything` — a rejecting destination reverts the whole spend: the signer does not move, the counter does not advance, no stipend leaks.
- `test_SuccessfulCallToExternalContract` — a spend can call a contract with calldata; the call executes and the rotation completes.
- `test_ValueDeliveredToEOA` — a plain ETH transfer to an address arrives.

**Funding**

- `test_AnyoneCanFund` — anyone can top up the treasury with a plain transfer.
- `test_SpendCarriesValueIntoTreasury` — the spend entry point is payable; a sweep can ride the rotation call.

**Exit (`scrape`)**

- `test_ScrapeDrainsWalletToDestination` — exit moves the entire treasury.
- `test_ScrapeRemovesRegistryEntry` — exit deletes the registry line.
- `test_ScrapeForeignerRejected` / `test_ScrapeRetiredKeyRejected` — only the current signer; a retired key has no exit authority.
- `test_RotationThenScrapeByCurrentCrown` — the current signer exits, and the unregistration works regardless of how many rotations happened.
- `test_ScrapeEmptyWalletStillUnregisters` — a zero-balance exit still unregisters (transferring zero doesn't fail the call).
- `test_ScrapeToEOAAfterTopUpDrainsEverything` — a topped-up treasury drains in full.
- `test_ScrapeIsOnceOnly_SecondCallReverts` — exit is once-only: the registry line is gone, and deleting a nonexistent line reverts.
- `test_ScrapeStateAfterExitIsDead` — after exit, the wallet is a documented corpse: storage persists, the registry line is gone, and this test records exactly what the leftover authority can and cannot do.

**Registry guard**

- `test_RemoveWalletByStrangerRejected` / `test_RemoveWalletByFirstSignerHimselfRejected` — nobody but the wallet contract itself (acting via `scrape`) can delete a registry line — not a stranger, not even the key the line was created under.

**Isolation**

- `test_TwoUsersAreIsolated` — two wallets from one registry never interact; one kingdom's rotation leaves the other untouched.

### `test/SerialSignerFuzz.t.sol` — property-based tests over the proof algebra (4 tests)

Instead of fixed examples, these run over randomized trees, keys, heights,
and messages — every run a fresh schedule:

- `testFuzz_P1_honest_blob_verifies` — *round trip*: on a random tree of 2–64 keys, an honestly built blob (constructed by the contract's own `computeRoot`, proof from the library's own generator, signed with the window's key) always verifies. Includes a self-check that the library's verifier accepts what its own generator produced, so a failure is never mis-attributed.
- `testFuzz_P2_every_mutation_rejects` — *the strongest cheap property an authentication path has*: take an honest blob and perturb **each field one at a time** — height ±1, foreign key, one flipped signature bit, wrong leaf position, width lied upward and downward, one flipped sibling, one flipped peak, plus seeded random mutations — and every single perturbation must flip verification to reject.
- `testFuzz_P3_window_boundaries` — at random window indices, `windowOf`/`windowStart` agree at every edge: the window's first block, last block, next window's first block, and the interior.
- `testFuzz_P4_ceiling_boundaries` — at random ceiling values 0…6: a height exactly `now + max` admits, one past rejects, and a zero ceiling admits the current block only.

These four properties are quoted in the draft ERC's Security
Considerations; they exist because two bugs in this exact area (the
1-based leaf ordinal off-by-one; the leaf-window wedge) were found by
hand, and each of these properties would have caught them
automatically.

### Instruments, not nets

Two files run in `forge test` but are measuring tools rather than
pass/fail nets:

- `test/FixtureRootCalc.t.sol` — prints the schedule root for the
  integration fixture (its own header says: not part of the net). It
  always passes; it exists so the fixture's constants can be
  regenerated on demand.
- `test/GasAB.t.sol` — an A/B pair (one wallet with ERC-1271 support,
  one without) whose value is the *gas report*, read with
  `forge test --match-contract GasAB -vvvv`. Both tests trivially pass;
  the evidence is the measured ≈0 per-transaction cost difference.

Supporting cast: `test/Recipient.sol` (a target contract that accepts or
rejects calls), `test/Refueler.sol` (bounces ETH back to the wallet
mid-transaction, modeling refuel-during-spend), `test/WalletA1271Baseline.sol`
(the A arm of the gas comparison), `test/SerialWitness.sol` (a tree that
grows via the library's own `append` and exposes proofs), and
`test/helpers/RootCalcFixture.sol` (the fixture calculator's engine).

## Dependencies

Everything below is consumed by the contracts at build time; the exact
functions used are named so a reviewer can audit the real surface rather
than the whole library.

### `deps/solidity-mmr` — the Merkle Mountain Range dialect

Vendored copy of [wanseob/solidity-mmr](https://github.com/wanseob/solidity-mmr)
(MIT, © 2019 Wanseob Lim) at `deps/solidity-mmr/contracts/MMR.sol`. Used by
both `SerialSigner` and `SerialRootBuilder`. **Consensus-critical: this
library's algebra is the commitment scheme.** Functions used:

- `MMR.append(tree, data)` — *tests only*: grows the oracle trees the
  verification results are checked against.
- `MMR.tree.getRoot(tree)` — *tests only*: the oracle root to compare against.
- `MMR.getMerkleProof(tree, index)` — *tests only*: generates the (peaks,
  siblings) proof material.
- `MMR.getLeafIndex(width)` — **production**: the node position of the
  1-based leaf ordinal. Used by the verifier to bind `blob.leafNode` to the
  named window, and by the tests to build blobs.
- `MMR.inclusionProof(root, width, index, data, peaks, siblings)` —
  **production**: the membership check that returns `true` from
  `isValidSerialSignature`.
- `MMR.peaksToPeakMap(width, peaks)` / `MMR.peakMapToPeaks(width, peakMap)` /
  `MMR.peakUpdate(width, peakMap, leaf)` — **production** (inside
  `computeRoot`): the fold algebra that extends the tree state one leaf at a
  time.
- `MMR.peakBagging(width, peaks)` — **production**: mixes the peaks and the
  leaf count into the schedule root (this is what makes `width` self-checked
  inside the root). Also defines the canonical empty-tree root at width 0.
- `MMR.rollUp(...)` — *tests only*: the library's own extension function,
  which `computeRoot`'s renewal output must match bit-for-bit.
- `MMR.numOfPeaks(width)` — *tests only*: sanity-checks the peaks-array
  length in the chunked-build test.

Not consumed: `MMRWrapper.sol`, `TestMMRChar.sol`, `Migrations.sol` (library
infrastructure, shipped for completeness).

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

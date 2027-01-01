"""Actor derivation for the localnet suite.

Self-contained: no env file, no family counter, no private vault. The actors
are derived from anvil's well-known default mnemonic (public knowledge —
it ships in every anvil/shared-seed disclosure and funds the default
accounts); a fresh anvil resets nothing here because the derivation is
deterministic and the accounts are only ever used on the local chain.

Paths mirror the contract's own design vocabulary:
  kings  — the signer sequence the committed key list holds:
           m/44'/60'/235711'/0/<n> (the list order is the index in the root)
  workers — logistics keys (courier, stranger), OUTSIDE the signer namespace
            so no lock can ever land on one: m/44'/1'/235711'/0/<n>

The funding root is anvil's first default account (genesis account 0), or
any of the default anvil accounts when more gas is needed.
"""

from eth_account import Account
from eth_account.hdaccount import HDPath, seed_from_mnemonic

# anvil / hardhat default mnemonic — public knowledge, local-chain only.
ANVIL_MNEMONIC = "test test test test test test test test test test test junk"

# anvil's first genesis account (well-known key: the genesis funder).
GENESIS_FUNDER = Account.from_key(
    "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
)


class Actors:
    """All the accounts one localnet run needs."""

    def __init__(self):
        seed = seed_from_mnemonic(ANVIL_MNEMONIC, "")

        def king(n: int) -> Account:
            return Account.from_key(
                HDPath(f"m/44'/60'/235711'/0/{n}").derive(seed)
            )

        def worker(k: int) -> Account:
            return Account.from_key(
                HDPath(f"m/44'/1'/235711'/0/{k}").derive(seed)
            )

        self.king0 = king(0)
        self.king1 = king(1)
        self.king2 = king(2)
        self.king3 = king(3)
        # the committed list runs deeper than the named kings so the
        # ceremony can walk past position 3 without re-deploying.
        self.reserve = [king(n) for n in range(4, 8)]
        self.courier = worker(0)
        self.stranger = worker(1)

    def kings(self):
        """The ordered key list wallets commit to (index = list position)."""
        return [self.king0, self.king1, self.king2, self.king3] + self.reserve

    def all(self):
        return [self.courier, self.king0, self.king1, self.king2,
                self.king3, self.stranger]

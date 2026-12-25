# VeilVault

Privacy-preserving rewards for a Flap Pool Launch tax token, built for the
BNB Chain Privacy Hackathon (Flap track: Privacy-Powered Token Launches).
Testnet only (BNB Smart Chain testnet, chain 97). No mainnet deployment,
no real funds.

## The problem

Token tax revenue usually gets paid out to known holder wallets, in amounts
that map straight back to how much each wallet held. Anyone watching the
chain can link a reward to an identity and a position size.

## How VeilVault works

1. A tax token is launched through Flap Pool Launch. The whole supply seeds
   the V2 pool; 90% of tax revenue dispatches to VeilVault and 10% is burned.
   If the raise misses its target before launch, contributions refund.
2. The operator opens a reward epoch: a Merkle root over one-time ephemeral
   eligibility keys, plus one uniform denomination for everybody in the epoch.
3. An eligible holder claims once, to a fresh stealth address. The claim
   carries a Merkle proof, an ephemeral-key signature bound to the recipient
   address (so a relayer cannot redirect it), and a nullifier that blocks
   double-claims. Anyone may relay the transaction.
4. Uniform denominations break the amount-to-position link; the claim event
   carries no leaf identity.

## Honest privacy limits

This is not a ZK system and does not claim to be one.

- The snapshot builder knows the leaf set it built the Merkle tree from.
- Claim transactions themselves are public.
- Stealth-address unlinkability also depends on funding gas without linking
  to a main wallet (relayer or fresh funding).

What it does protect: reward amounts no longer reveal position size, and a
claim does not have to land in the wallet that earned it.

## Live testnet deployment (chain 97, 2026-12-23)

| Item | Address / tx |
|---|---|
| VeilVaultFactory | `0x845C660FabE57881568a8F7510e50F53Ed120DC7` |
| VeilLauncherFactory | `0xC2598822eB6AfB5b484Dac867b4dBB68412e55FF` |
| Launcher | `0x6f70a2f8CeFF787bBf613109E3CC58DDF6F83fCe` |
| Tax token (VEIL) | `0x6439880521e0aa8C10137Ebe0F0263C627A17777` |
| Pool | `0x7d8853b8EdAF23E398802e3026b329d1F783fDBc` |
| VeilVault | `0x0649ee1C59c4C6C8eD582b6Ac3574330fab1EB3E` |
| Launch tx | `0xb515b825cfbb1c4fe98e6cbf2344e95ebfcd5468740cc55683fd993820279852` |
| Tax dispatch tx | `0x6ecbeed326316f190762d722781742444c22d604e9ed269dd6d61565b33acc55` (244.21 MockUSD into the vault) |
| Epoch 1 open tx | `0x132975d9767169ce202efd5426be37489bbbfa0d1b5637b443649d38e24c68b1` |
| Stealth claim tx | `0x1661ebe43b8f6700ec31576b0a678b24c13bfbbe625ec1f20db4817fa86895b1` (30.526 MockUSD, 1 of 4 leaves claimed) |

The demo quote asset is MockUSD
(`0x190C989D5665a0e404B444b53CAE9AbCfb600157`, anyone can mint; Portal quote
price $1). Native BNB quotes are also supported by the contracts.

## Repository layout

- `contracts/src/FlapTypes.sol` — Portal ABI types/interfaces
- `contracts/src/VeilLauncher.sol` — raise-to-target, then
  `launchTaxTokenV2` in the same transaction; refunds if the target is missed
- `contracts/src/VeilVault.sol` — epochs, Merkle eligibility, nullifiers,
  stealth claims; balance-delta accounting; `vaultUISchema()`
- `contracts/src/VeilFactories.sol` — `VeilLauncherFactory` (lf-v1,
  Portal-only `newLauncher`) and `VeilVaultFactory` (pl-v1, onlyHub, checks
  the paired launcher, the 90% vault tax slot, and full supply into the pool)
- `contracts/test/` — unit + fuzz tests and a live Portal fork test
- `contracts/script/deploy.py` — end-to-end testnet deployment script
- `ui/index.html` — zero-dependency preview UI reading live chain-97 state
- `ui/veil-vault.zip` — Flap vault-component-template package
  (sha256 `2d725912f46a43c3adc537a3ca231435ca4db16eb0ce054d92de67f578ac54f4`,
  `vault:verify-package` passed; preview link pending Flap team Workbench)
- `docs/` — preview screenshots

Launcher and Vault are non-upgradeable.

## Tests

Foundry, solc 0.8.26:

```bash
cd contracts
forge test
# live fork test against the real chain-97 Portal:
BSC_TESTNET_RPC_URL=<your testnet RPC> forge test --match-contract VeilFork
```

17 tests + 1 fork SKIP (no RPC) passing at deployment time: double-claim and forged-proof reverts,
recipient-redirect revert, epoch budget/close refunds, denomination
conservation fuzz (257 runs), stranger-key fuzz (257 runs), ERC20-quote
launch + claim, refunds, factory spec/schema checks, and the full fork flow
(Portal `newLauncher` → raise → launch → pool trades → tax dispatch →
epoch → stealth claim).

## Reproduce the deployment

Testnet only. You need a throwaway testnet wallet with at least 0.01 tBNB
(gas plus the 0.005 tBNB salt-lock fee) and Foundry build artifacts:

```bash
cd contracts
forge build
mkdir -p secrets   # git-ignored; never commit this directory
# put your testnet-only key in secrets/testnet-wallet.txt as: Private key: 0x...
python script/deploy.py
```

The script deploys both factories, creates a Launcher through the real
Portal, mints MockUSD, launches, trades to generate tax, dispatches it into
the vault, opens an epoch, and claims to a stealth address.

## Status

Hackathon prototype. Not audited. Do not use with real funds.

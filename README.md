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

## Live testnet deployment v3 (chain 97, 2026-12-25)

| Item | Address / tx |
|---|---|
| VeilVaultFactory | `0x05E1A4Ffbe2e8675bba36d02fE4Fb966f47BC76C` |
| VeilLauncherFactory | `0xb9D8332163745BF73903F780e42C09e0b778eea8` |
| Launcher | `0x76009803634Fa8B8e1a6CD84aB7Ef68f3ce77050` |
| Tax token (VEIL) | `0x5434D2446F67FEFB47E56AFEC77A0F2E65537777` |
| Pool | `0x254290B232E1796D87dFB46E4e1C13e0df7De0ED` |
| VeilVault | `0xe5F26f6B46357307EC75Ad0e52c337B8116D3e91` |
| Launch tx | `0xf31c11e5cc9445b88c4aee32ce890379efe63ce4e4f7c845cc8e153b98df20ca` |
| Tax dispatch tx | `0x098fae9fc483d7a5a851e4abbf74ad0e20fe77605ec17820b4de23a37aca5dfe` (311.740 MockUSD into the vault) |
| Epoch 1 open tx | `0x83d14c9d3017264fbf5fc3c34858e1a64b98277cd63051ae5c145bb860b8a461` |
| Contributor claim tx | `0x6dc763439a6012400e1823b4810bffaf7366cfcba1b6b4bebef3d24c2f5dae35` (449,436.796 VEIL bought in launch tx, claimed pro-rata) |
| Epoch 1 | 16 leaves, 2.0 MockUSD denomination, 1-day challenge period; stealth claim after challenge (pending, not yet claimed) |
| Metadata CID | `bafkreif2frph4nrz3qedihep7q57fzqutwogivp5jigy2jo7b7ietl6hlq` (uploaded via Flap upload API) |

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
  (sha256 `4fa7cd4e590ebeac220c93ee44843f2e1da58dd4aa1d0b81178ddc590c064c29`,
  `vault:verify-package` passed; preview link pending Flap team Workbench)
- `launcher-component/veil-launcher/` — Launcher detail component source
  (`launcher-detail/v1`, three files, bound to the v3 LauncherFactory;
  `launcher:check-source` passed)
- `ui/veil-launcher.zip` — packaged Launcher component
  (sha256 `97cb792f3d4ca46a9d126609b24a303861c8085ae6bca5b7758e78b731623210`)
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

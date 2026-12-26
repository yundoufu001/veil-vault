# VeilVault

Privacy-preserving rewards for a Flap Pool Launch tax token, built for the
BNB Chain Privacy Hackathon (Flap track: Privacy-Powered Token Launches).
Testnet only (BNB Smart Chain testnet, chain 97). No mainnet deployment,
no real funds.

Pseudonymous, not anonymous: uniform denominations break the
amount-to-position link, but the operator knows the leaf-to-holder mapping
(see Honest privacy limits below). The public App is a read-only preview
(live RPC reads, no wallet signing); the claim action lives in the Flap
vault component (Workbench preview link pending). Claim inputs
(ephemeral key, Merkle proof, signature) are operator-issued for this
prototype; holder-side tooling to obtain/sign them is out of scope here.

## The problem

Token tax revenue usually gets paid out to known holder wallets, in amounts
that map straight back to how much each wallet held. Anyone watching the
chain can link a reward to an identity and a position size.

## How VeilVault works

1. A tax token is launched through Flap Pool Launch. Half the raise seeds
   the V2 pool and half buys in the same launch transaction, held for
   pro-rata contributor claims (C1). The full token supply enters the
   pool; the contributor buy is bought from that pool in the launch tx.
   Buy/sell tax is 10%/10% for 30 days;
   90% of tax revenue dispatches to VeilVault and 10% is burned.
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

- Pseudonymous, not anonymous: the operator/snapshot builder knows the
  leaf-to-holder mapping it built the Merkle tree from.
- Claim calldata is public and carries the ephemeral key in plaintext;
  claim transactions themselves are public.
- Ephemeral keys and stealth recipients are one-time on-chain (reuse
  reverts, as does stealth = ephemeral/operator/guardian/launcher/vault),
  but a stealth address unrelated to the earning wallet is not enforced;
  funding it from a known wallet re-links the claim.
- Stealth-address unlinkability also depends on funding gas without linking
  to a main wallet (relayer or fresh funding).

What it does protect: reward amounts no longer reveal position size, and a
claim does not have to land in the wallet that earned it.

## Live testnet deployment v6 (chain 97, 2026-12-25)

| Item | Address / tx |
|---|---|
| VeilVaultFactory | `0x6c4114B9f4ae11323a8d706f9EC01515fA8e3A65` |
| VeilLauncherFactory | `0x32eFDC26cc6170132f8E5DF956844D868A8fAde8` |
| Launcher | `0xdC63b387b682e6C14f4497F7251697f91b3667bE` |
| Tax token (VEIL) | `0x2f57b4f39D9040AB74173e3371f2d4bB42a27777` |
| Pool | `0x442B823175e19FFc67Ff3f21BF84136321E13Fce` |
| VeilVault | `0xBF6e2Ef377F5477C344218293f76e2A748a176A6` |
| Launch tx | `0xa4b755114c2c95624d6eebfb538ffcf333c2efecb96c1becb74b605a594e29ee` |
| Tax dispatch tx | `0x0abb6135e500215701d4eb89aae85c32cd10392b76532e844067e225a725ceba` (276.713 MockUSD into the vault) |
| Contributor claim tx | `0x6b5dc9cd823b35baafc12ae6b4b06e824d4e241d2044996d105f0500fd7eb1d6` (449,436.796 VEIL bought in launch tx, claimed pro-rata) |
| Epoch 1 open tx | `0xf95ee628b0807daf8cc07bd1e11d2d1518eb74a6d4405e3e0ab1c5623070a028` |
| Epoch 1 | 16 leaves, 2.0 MockUSD denomination, 1-day challenge period ended 2026-12-26 18:17:57 CST (on-chain claimStart); as of 2026-12-26, 1/16 claimed, unallocated 244.713 MockUSD (epoch budget was reserved at openEpoch, so a claim does not change unallocated) |
| Epoch 1 stealth claim tx | `0xad4b476abd358b348236ff01592189326d2629c5bd3c892827fc5b0e9878035c` (status 1, block 150710526; 2.0 MockUSD to stealth `0xe7D7e1BDE3337f54a9c4b1DA051Df2B159e38474`, claimedCount 0 -> 1) |
| Metadata CID | `bafkreif2frph4nrz3qedihep7q57fzqutwogivp5jigy2jo7b7ietl6hlq` (uploaded via Flap upload API) |

Historical note: v6 supersedes the earlier testnet deployments (v3/v4/v5)
after bug-hunt rounds fixed accounting-phantom quota on balance recovery,
one-time ephemeral/stealth enforcement, serialised challenge periods,
guardian operator/guardian rotation, two-step guardian rotation, cross-kind
beacon upgrade rejection, contract-wallet refund/claim redirection, and
role-collision checks. Earlier addresses are historical only, not the
current deployment.

The demo quote asset is MockUSD
(`0x190C989D5665a0e404B444b53CAE9AbCfb600157`, anyone can mint; Portal quote
price $1). Native BNB quotes are also supported by the contracts.

## Repository layout

- `contracts/src/FlapTypes.sol` — Portal ABI types/interfaces
- `contracts/src/VeilLauncher.sol` — raise-to-target, then
  `launchTaxTokenV2` in the same transaction; refunds if the target is missed
- `contracts/src/VeilVault.sol` — epochs, Merkle eligibility, nullifiers,
  stealth claims; balance-delta accounting; `vaultUISchema()`
- `contracts/src/VeilBeacon.sol` — minimal beacon + ERC1967 beacon proxy
- `contracts/src/VeilFactories.sol` — `VeilLauncherFactory` (lf-v1,
  Portal-only `newLauncher`) and `VeilVaultFactory` (pl-v1, onlyHub, checks
  the paired launcher, the 90% vault tax slot, and full supply into the pool)
- `contracts/test/` — unit + fuzz tests and a live Portal fork test
- `contracts/script/deploy.py` — end-to-end testnet deployment script
- `contracts/script/mine_salt.py` — salt miner for the 7777 token suffix
- `contracts/script/claim_epoch.py` — stealth claim after the challenge
  period (`--dry-run` simulates first; secrets stay local, git-ignored)
- `tools/build_epoch.py` — epoch eligibility builder (retrospective
  snapshot/TWAB, one leaf per holder, fresh shared-funder cluster removal;
  requires `eth_hash` (pip `eth-hash`) or `pysha3` for Keccak-256 — not
  NIST SHA3)
- `ui/index.html` — zero-dependency preview UI reading live chain-97 state
- `ui/veil-vault.zip` — Flap vault-component package for v6
  (sha256 `09b77284b912c346e40614fe1af27bca10dc7423527c9c786ee50399a2b142d4`,
  18,638 bytes, artifactId `vaultui_veil-vault_01MAPBJZVGVX9H5FW6394MH1Q8`;
  bound to the v6 LauncherFactory/token below). The component wires real
  vault reads (epoch, denomination, claimed count, unallocated revenue,
  operator/guardian) and the stealth claim action (epochId, ephemeral,
  stealth recipient, Merkle proof, signature) through the Flap SDK
  (`sdk.readContract` / `simulateContract` / `writeContract`), with a
  filled `VaultABI.ts` and en/zh i18n. `vault:check`, `vault:e2e` (blocking 0), `vault:package` and
  `vault:verify-package` passed on this exact file (2026-12-25);
  preview link pending Flap team Workbench.
  The self-written `ui/index.html` / `docs/` App is the public read-only
  preview, not the claim surface.
- `vault-component/veil-vault/` — Vault UI component source
  (Component.tsx / VaultABI.ts / i18n.json / manifest.json, same files
  as inside `ui/veil-vault.zip`). Manifest binding is factory-scoped:
  `factoryAddress` is the VeilLauncherFactory
  `0x32eFDC26cc6170132f8E5DF956844D868A8fAde8` (the factory that created
  this launcher/token pair, with the 7777-suffix VEIL token as proof
  token), not the VeilVaultFactory; the Workbench injects the vault
  address at runtime.
- `launcher-component/veil-launcher/` — Launcher detail component source
  (`launcher-detail/v1`, three files, bound to the v6 LauncherFactory)
- `ui/veil-launcher.zip` — packaged Launcher component
  (sha256 `63d1f92640c2b1ed9539fbcc92b09ba1c42df9f05ee92581b98f78cc69a2dc3d`, 2,976 bytes)
- `docs/` — `docs/index.html` is the same read-only preview App;
  `docs/preview.png` is a self-written App preview card, not a Flap
  Workbench screenshot (the earlier duplicate `official-preview.png`
  was removed to avoid implying otherwise).

Component template provenance: official
`flap-sh/flap-vault-component-template`
(https://github.com/flap-sh/flap-vault-component-template). Commands used:
`yarn vault:scaffold veil-vault`, `yarn vault:check`, `yarn vault:e2e`,
`yarn vault:package`, `yarn vault:verify-package` (launcher component:
`launcher:check-source`). The component depends on the template's
`@/src/sdk` / `@/src/ui` aliases, so it builds/previews inside that
template checkout, not standalone from this repo.

Launcher and Vault are beacon proxies: implementations are upgradeable
only by the Guardian through the factory (`upgradeVaultImplementation` /
`upgradeLauncherImplementation`; each beacon pins its implementation kind,
cross-kind upgrades revert). This is a trust assumption, disclosed, not hidden.

## Tests

Foundry, solc 0.8.26:

```bash
cd contracts
forge test
# live fork test against the real chain-97 Portal:
BSC_TESTNET_RPC_URL=<your testnet RPC> forge test --match-contract VeilFork
```

44 tests PASS, 0 failed, 0 skipped at v6 deployment time (2026-12-25):
15 unit/fuzz tests in `Veil.t.sol`, 28 attacker-perspective tests in
`VeilAttack.t.sol`, and 1 live Portal fork test in `VeilFork.t.sol`
(fork run with a freshly mined salt via `VEIL_FORK_SALT_HEX`).
Coverage includes double-claim, forged-proof and stranger-key reverts,
recipient-redirect revert, epoch budget/close refunds, denomination
conservation fuzz (256 runs configured in `foundry.toml`), ERC20-quote
launch + claim, refunds, factory spec/schema checks, reentrancy,
operator/guardian separation, beacon upgrade-to-EOA rejection, veto
window-quota restore, sync-recovery shortfall offset, ephemeral/stealth
reuse rejection, serialised challenge periods, guardian rotation, and
the full fork flow (Portal `newLauncher` →
raise → launch → pool trades → tax dispatch → epoch → stealth claim).

## Reproduce the deployment

Testnet only. You need a throwaway testnet wallet with at least 0.01 tBNB
(gas plus the 0.005 tBNB salt-lock fee) and Foundry build artifacts:

```bash
cd contracts
forge build
pip install web3 eth-account eth-keys eth-hash eth-abi
mkdir -p secrets   # git-ignored; never commit this directory
# put your testnet-only key in secrets/testnet-wallet.txt as: Private key: 0x...
# Mine a fresh salt first (script/mine_salt.py) and pass VEIL_SALT — the
# committed salt was consumed by an earlier deployment and the script refuses to reuse it.
# Set VEIL_META_CID to a real uploaded metadata CID (required, no default).
# Do not set VEIL_OPERATOR to an
# address whose key is not secrets/operator-key.json (the script signs
# openEpoch with that file / a freshly generated operator key).
python script/deploy.py
```

The script deploys both factories, creates a Launcher through the real
Portal, mints MockUSD, launches, trades to generate tax, dispatches it into
the vault, opens epoch 1. The stealth claim happens only after the 1-day challenge
period, as a separate step; the script does not fake it.

## Demo disclosure & guardrails

The v6 demo is self-generated: the 16 epoch leaves and the tax-generating
trades are self-traded testnet activity, not organic holders or volume.
Guardrails: operator must differ from creator and from guardian; epochs need at least 16
leaves, at most 25% of unallocated per epoch and 50% rolling 7 days, a
1-day challenge period with Guardian veto (only one epoch in challenge
at a time), denomination tiers, and a dataHash pinning the published
leaf list. Guardian operating procedure: before the challenge period
ends, the guardian must recompute the Merkle root from the published
leaf list and veto on any mismatch — merely checking that a dataHash
exists is not enough. Eligibility (C3) is built by
`tools/build_epoch.py` as above.

## Status

Hackathon prototype. Not audited. Do not use with real funds.

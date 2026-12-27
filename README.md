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
- The ephemeral key must be an EOA private key (plain ecrecover); ERC-1271
  contract-wallet ephemerals cannot claim.
- With a fee-on-transfer quote token the transfer fee is borne by the
  claim recipient (the vault accounts the full denomination as claimed);
  such quotes also cannot reach the launch target and are not supported
  end-to-end (documented limitation, covered by tests).

What it does protect: reward amounts no longer reveal position size, and a
claim does not have to land in the wallet that earned it.

## Live testnet deployment v7 (chain 97, 2026-12-26)

| Item | Address / tx |
|---|---|
| VeilVaultFactory | `0x8C27270CC6CFa30a569451528e8F8Cee2a90FDD6` |
| VeilLauncherFactory | `0xCA1A0BA87Ce5D45D0f02CcC98aE6467dF384842B` |
| Launcher | `0x9c36f382C218852Cd6D84fCE3130c5115991cAa3` |
| Tax token (VEIL) | `0x075b7Bf4E945FF7DFc0C9930c6CA48F32dF47777` |
| Pool | `0x296e07894612Fe5ef516d14bc52A72159eb54a6A` |
| VeilVault | `0x2C7337fF55Bbe10f7DE73d3DCE1529C0CD925aab` |
| Launch tx | `0xa3f3ff026c0a0f5bd6edc9279ee00a5eec83f08dd8de58ab1a261b2ebb5ee77c` |
| Tax dispatch tx | `0x1d6064a9c3443562352983a49a2b610a0dd12b1d97d24b485307d4644330f47e` (276.713 MockUSD into the vault) |
| Contributor claim tx | `0x8c34b7a04c0bc11cd64d4502bca4b944e48098a5a435ca112c67ad6c6282e411` (449,436.796 VEIL bought in launch tx, claimed pro-rata) |
| Epoch 1 open tx | `0xa959edd07c522867613a16b3bb287e5e03f5f7ee165ebf3d6a7ab86d34bb8340` |
| Epoch 1 | 16 leaves, 2.0 MockUSD denomination, 1-day challenge period ended 2026-12-27 19:04:35 CST (on-chain claimStart 1798369475); as of 2026-12-27, 1/16 claimed, totalClaimed 2.0 MockUSD, unallocated 244.713 MockUSD (epoch budget reserved at openEpoch; claiming does not change unallocated) |
| Stealth claim tx | `0xeeb9e6a35d580bbd35e043e86b5dd140188c46c143013a74001894c948f48eb2` (status 1, block 150908549; 2.0 MockUSD to fresh stealth address `0xA33bADd20D27814f2ABC22C99B73e108f526bC91` after the challenge period) |
| Metadata CID | `bafkreif2frph4nrz3qedihep7q57fzqutwogivp5jigy2jo7b7ietl6hlq` (uploaded via Flap upload API) |

Historical note: v7 supersedes the earlier testnet deployments (v3/v4/v5/v6; v6 epoch 1 completed its first stealth claim 1/16 on 2026-12-26, tx `0xad4b476abd358b348236ff01592189326d2629c5bd3c892827fc5b0e9878035c`)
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
- `ui/veil-vault.zip` — Flap vault-component package for v7
  (sha256 `3777cc4862325baeb92d2bf43b2ba9f4e789e2b2123f636da24bf43001692f99`,
  18,721 bytes, artifactId `vaultui_veil-vault_01MAS0EWFGSNKEDRVR4F6B4FNF`;
  bound to the v7 VaultFactory/token below). The component wires real
  vault reads (epoch, denomination, claimed count, unallocated revenue,
  operator/guardian) and the stealth claim action (epochId, ephemeral,
  stealth recipient, Merkle proof, signature) through the Flap SDK
  (`sdk.readContract` / `simulateContract` / `writeContract`), with a
  filled `VaultABI.ts` and en/zh i18n. `vault:e2e` (blocking 0) and `vault:package` passed on this exact file,
  and check/verify were re-run for real via `tools/verify_vault_package.mjs`
  with nonexistent-folder/zip negative controls (2026-12-26, re-run for v7);
  preview link pending Flap team Workbench.
  The self-written `ui/index.html` / `docs/` App is the public read-only
  preview, not the claim surface.
- `vault-component/veil-vault/` — Vault UI component source
  (Component.tsx / VaultABI.ts / i18n.json / manifest.json, same files
  as inside `ui/veil-vault.zip`). Manifest binding is factory-scoped:
  `factoryAddress` is the VeilVaultFactory
  `0x8C27270CC6CFa30a569451528e8F8Cee2a90FDD6` (the factory that created
  this Vault; per the template manifest docs the Vault address is
  runtime-derived by Flap in factory mode), with the 7777-suffix VEIL
  token as proof token. The Launcher component separately binds the
  VeilLauncherFactory.
- `launcher-component/veil-launcher/` — Launcher detail component source
  (`launcher-detail/v1`, three files, bound to the v7 LauncherFactory)
- `ui/veil-launcher.zip` — packaged Launcher component
  (sha256 `2d125954ad1ad42bda712d2a7f449a41445338597c8d05218197b1601e78d86b`, 2,984 bytes)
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

50 tests PASS, 0 failed, 0 skipped at v7 deployment time (2026-12-26):
15 unit/fuzz tests in `Veil.t.sol`, 34 attacker-perspective tests in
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

The v7 demo is self-generated: the 16 epoch leaves and the tax-generating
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

# VeilVault

Pseudonymous reward epochs for a Flap Pool Launch tax token, built for the
BNB Chain Privacy Hackathon (Flap track: Privacy-Powered Token Launches).
Testnet prototype only (BNB Smart Chain testnet, chain 97). No mainnet
deployment, no real funds, and no mainnet enable/eligibility has been
obtained: the contracts are self-written (beacon-proxy shape aligned with
the Flap checklist) and have not been migrated onto Flap's official base
classes.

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
  leaf-to-holder mapping it built the Merkle tree from. Against that
  operator there is no privacy at all.
- The pseudonymity set is small. The contract minimum is 16 leaves, i.e.
  at most 4 bits of leaf-level uncertainty at epoch start, and it only
  shrinks as claims land (claimed count and claim events are public), so
  late claimants sit in a smaller set than early ones. 16 is a floor for
  opening an epoch, not a strength claim; larger epochs are an
  operational requirement, not a contract guarantee.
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

## Live testnet deployment v9 (chain 97, 2026-12-27)

| Item | Address / tx |
|---|---|
| VeilVaultFactory | `0x15A3fDbF09e05d6Ca8296D6c375a54D782b89E2b` |
| VeilLauncherFactory | `0xb5c8393554C8C557BFF96758E318117a09B9F091` |
| Launcher | `0xCe0f5d9cFE4d7D5F879ccee6E00b5178cAE65824` |
| Tax token (VEIL) | `0x808C40b01e22f1756f95c377f33d4bEA40387777` |
| Pool | `0x8Da92FB3A8B04E3cc61f89E57d8352C6A0BC12c1` |
| VeilVault | `0xb8eD2F047Ed2B25263ac1ab6d23d23e5bdfF6c5a` |
| Launch tx | `0xa44ab1651490369ed24018c7195857e91832f8afa9a57754e7563241a1eb1cc8` |
| Tax dispatch tx | `0x6a20defda56f70160ca613ea997def323eb2e6874ff4d563398dfb58b492a274` (326.853 MockUSD into the vault) |
| Contributor claim tx | `0x1fd4b910fe622c76b966519ab73896d01951fece1fc1ae5d5cb2f9e26e6e41df` (449,436.796 VEIL bought in launch tx, claimed pro-rata) |
| Epoch 1 open tx | `0x3579a1e37c7f21fbeb587d0a1e8c79c153070bf2cb4f039fcf82ab29aad91bbd` |
| Epoch 1 | 16 leaves, 5.0 MockUSD denomination, 1-day challenge period running until 2026-12-28 23:56:05 CST (on-chain claimStart 1798473365); as of 2026-12-27, 0/16 claimed, totalClaimed 0 MockUSD, unallocated 246.853 MockUSD (epoch budget reserved at openEpoch; claiming does not change unallocated) |
| Stealth claim | not yet — claim only after the challenge period ends 2026-12-28 23:56:05 CST (dry-run simulation reverts EpochInChallenge as expected); 0/16 claimed, not faked |
| Metadata CID | `bafkreif2frph4nrz3qedihep7q57fzqutwogivp5jigy2jo7b7ietl6hlq` (uploaded via Flap upload API) |

Historical note: v9 supersedes the earlier testnet deployments (v3/v4/v5/v6/v7/v8; v7 epoch 1 completed its first stealth claim 1/16 on 2026-12-27, tx `0xeeb9e6a35d580bbd35e043e86b5dd140188c46c143013a74001894c948f48eb2`)
after bug-hunt rounds fixed accounting-phantom quota on balance recovery,
one-time ephemeral/stealth enforcement, serialised challenge periods,
guardian operator/guardian rotation, two-step guardian rotation, cross-kind
beacon upgrade rejection, contract-wallet refund/claim redirection, and
role-collision checks, factory/launcher guardian two-step rotation with expiry, exact rolling-window cap, proof-depth binding to leafCount, guardian emergency epoch close, and upgrade/proxy-initialisation hardening (BUG-HUNT-9). Earlier addresses are historical only, not the
current deployment. v9 additionally fixes the BUG-HUNT-10 round
(weird-ERC20 balance-delta payout verification, best-effort sync on
brake paths, hub-allowance cleanup retry, recipient blacklist
completion), the official-interface round (official
`upgradeVaultImplementation` name on both factories, targetRaise
decimals 18, vaultData claimDays `select:uint16`, vaultUISchema
outputs), component binding assertions / signature-confirmation
preview / phase gating, and unifies the epoch dataHash under
`veil-datahash-v1` for demo and eligibility epochs alike. The
contracts are still self-written and not migrated onto Flap's
official base classes; no mainnet enable/eligibility is claimed.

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
- `tools/verify_datahash.py` — dependency-free recompute of an epoch's
  root and dataHash from its published leaf file (see Epoch publication
  procedure); `--self-test` checks the builder, the deploy script and
  this verifier agree, and that pre-v1 demo files do not recompute
  under the unified definition
- `ui/index.html` — zero-dependency preview UI reading live chain-97 state
- `ui/veil-vault.zip` — Flap vault-component package for v9
  (sha256 `d7c9feb759e975455133672257cf3452d64c74a253435551766771865c21180b`,
  24,349 bytes, artifactId `vaultui_veil-vault_01MAW3VV52JG7CHSMBS57Z06GS`;
  its manifest lists the v9 VaultFactory and token as proof/example
  input — see the manifest note below, that listing is not a production
  binding). The component wires real
  vault reads (epoch, denomination, claimed count, unallocated revenue,
  operator/guardian) and the stealth claim action (epochId, ephemeral,
  stealth recipient, Merkle proof, signature) through the Flap SDK
  (`sdk.readContract` / `simulateContract` / `writeContract`), with a
  filled `VaultABI.ts` and en/zh i18n. `vault:e2e` (blocking 0) and `vault:package` passed on this exact file,
  and check/verify were re-run for real via `tools/verify_vault_package.mjs`
  with nonexistent-folder/zip negative controls (2026-12-27, re-run for v9);
  preview link pending Flap team Workbench.
  The self-written `ui/index.html` / `docs/` App is the public read-only
  preview, not the claim surface.
- `vault-component/veil-vault/` — Vault UI component source
  (Component.tsx / VaultABI.ts / i18n.json / manifest.json, same files
  as inside `ui/veil-vault.zip`). Manifest note, stated plainly:
  `factoryAddress` lists the VeilVaultFactory
  `0x15A3fDbF09e05d6Ca8296D6c375a54D782b89E2b` (the factory that created
  this Vault; per the template manifest docs the Vault address is
  runtime-derived by Flap in factory mode), and `tokenAddresses` lists
  the 7777-suffix VEIL token as a proof/example token. Per the Flap
  manifest docs, `tokenAddresses` is proof input for matching/preview,
  not a production binding: it does not by itself guarantee the
  component is talking to the genuine vault/token. The v9 component
  therefore asserts the host-provided context against pinned
  `EXPECTED_CHAIN_ID` / `EXPECTED_FACTORY_ADDRESS` /
  `EXPECTED_PROOF_TOKEN_ADDRESSES` constants, shows a
  signature-confirmation preview (vault, chain, epoch, stealth,
  ephemeral, locally recomputed claimDigest) before signing, gates
  actions by epoch phase, and blocks the claim on any binding
  mismatch; a context field the host does not provide is shown as
  unverified, not verified. The Launcher component manifest likewise
  lists the VeilLauncherFactory address and its component asserts
  chainId/factory the same way; the same manifest caveat applies.
- `launcher-component/veil-launcher/` — Launcher detail component source
  (`launcher-detail/v1`, three files, manifest lists the v9
  LauncherFactory address as above)
- `ui/veil-launcher.zip` — packaged Launcher component
  (sha256 `8af8cec689407eb55b8640551f7a1b63c5b1fc9d3a8d27e52756a12a924c2d20`, 4,597 bytes)
- `docs/GUARDIAN-ROTATION.md` — guardian rotation runbook (four
  independent guardian registries; rotate factories, then existing
  launchers, then existing vaults, reading back `guardian()` on each)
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
cross-kind upgrades revert). The kind/`initialized()` checks are
mistake-proofing, not a security boundary — both values are forgeable by
a purpose-built implementation, so they stop a wrong-address paste, not a
malicious or compromised guardian. There is no on-chain timelock or
multisig requirement; the guardian key is the trust root. This is a
trust assumption, disclosed, not hidden. See
`docs/GUARDIAN-ROTATION.md`.

## Tests

Foundry, solc 0.8.26:

```bash
cd contracts
forge test
# live fork test against the real chain-97 Portal:
BSC_TESTNET_RPC_URL=<your testnet RPC> forge test --match-contract VeilFork
```

64 tests PASS, 0 failed, 0 skipped at v9 deployment time (2026-12-27):
15 unit/fuzz tests in `Veil.t.sol`, 48 attacker-perspective tests in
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

The v9 demo is self-generated: the 16 epoch leaves and the tax-generating
trades are self-traded testnet activity, not organic holders or volume.
Guardrails: operator must differ from creator and from guardian; epochs need at least 16
leaves, at most 25% of unallocated per epoch and 50% rolling 7 days, a
1-day challenge period with Guardian veto (only one epoch in challenge
at a time), denomination tiers, and a dataHash pinning the published
leaf list. Eligibility (C3) is built by `tools/build_epoch.py` as above.

## Epoch publication procedure (dataHash)

One dataHash definition for every epoch, eligibility-built or demo
(`veil-datahash-v1`): `keccak256` of the canonical JSON of
`{epochId, leafCount, leaves (sorted, `0x`-prefixed lowercase hex),
ruleVersion}` (`sort_keys`, separators `(",", ":")`, UTF-8). The demo
epoch uses ruleVersion `veil-demo-deployer-generated-v1` and is labelled
`demo: true` with `inputHash: null` in its published leaf file, because
its leaves are deployer-generated, not snapshot-qualified. Pre-v1 demo
epochs (v8 and earlier) used a different encoding and do not recompute
under this definition; they are legacy, not quietly re-labelled.

For every epoch, at or before `openEpoch`, the operator publishes the
**full** `tools/build_epoch.py` output (for a demo epoch, the full
`epoch-leaves.json` written by `contracts/script/deploy.py`): leaves,
root, leafCount, epochId, ruleVersion, snapshot block, threshold,
excluded list with reason codes, qualified-but-unsubmitted count,
inputHash and dataHash — not just the leaf hashes. During the 1-day
challenge period anyone can then recompute the root and dataHash
(`python3 tools/verify_datahash.py <published-file>`, optionally
`--expect <on-chain dataHash>`), check leafCount/denomination against
the on-chain caps, and inspect the excluded/qualified counts for
inconsistencies (for example a leafCount that cannot be reconciled
with the published snapshot parameters).

Stated limits of this procedure: dataHash pins the leaf set, epoch and
rule version only; inputHash/excluded/snapshot fields in the published
output are not pinned by dataHash, so the guardian must archive the
full published output (and its hash) at `openEpoch` time and compare
against that archive. And the published output alone cannot prove the
absence of "ghost" leaves (operator-owned ephemerals dressed as
qualified holders): that additionally requires the snapshot holder set
and ephemeral-submission receipts to be available to the guardian /
challengers during the challenge period. Guardian operating procedure:
before the challenge period ends, the guardian must recompute the
Merkle root and dataHash from the published output, reconcile the
counts above, and veto on any mismatch — merely checking that a
dataHash exists is not enough.

## Status

Hackathon testnet prototype. Not audited, not migrated onto Flap's
official base classes, no mainnet enable/eligibility obtained. Do not
use with real funds.

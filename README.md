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

## Honest economic limits

- Contributor allocation is not vesting-locked. Half the raise buys in the
  launch transaction at the opening price (449,436.796 VEIL, about 44.9% of
  supply, in the v10 demo) and contributors claim pro-rata immediately;
  nothing stops an immediate dump into the pool, and the creator may also
  contribute (there is no per-contributor cap), so a "raise" can be mostly
  the creator's own money signalling demand. Contributors cannot withdraw
  before launch, cancellation or the sale deadline, while the
  creator/guardian may cancel at any time before launch: contributors bear
  the lockup, the creator holds a free launch-or-cancel option.
- Epoch caps are percentages of the vault's current balance, not of
  organic tax revenue. Balance-delta accounting cannot tell tax from a
  direct donation or wash-trade tax, so donating/wash-trading inflates
  `unallocated` and therefore the 25% epoch / 50% rolling caps (mid-window
  donations do not raise an already-pinned rolling base; a donation
  before the first epoch of a window does). A mistaken transfer to the
  vault is likewise epoch-able revenue, not recoverable.
- Denomination must be priced against sybil cost, every epoch: one leaf
  per threshold address means splitting is profitable whenever the
  denomination exceeds the round-trip cost of holding the threshold.
  After the 30-day tax ends that cost collapses (no 10%/10% tax), so
  post-tax epochs need a higher threshold and/or lower denomination.
  The builder's shared-funder cluster rule is a heuristic that raises
  sybil cost; it does not bound sybil count.
- Liveness is trusted, not enforced: only the operator opens epochs and
  there is no distribution deadline or sunset sweep, so an inactive or
  extorting operator stalls rewards until the guardian rotates them; a
  guardian can veto every epoch or emergency-close one mid-claim
  (unclaimed rights die, reserve returns) at gas cost only, with no bond
  on either side. Denominations are floored at 0.001 quote units and
  leafCount is capped at 65,536 (split larger sets across epochs) so
  dust/fake-leaf epochs cannot cheaply occupy the challenge slot or lock
  the reserve, but a material epoch's reserve still locks until its
  deadline unless the guardian emergency-closes it.

## Live testnet deployment v10 (chain 97, 2026-12-28)

| Item | Address / tx |
|---|---|
| VeilVaultFactory | `0xb6Cdbb0952B1D9Ff1F1B630F98EB3FF7bce74665` |
| VeilLauncherFactory | `0x906F43dD410eB4337fD921aD2FC90943225B6814` |
| Launcher | `0x77cD366D0105DF383675d94924914478D4b1dae1` |
| Tax token (VEIL) | `0x1440C23549d3CA815DF3d1f4FC25F5aaae4d7777` |
| Pool | `0x018B995c55a4350Ff32aA8A413eB4450181E51e1` |
| VeilVault | `0x44DEfe1AfDa3165310865437aadC6033c6bcE273` |
| Launch tx | `0x60709f693c1c0fb96f875f691813ef159b0a00a7f6c04c20a50e47d4ee6df6ca` |
| Tax dispatch tx | `0xb896620092d36414f40d9786656d5ec72f99d749028e614adeb973428a34fa2c` (317.110 MockUSD into the vault) |
| Contributor claim tx | `0xca85a8363ce0244894335bc17862e121dfc12a3dfe6cdccb9e64cffc8ad6e73e` (449,436.796 VEIL bought in launch tx, claimed pro-rata) |
| Epoch 1 open tx | `0x9a328b0f91ff83654511aec40e2c7e7bcc16604467b4dc57d3d546dfb6112691` |
| Epoch 1 | 16 leaves, 2.0 MockUSD denomination (revenue 317.110 MockUSD does not support 5.0 under the 25% epoch cap: 16 x 5.0 = 80 > 79.277), 1-day challenge period ended 2026-12-29 01:24:47 CST (on-chain claimStart 1798478687); as of 2026-12-29, 1/16 claimed, totalClaimed 2.0 MockUSD, unallocated 285.110 MockUSD (epoch budget reserved at openEpoch; claiming does not change unallocated) |
| Stealth claim | done 2026-12-29 after the challenge period ended: tx `0x9cea24651904fbb4e28dff07cdd432c2d411d615b72e017cb94cd1e7d3e7d16b` (status 1, block 151151576, gas 258528), 2.0 MockUSD to stealth `0x7A3ada6D1792ed9b0c23AE7F891C6e3355907348`, claimedCount 0 -> 1/16, totalClaimed 2.0 MockUSD, vault MockUSD 317.110 -> 315.110, unallocated 285.110 unchanged |
| Epoch 1 root / dataHash | root `0xbaca00ac411fef9db9c5c0dae7b66bc970bc506d46cda6556dd9989a9f3c6bd9`, dataHash `0xfc9981bbb15e661c4a9014ce8d97fd1c8d853a61459db960bd22e72a4f5d7cbd`; full published leaf file `docs/epoch-1-leaves-v10.json` (published to this repo on 2026-12-28 after `openEpoch`, during the challenge period — not before it; recompute with `python3 tools/verify_datahash.py docs/epoch-1-leaves-v10.json --expect 0xfc9981bbb15e661c4a9014ce8d97fd1c8d853a61459db960bd22e72a4f5d7cbd`) |
| Metadata CID | `bafkreif2frph4nrz3qedihep7q57fzqutwogivp5jigy2jo7b7ietl6hlq` (uploaded via Flap upload API) |

Historical note: v10 supersedes the earlier testnet deployments (v3/v4/v5/v6/v7/v8/v9; v9 epoch 1 leaf file was published during its challenge period on 2026-12-28, docs/epoch-1-leaves-v9.json); v7 epoch 1 completed its first stealth claim 1/16 on 2026-12-27, tx `0xeeb9e6a35d580bbd35e043e86b5dd140188c46c143013a74001894c948f48eb2`)
after bug-hunt rounds fixed accounting-phantom quota on balance recovery,
one-time ephemeral/stealth enforcement, serialised challenge periods,
guardian operator/guardian rotation, two-step guardian rotation, cross-kind
beacon upgrade rejection, contract-wallet refund/claim redirection, and
role-collision checks, factory/launcher guardian two-step rotation with expiry, exact rolling-window cap, proof-depth binding to leafCount, guardian emergency epoch close, and upgrade/proxy-initialisation hardening (BUG-HUNT-9). Earlier addresses are historical only, not the
current deployment. v10 additionally fixes the BUG-HUNT-11 round (dust denomination floor 0.001, dust epochs do not pin the rolling-window base, MAX_LEAVES 65,536, emergencyClose gated to after the challenge period, launch saleDeadline gate, role rotation rejects used stealth/ephemeral addresses, expired pending guardian leaves the separation set). v9 fixed the BUG-HUNT-10 round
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
- `ui/veil-vault.zip` — Flap vault-component package for v10
  (sha256 `26dbb8685893721211ca3045b81472137178be810986f5597733012dc7a9c697`,
  24,372 bytes, artifactId `vaultui_veil-vault_01MAW8P3T11M7669G4Z534GS5Y`;
  its manifest lists the v10 VaultFactory and token as proof/example
  input — see the manifest note below, that listing is not a production
  binding). The component wires real
  vault reads (epoch, denomination, claimed count, unallocated revenue,
  operator/guardian) and the stealth claim action (epochId, ephemeral,
  stealth recipient, Merkle proof, signature) through the Flap SDK
  (`sdk.readContract` / `simulateContract` / `writeContract`), with a
  filled `VaultABI.ts` and en/zh i18n. `vault:e2e` (blocking 0) and `vault:package` passed on this exact file,
  and check/verify were re-run for real via `tools/verify_vault_package.mjs`
  with nonexistent-folder/zip negative controls (2026-12-28, re-run for v10);
  preview link pending Flap team Workbench.
  The self-written `ui/index.html` / `docs/` App is the public read-only
  preview, not the claim surface.
- `vault-component/veil-vault/` — Vault UI component source
  (Component.tsx / VaultABI.ts / i18n.json / manifest.json, same files
  as inside `ui/veil-vault.zip`). Manifest note, stated plainly:
  `factoryAddress` lists the VeilVaultFactory
  `0xb6Cdbb0952B1D9Ff1F1B630F98EB3FF7bce74665` (the factory that created
  this Vault; per the template manifest docs the Vault address is
  runtime-derived by Flap in factory mode), and `tokenAddresses` lists
  the 7777-suffix VEIL token as a proof/example token. Per the Flap
  manifest docs, `tokenAddresses` is proof input for matching/preview,
  not a production binding: it does not by itself guarantee the
  component is talking to the genuine vault/token. The v10 component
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
  (`launcher-detail/v1`, three files, manifest lists the v10
  LauncherFactory address as above)
- `ui/veil-launcher.zip` — packaged Launcher component
  (sha256 `f697c5bcb5fcb44ec6efc26ebcbee484a1abd11b9f48744aca36559af2b8a434`, 4,597 bytes)
- `docs/epoch-1-leaves-v10.json` — published v10 epoch-1 leaf file (16 leaf
  hashes, root, dataHash; demo-labelled, see Epoch publication procedure);
  `docs/epoch-1-leaves-v9.json` is the historical v9 file, kept for its
  challenge-period record
- `docs/GUARDIAN-ROTATION.md` — guardian rotation runbook (four
  independent guardian registries; rotate factories, then existing
  launchers, then existing vaults, reading back `guardian()` on each)
- `docs/` — `docs/index.html` is the same read-only preview App;
  `docs/preview.png` is a self-written App preview card, not a Flap
  Workbench screenshot (the earlier duplicate `official-preview.png`
  was removed to avoid implying otherwise).

Component template provenance: official
`flap-sh/flap-vault-component-template`
(https://github.com/flap-sh/flap-vault-component-template), template/runtime
version 0.1.56, runtime git head
`1665d136efe89c63c761bf6f531c8da693db17f6` (both recorded inside
`ui/veil-vault.zip` package metadata; pin that revision to reproduce the
package). Commands used:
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

76 tests PASS, 0 failed, 0 skipped at v10 deployment time (2026-12-28):
15 unit/fuzz tests in `Veil.t.sol`, 60 attacker-perspective tests in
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

Testnet only. You need a throwaway testnet wallet and Foundry build
artifacts. The script's preflight requires balance >= 20M gas at the
current gas price (floored at 0.1 gwei) plus the 0.005 tBNB salt-lock
fee, and exits before any paid transaction if short — at 1 gwei that is
about 0.025 tBNB, so fund more than the bare minimum. Note the guardian
is fixed in `script/deploy.py` to Flap's guardian address
`0x00004d58290854c5E9880F4b5B1993c6Ad8b0000`: a reproduction deployment
therefore has Flap's guardian (upgrade/veto power), not yours — edit
`GUARDIAN` before deploying if you want your own. Python dependencies
below are unpinned; no lockfile is provided.

```bash
cd contracts
forge build
pip install web3 eth-account eth-keys eth-hash eth-abi
mkdir -p secrets   # git-ignored; never commit this directory
# put your testnet-only key in secrets/testnet-wallet.txt as: Private key: 0x...
python script/mine_salt.py        # prints salt=0x...; strip the 0x below
export VEIL_SALT=<mined salt hex without 0x>   # committed default salt is consumed; script refuses to run without VEIL_SALT
export VEIL_META_CID=<real uploaded metadata CID>  # required, no default
# VEIL_OPERATOR is optional: unset, the script generates
# secrets/operator-key.json and uses it; if set, it must match that file.
python script/deploy.py
```

The script deploys both factories, creates a Launcher through the real
Portal, mints MockUSD, launches, trades to generate tax, dispatches it into
the vault, opens epoch 1. The stealth claim happens only after the 1-day challenge
period, as a separate step; the script does not fake it.

## Demo disclosure & guardrails

The v10 demo is self-generated: the 16 epoch leaves and the tax-generating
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

For every epoch, at or before `openEpoch`, the operator must publish the
(disclosed exception, v9 and v10 alike: the epoch-1 leaf file reached
this repo during — not before — the challenge period, so challengers
had a shorter window than this procedure requires)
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

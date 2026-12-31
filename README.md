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
- Not ERC-5564: there is no stealth meta-address, no ECDH derivation and
  no announcer/registry; the "stealth address" here is a fresh one-time
  recipient the claimant supplies, and the operator knows the
  ephemeral-to-holder mapping. Do not read it as a standard stealth
  address implementation.
- Claim signatures (EIP-712, domain VeilVault/1) carry no deadline or
  nonce field: they are bounded by the epoch claim window plus the
  one-time nullifier/ephemeral/stealth checks, and anyone may relay a
  valid signature inside that window (funds still land at the signed
  stealth recipient; emergency close voids outstanding signatures).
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
  end-to-end (documented limitation, covered by tests). The same applies
  to the tax token itself: if the tax token charges a transfer fee,
  contributor claims debit the launcher exactly and the contributor
  receives less; and a quote token that reverts on non-zero-to-non-zero
  `approve` needs its hub allowance at zero before launch (the launcher
  clears it after launch, retryable via `clearHubAllowance`). Rebasing quote
  tokens are likewise not supported: sync accounts by balance delta, a
  negative rebase lands in reserveShortfall, and claims are balance-gated.

What it does protect: reward amounts no longer reveal position size, and a
claim does not have to land in the wallet that earned it.

## Honest economic limits

- Contributor allocation is not vesting-locked. Half the raise buys in the
  launch transaction at the opening price (449,436.796 VEIL, about 44.9% of
  supply, in the v21 demo) and contributors claim pro-rata immediately;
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
  on either side. Deliberate deviation from the Flap checklist ("every
  permissioned function must also accept the Guardian"): `openEpoch` is
  operator-only and the Guardian cannot openEpoch; the guardian vetoes,
  emergency-closes and rotates instead, so one compromised key cannot
  both publish and approve an epoch. If the operator stalls, rewards
  wait for a guardian operator rotation. Denominations are floored at 0.001 quote units and
  leafCount is capped at 65,536 (split larger sets across epochs) so
  dust/fake-leaf epochs cannot cheaply occupy the challenge slot or lock
  the reserve, but a material epoch's reserve still locks until its
  deadline unless the guardian emergency-closes it.

## Live testnet deployment v21 (chain 97, 2026-12-30)

| Item | Address / tx |
|---|---|
| VeilVaultFactory | `0x9D09f67e70723659A02e10ce33f05f4f75DC3Ef1` |
| VeilLauncherFactory | `0x5c2AAFbb4A83B35Ad1B4B74619bAE19069dA3247` |
| Launcher | `0xBC21193aE4066968e08646e59882a5B91bA6417C` |
| Tax token (VEIL) | `0x436498A8FEA5A1723F5D950b4280909a1e2D7777` |
| Pool | `0x60b8F7B4b061f2F0C313371874CefAE5a2ceE67d` |
| VeilVault | `0x70c9A07B89B1D9C7dc589B76f311e72c4F60709a` |
| Tax dispatch / revenue | 311.740 MockUSD dispatched into the vault |
| Contributor claim | 449,436.796 VEIL bought in the launch tx, claimed pro-rata |
| Epoch 1 | 16 leaves, 2.0 MockUSD denomination (revenue 311.740 MockUSD does not support 5.0 under the 25% epoch cap: 16 x 5.0 = 80 > 77.935), 1-day challenge period until 2026-12-31 13:09:51 CST (on-chain claimStart 1798693791); as of 2026-12-31 after the challenge period, 1/16 claimed, totalClaimed 2.0 MockUSD, unallocated 279.740 MockUSD (epoch budget reserved at openEpoch; claiming does not change unallocated) |
| Stealth claim | done 2026-12-31 after claimStart: claim tx 0xeae06f17f142b04e9e382be5f741a0a3cc481329185544cb40d2c4051e94ed37 (status 1, block 151627716, gas 274995), 2.0 MockUSD to stealth 0x94a1bCc73aC180400a3246fF9A186ef7Ba3fEE66, claimedCount 0 -> 1/16, totalClaimed 2.0 MockUSD, vault MockUSD 311.740 -> 309.740, unallocated 279.740 unchanged; claim signatures are EIP-712 typed data (domain VeilVault/1, current since v12; legacy personal_sign does not verify) |
| Epoch 1 root / dataHash | root `0x2201241c4a608a37b269afd774d6460d57df800a144bf3db4cbe9b1470e6e7b1`, dataHash `0x4ba11ca390caefa9fc913b3db1fd3890e03d4727eb1d54dcec9e475a6386d4c2`; full published leaf file `docs/epoch-1-leaves-v21.json` (published to this repo on 2026-12-30 after `openEpoch`, during the challenge period — not before it; recompute with `python3 tools/verify_datahash.py docs/epoch-1-leaves-v21.json --expect-root 0x2201241c4a608a37b269afd774d6460d57df800a144bf3db4cbe9b1470e6e7b1 --expect-vault 0x70c9A07B89B1D9C7dc589B76f311e72c4F60709a --expect-chain 97`) |
| Metadata CID | `bafkreif2frph4nrz3qedihep7q57fzqutwogivp5jigy2jo7b7ietl6hlq` (uploaded via Flap upload API) |
| Operator | `0x635ecFD441Fd12c28280934A03d79a901088cAB2` (epoch operator; knows the leaf-to-holder mapping, see Honest privacy limits) |

Historical note: v21 supersedes the earlier testnet deployments (v3/v4/v5/v6/v7/v8/v9/v10/v11/v12/v13/v14/v15/v16/v17/v18/v19/v20; v9/v10/v11/v12/v13/v14/v15/v16/v17/v18/v19 epoch 1 leaf files were published during their challenge periods, docs/epoch-1-leaves-v9.json, docs/epoch-1-leaves-v10.json, docs/epoch-1-leaves-v11.json, docs/epoch-1-leaves-v12.json, docs/epoch-1-leaves-v13.json, docs/epoch-1-leaves-v14.json, docs/epoch-1-leaves-v15.json, docs/epoch-1-leaves-v16.json, docs/epoch-1-leaves-v17.json, docs/epoch-1-leaves-v18.json and docs/epoch-1-leaves-v19.json and docs/epoch-1-leaves-v20.json); v10 epoch 1 completed its first stealth claim 1/16 on 2026-12-29 after its challenge period, and v7 epoch 1 completed its first stealth claim 1/16 on 2026-12-27, tx `0xeeb9e6a35d580bbd35e043e86b5dd140188c46c143013a74001894c948f48eb2`,
after bug-hunt rounds fixed accounting-phantom quota on balance recovery,
one-time ephemeral/stealth enforcement, serialised challenge periods,
guardian operator/guardian rotation, two-step guardian rotation, cross-kind
beacon upgrade rejection, contract-wallet refund/claim redirection, and
role-collision checks, factory/launcher guardian two-step rotation with expiry, exact rolling-window cap, proof-depth binding to leafCount, guardian emergency epoch close, and upgrade/proxy-initialisation hardening (BUG-HUNT-9). Earlier addresses are historical only, not the
current deployment. v21 fixes the DEEP4 round's F1-F6 (vaultUISchema lists the 25 user/keeper-facing panel methods incl. leafOf/domainSeparator/chainNow/description/isStandardDenomination/minDenomination — pure getters/constants stay ABI reads via VaultABI because listing all 51 entry points exceeded EIP-170; openEpoch Guardian deviation and non-ERC-5564 stealth disclosed in README, schema description and component subtitle; Launcher description targetRaise scaled to 18-decimal fixed point for non-18-decimal quotes; invariant accounting-identity test + [invariant] config added; signature-deadline/fee-on-transfer/approve wording completed). v20 fixed the DEEP3 round's E1: the deploy script no longer hard-codes factory gas limits — every paid tx estimates first and sends estimate x1.2 (floored at the call-site hint, capped at 15,000,000; a reverting estimate blocks before signing/checkpoint), validated live in this deployment (vault factory estimateGas 7,112,041, limit 8,534,450, above the old 7,000,000 cap that OOG'd the first v19 attempt); DEEP3 low-severity items fixed alongside (launcher manifest declares the boughtTokens read and the component displays it, immutable-beacon wording in the VeilBeacon comment, stale claim-tool comment removed, epoch builder rejects invalid input cleanly instead of a traceback). v19 fixed the deep-hunt round's D1-D3 (BUG-HUNT-DEEP): guardian rotation at all three layers now rejects the paired beacon/launcherFactory as a rotation target (a dead proposal that could never accept), openEpoch with an oversized standard denomination reverts cleanly with EpochTooLarge instead of an arithmetic panic, and vault clone initialisation rejects taxToken equal to creator/hub/vaultFactory (atk20 tests failed 3/4 pre-fix, pass post-fix); the deploy script's factory gas limits were also raised after the first v19 attempt ran out of gas at the old 7,000,000 cap (7,112,029 needed). v18 fixed the independent re-check's C1 (BUG-HUNT-VERIFY): launcher/factory/vault creation paths now reject quoteToken equal to guardian/creator/operator/hub/either factory/either beacon/the contract itself (atk19 tests failed 4/4 pre-fix, pass post-fix), so a quote==guardian launch can no longer be created only to revert at launch and lock contributions until the sale deadline; VERIFY low-severity items fixed alongside (component input caps, launcher chainNow() expiry, App keccak padding edge, claim-pending cross-epoch record, builder/verifier bounds, zip case-duplicate/local-CRC/symlink drift checks). v17 was the final-audit (BUG-HUNT-FINAL, 16 fix groups) deployment. v16 fixed the BUG-HUNT-17 round (launcher name/symbol/meta capped at 128/64/512 bytes, `newLauncher` calldata capped at 4096 bytes and `feeConfigs` at 16 slots, so creator-controlled unbounded inputs cannot permanently bloat every reader/indexer; the BUG-HUNT-17 off-chain hardening (strict JSON loaders rejecting duplicate keys, NaN/Infinity constants and oversized/over-deep input, leaf-count bounds before Merkle recomputation, and a drift verifier rejecting duplicate/traversal/encrypted zip entries, local-vs-central name mismatches, CRC/size lies and decompression bombs) is covered by `tools/test_bug17_offchain.py` at 18/18 in this tree (re-verified 2026-12-29 final audit; an earlier sync had silently reverted the tools, since restored and strengthened), and the vault component pins `EXPECTED_VAULT_ADDRESS` so a clone vault is a binding mismatch that blocks claim/sync, with factory/token binding read on-chain from the pinned launcher, but only when `vault.launcher()` actually points at it). v15 fixed the BUG-HUNT-16 round (initialize and revenue-shortfall state is now reconstructible from event logs alone — VaultInitialized/LauncherInitialized carry the initial roles and configuration and RevenueShortfall carries the shortfall amounts; the claim tool fail-closed checks RPC head age and re-checks before broadcast, with an optional second-RPC cross-check; the vault component strips bidi/zero-width/tag/control characters from displayed token symbols and caps their length). v14 fixed the BUG-HUNT-15 round (role addresses in the precompile range <0x100, incl. BSC Jenner/Hooke 0x70-0x72, rejected at creation and rotation so a precompile guardian/operator cannot brick upgrade or epoch opening; claim-tool freshness gate covers ERC20 quote/tax dust marking and ephemeral history, fail-closed; epoch builder refuses unclaimable leaves — precompile or reserved-role ephemerals — with the reserved list pinned in its inputHash). v13 fixed the BUG-HUNT-14 round (gas-capped external reads with a returndatasize check so a gas-burning or return-bomb quote/launcher cannot brick the veto/emergency-close brakes, openEpoch or claim; deploy-script broadcast checkpoint/archive so an interrupted deployment cannot silently double-deploy or clobber the previous record; chain-time anchors — deploy swap deadline, App phase from the pinned block timestamp, and a `chainNow()` view the component gates claim phase on instead of the viewer clock). v12 fixed the BUG-HUNT-13 round (code-bearing stealth/ephemeral claim addresses rejected, beacon storage-layout fingerprint pinned on upgrade, claim signatures moved to EIP-712 typed data domain VeilVault/1 with legacy personal_sign no longer verifying; plus .gitignore privacy-file coverage and README drift/version pins). v11 fixed the BUG-HUNT-12 round (creator-buy slippage floor MIN_CREATOR_BUY 400,000 VEIL written into minOutputAmount and checked against boughtTokens after launch, vault guardian==creator separation re-checked at initialize, operator==beacon rejected, minDenomination overflow clamp for huge decimals; plus off-chain tool/UI hardening: build_epoch address normalisation, verify_datahash expectation binding, package drift comparison, claim vault pinning/locking, deploy assert removal). v10 fixed the BUG-HUNT-11 round (dust denomination floor 0.001, dust epochs do not pin the rolling-window base, MAX_LEAVES 65,536, emergencyClose gated to after the challenge period, launch saleDeadline gate, role rotation rejects used stealth/ephemeral addresses, expired pending guardian leaves the separation set). v9 fixed the BUG-HUNT-10 round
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
- `contracts/src/VeilBeacon.sol` — minimal beacon + immutable-beacon proxy (beacon address is an immutable, not an ERC-1967 slot)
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
- `ui/veil-vault.zip` — Flap vault-component package for v21
  (27,455 bytes, sha256 `523a1c893baf268a18945481c7c7abf1156de338c37763773afd89bfc8932e77`,
  artifactId vaultui_veil-vault_01MB2P01HM6XN3P09CDXMGTDJD;
  scaffold bound to the v21 factory/token, check/e2e blocking 0,
  package and verify+drift passed on this file as packaged
  2026-12-30 (source-vs-zip drift PASS, re-run it below);
  its manifest lists the v21 VaultFactory and token as proof/example
  input — see the manifest note below, that listing is not a production
  binding). The component wires real
  vault reads (epoch, denomination, claimed count, unallocated revenue,
  operator/guardian) and the stealth claim action (epochId, ephemeral,
  stealth recipient, Merkle proof, signature) through the Flap SDK
  (`sdk.readContract` / `simulateContract` / `writeContract`), with a
  filled `VaultABI.ts` and en/zh i18n. `vault:check` / `vault:e2e`
  (blocking 0) / `vault:package` and check/verify via
  `tools/verify_vault_package.mjs` (with nonexistent-folder/zip negative
  controls and a source-vs-zip drift comparison) passed on the zip as
  packaged 2026-12-30 on the v21-bound source;
  preview link pending Flap team Workbench.
  The self-written `ui/index.html` / `docs/` App is the public read-only
  preview, not the claim surface.
- `vault-component/veil-vault/` — Vault UI component source
  (Component.tsx / VaultABI.ts / i18n.json / manifest.json, same files
  as inside `ui/veil-vault.zip`). Manifest note, stated plainly:
  `factoryAddress` lists the VeilVaultFactory
  `0x9D09f67e70723659A02e10ce33f05f4f75DC3Ef1` (the factory that created
  this Vault; per the template manifest docs the Vault address is
  runtime-derived by Flap in factory mode), and `tokenAddresses` lists
  the 7777-suffix VEIL token as a proof/example token. Per the Flap
  manifest docs, `tokenAddresses` is proof input for matching/preview,
  not a production binding: it does not by itself guarantee the
  component is talking to the genuine vault/token. The v21 component
  therefore asserts the host-provided context against pinned
  `EXPECTED_VAULT_ADDRESS` / `EXPECTED_CHAIN_ID` / `EXPECTED_FACTORY_ADDRESS` /
  `EXPECTED_PROOF_TOKEN_ADDRESSES` constants, shows a
  signature-confirmation preview (vault, chain, epoch, stealth,
  ephemeral, locally recomputed claimDigest) before signing, gates
  actions by epoch phase, and blocks the claim on any binding
  mismatch (a clone vault fails the `EXPECTED_VAULT_ADDRESS` pin and
  blocks claim/sync; factory/token binding is read on-chain from the
  pinned launcher only when `vault.launcher()` points at it, the host
  string is only an unverified fallback); a context field the host does not
  provide is shown as unverified, not verified. The Launcher component manifest likewise
  lists the VeilLauncherFactory address; its component asserts only
  chainId (host props carry no factory/launcher entry to assert
  against) and labels factory/launcher UNVERIFIED; the same manifest
  caveat applies.
- `launcher-component/veil-launcher/` — Launcher detail component source
  (`launcher-detail/v1`, three files, manifest lists the v21
  LauncherFactory address as above)
- `ui/veil-launcher.zip` — packaged Launcher component
  (5,221 bytes, sha256 `0322b0480c0bfe2bc1212d678034d21ee7fa36537f0557e1e6564855fed1a981`;
  check-source/package/drift passed 2026-12-30 on the v21 factory binding)
- `docs/epoch-1-leaves-v21.json` — published v21 epoch-1 leaf file (16 leaf
  hashes, root, dataHash; demo-labelled, see Epoch publication procedure);
  `docs/epoch-1-leaves-v20.json`, `docs/epoch-1-leaves-v19.json`, `docs/epoch-1-leaves-v18.json`, `docs/epoch-1-leaves-v17.json`, `docs/epoch-1-leaves-v16.json`, `docs/epoch-1-leaves-v15.json`, `docs/epoch-1-leaves-v14.json`, `docs/epoch-1-leaves-v13.json`, `docs/epoch-1-leaves-v12.json`, `docs/epoch-1-leaves-v11.json`, `docs/epoch-1-leaves-v10.json` and `docs/epoch-1-leaves-v9.json` are the
  historical v20/v19/v18/v17/v16/v15/v14/v13/v12/v11/v10/v9 files, kept for their challenge-period records
- `docs/GUARDIAN-ROTATION.md` — guardian rotation runbook (four
  independent guardian registries; rotate factories, then existing
  launchers, then existing vaults, reading back `guardian()` on each)
- `docs/` — `docs/index.html` is the same read-only preview App;
  `docs/preview.png` is a self-written App preview card, not a Flap
  Workbench screenshot (the earlier duplicate `official-preview.png`
  was removed to avoid implying otherwise); redrawn 2026-12-31 at
  1/16 claimed with the full stealth claim tx
  `0xeae06f17f142b04e9e382be5f741a0a3cc481329185544cb40d2c4051e94ed37`.

Standalone zip/source drift check (no template checkout needed; the
`--zip-prefix` is required or every entry reports missing):

```bash
# v21 package hashes (vault / launcher) as packaged 2026-12-30; drift PASS.
node tools/verify_vault_package.mjs --drift-only --zip ui/veil-vault.zip \
  --compare-source vault-component/veil-vault \
  --zip-prefix src/vaults/veil-vault/ \
  --expect-sha256 523a1c893baf268a18945481c7c7abf1156de338c37763773afd89bfc8932e77
node tools/verify_vault_package.mjs --drift-only --zip ui/veil-launcher.zip \
  --compare-source launcher-component/veil-launcher \
  --expect-sha256 0322b0480c0bfe2bc1212d678034d21ee7fa36537f0557e1e6564855fed1a981
```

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
`upgradeLauncherImplementation`; the beacon address is an immutable in
each proxy, not an ERC-1967 beacon slot, so ERC-1967 slot-based tooling
does not identify these proxies; each beacon pins its implementation kind,
cross-kind upgrades revert). The kind/`initialized()` checks are
mistake-proofing, not a security boundary — both values are forgeable by
a purpose-built implementation, so they stop a wrong-address paste, not a
malicious or compromised guardian. There is no on-chain timelock or
multisig requirement; the guardian key is the trust root. This is a
trust assumption, disclosed, not hidden. See
`docs/GUARDIAN-ROTATION.md`.

## Tests

Foundry 1.5.1-stable (the version used for the v21 runs; other forge
versions may differ in gas/fuzz behaviour), solc 0.8.26 pinned in
`contracts/foundry.toml` together with evm_version cancun, optimizer
200 runs, via_ir and a pinned fuzz seed:

```bash
cd contracts
forge test
# Without the two env vars below the live fork test SKIPS (it does not
# pass): a plain run is 131 PASS + 1 SKIP. For the live fork
# test against the real chain-97 Portal, mine a fresh single-use salt
# first (python script/mine_salt.py; needs eth-hash, see Reproduce) and
# pass BOTH variables (salt hex with or without 0x):
BSC_TESTNET_RPC_URL=<your testnet RPC> VEIL_FORK_SALT_HEX=<freshly mined salt> forge test --match-contract VeilFork
```

132 tests PASS, 0 failed, 0 skipped at v21 deployment time (2026-12-30):
15 unit/fuzz tests in `Veil.t.sol`, 113 attacker-perspective tests in
`VeilAttack.t.sol`, 2 v21 tests + 1 invariant accounting-identity test
(64 runs x 32 depth) in `VeilV21.t.sol`, and 1 live Portal fork test in `VeilFork.t.sol`
(fork run with a freshly mined salt via `VEIL_FORK_SALT_HEX`), plus
`tools/test_bug17_offchain.py` for the off-chain BUG-HUNT-17 fixes
(18/18 in this tree), `tools/test_bug_final_a_offchain.py` (49/49) for
the final-audit round, and `tools/test_bug15_offchain.py` /
`tools/test_bug16_offchain.py` (28/28) for the earlier rounds.
Offline checks that need no forge, network or template checkout
(run from the repo root; the drift commands are in Repository layout
above, drift PASS on the v21 packages):

```bash
python3 tools/verify_datahash.py docs/epoch-1-leaves-v21.json \
  --expect-root 0x2201241c4a608a37b269afd774d6460d57df800a144bf3db4cbe9b1470e6e7b1 \
  --expect-vault 0x70c9A07B89B1D9C7dc589B76f311e72c4F60709a --expect-chain 97
python3 tools/verify_datahash.py --self-test
python3 tools/test_bug15_offchain.py
python3 tools/test_bug16_offchain.py
python3 tools/test_bug17_offchain.py   # 18/18
python3 tools/test_bug_final_a_offchain.py   # 49/49
python3 tools/test_deploy_interrupt.py
```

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
below are pinned to the tested versions; no lockfile is provided.

```bash
cd contracts
forge build
pip install web3==8.0.0 eth-account==0.14.0 eth-keys==0.8.0 eth-hash==0.8.0 eth-abi==6.0.0
# (versions used on the deployment machine, Python 3.14.3; earlier text
# said unpinned -- these pins are the tested set, not a claim that other
# versions break)
mkdir -p secrets   # git-ignored; never commit this directory
# put your testnet-only key in secrets/testnet-wallet.txt as: Private key: 0x...
python script/mine_salt.py        # prints salt=0x...; strip the 0x below
export VEIL_SALT=<mined salt hex without 0x>   # committed default salt is consumed; script refuses to run without VEIL_SALT
export VEIL_META_CID=<real uploaded metadata CID>  # required, no default;
# obtaining one needs Flap's metadata upload (not in this repo) — do not
# reuse the v21 demo CID above for your own token's metadata
# Optional: VEIL_RPC=<chain-97 RPC> overrides the default public RPC.
# Note the script strips http_proxy/https_proxy env vars (direct
# connection only), so it will not work through a proxy-only network.
# VEIL_OPERATOR is optional: unset, the script generates
# secrets/operator-key.json and uses it; if set, it must match that file.
python script/deploy.py
```

The script deploys both factories, creates a Launcher through the real
Portal, mints MockUSD, launches, trades to generate tax, dispatches it into
the vault, opens epoch 1. The epoch denomination is auto-picked as the
largest standard tier (5.0 down to 0.001 MockUSD, {1,2,5}x10^k) that fits the
25% epoch cap at the revenue actually generated, so a reproduction may
open at a different denomination than the v21 demo's 2.0. It writes
`contracts/epoch-leaves.json` and `contracts/deploy-output.json`, and
keeps the operator/ephemeral keys under `contracts/secrets/` (back that
directory up; losing it loses the claim). Because the script opens the
epoch in the same run, it cannot publish the leaf file at or before
`openEpoch` as the Epoch publication procedure below requires: publish
`epoch-leaves.json` immediately after the run, during the challenge
period, and disclose that timing (as v9/v10/v11/v12/v13/v14/v15/v16/v17/v18/v19/v20/v21 did), or split the run
manually if you need pre-open publication. The stealth claim happens
only after the 1-day challenge period, as a separate step; the script
does not fake it:

```bash
cd contracts
python script/claim_epoch.py --dry-run   # simulates; reverts EpochInChallenge during the challenge period
python script/claim_epoch.py             # after claimStart; needs deploy-output.json + secrets/ + forge artifacts
```

## Demo disclosure & guardrails

The v21 demo is self-generated: the 16 epoch leaves and the tax-generating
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
(disclosed exception, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20 and v21 alike: the epoch-1 leaf file reached
this repo during — not before — the challenge period, so challengers
had a shorter window than this procedure requires)
**full** `tools/build_epoch.py` output: leaves, root, leafCount,
epochId, ruleVersion, snapshot block, threshold, excluded list with
reason codes, qualified-but-unsubmitted count, inputHash, dataHash and the
`reservedAddresses` list (operator/guardian/launcher/token/quote/
factories/beacons; the builder rejects ephemerals in that list or in
the precompile range, since such leaves could never claim) —
not just the leaf hashes. Demo-epoch exception, stated plainly: the
`epoch-leaves.json` written by `contracts/script/deploy.py` (the v9/v10/v11/v12/v13/v14/v15/v16/v17/v18/v19/v20/v21
published files) carries only chainId, vault, epochId, leafCount,
leaves, root, ruleVersion, `demo: true`, `inputHash: null`, dataHash and
a note — there is no snapshot block, threshold, excluded list or
qualified count, because demo leaves are deployer-generated, not
snapshot-qualified. Do not read a demo leaf file as eligibility
evidence. During the 1-day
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

v20 (BUG-HUNT-DEEP3 E1 estimateGas root fix + low-severity items, deployed 2026-12-30) removes hard-coded deploy gas limits (estimate x1.2, live-validated above the old 7,000,000 cap) and declares the launcher boughtTokens read. v19 (BUG-HUNT-DEEP D1-D3 fix, deployed 2026-12-30) rejects paired-beacon/launcherFactory guardian-rotation targets at all three layers, reverts cleanly on oversized epoch denominations, and rejects taxToken equal to creator/hub/vaultFactory at vault clone initialisation; it keeps the v18 VERIFY C1 fix (quoteToken equal to any role/system address rejected at launcher/factory/vault creation) and the v17 final-audit fixes on top of v16 (BUG-HUNT-17), which caps launcher name/symbol/meta
at 128/64/512 bytes, `newLauncher` calldata at 4096 bytes and
`feeConfigs` at 16 slots; routes every JSON entry point through a
strict loader (duplicate keys, NaN/Infinity constants and
oversized/over-deep input rejected, leaf-count bounds checked before
Merkle recomputation); hardens the package drift verifier against
duplicate/traversal/encrypted zip entries, local-vs-central name
mismatches, CRC/size lies and decompression bombs (18/18 in this tree); and pins
`EXPECTED_VAULT_ADDRESS` in the vault component so a clone vault is a
binding mismatch blocking claim/sync, with factory/token binding
read on-chain from the pinned launcher when `vault.launcher()`
points at it.
It keeps the v15 BUG-HUNT-16 fixes (initialize/revenue-shortfall state
reconstructible from event logs alone, claim-tool RPC head-age gate,
token-symbol character stripping in the component) and the v14
BUG-HUNT-15 fixes: v14 rejects role addresses in
the precompile range (<0x100, incl. BSC Jenner/Hooke 0x70-0x72) at
creation and rotation, so a precompile guardian/operator cannot
permanently brick beacon upgrade or epoch opening; extends the
claim tool's freshness gate to ERC20 quote/tax dust marking and
ephemeral history (fail-closed); and makes the epoch builder refuse
unclaimable leaves (precompile or reserved-role ephemerals, reserved
list pinned in inputHash). It keeps the BUG-HUNT-14 fixes (gas-capped
external reads, deploy broadcast checkpoint/archive, chain-time
anchors) and EIP-712 claim signatures (domain VeilVault/1, since
v12; legacy personal_sign signatures from v11 and earlier do not
verify).

## Release gate (local, not yet pushed)

Before pushing or handing the packages over, reconcile every hand-synced
copy against the physical artifacts — hand-sync missed at least one copy
in almost every round, so this is a gate, not a suggestion:

```bash
python3 tools/gate.py            # addresses/counts/zip hashes vs README live table + artifacts
python3 tools/gate.py --canary   # plant 3 error classes in a temp copy; all must go red
```

The gate checks material numbers/addresses/zip hash+size/claimed count,
component `EXPECTED_*` constants and manifests against the current
deployment, App copy identity, and (in the project tree) source hashes
across local / repo-public / optional PC trees plus previous-version
address residue. Any new material or component copy must be registered
in `tools/gate.py` in the same change — an unregistered copy is next
round's stale copy.

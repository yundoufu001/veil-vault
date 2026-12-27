# Guardian rotation runbook

VeilVault is a testnet prototype (BNB Smart Chain testnet, chain 97). This
runbook describes how to rotate the guardian key. It exists because the
guardian is **not** a single registry: rotating one contract does not
rotate the others, and a missed registry leaves the old key in power
there. Read the whole page before sending any rotation transaction.

## The four guardian registries

| # | Registry | What its guardian can do | Where new instances get their guardian |
|---|---|---|---|
| 1 | `VeilVaultFactory.guardian` | `upgradeVaultImplementation` (upgrade every vault proxy via the vault beacon), propose/accept/cancel its own rotation | Each new `VeilVault` is initialised with the factory's guardian **at creation time** |
| 2 | `VeilLauncherFactory.guardian` | `upgradeVaultImplementation` (official interface name; `upgradeLauncherImplementation` is kept as an alias) — upgrade every launcher proxy via the launcher beacon, propose/accept/cancel its own rotation | Each new `VeilLauncher` is initialised with the factory's guardian **at creation time** |
| 3 | Each existing `VeilLauncher.guardian` | `cancel()` a pre-launch raise (full refunds), propose/accept/cancel its own rotation | Snapshot at launcher creation; does not follow later factory rotations |
| 4 | Each existing `VeilVault.guardian` | `vetoEpoch`, `emergencyCloseEpoch`, `rotateOperator`, propose/accept/cancel its own rotation | Snapshot at vault creation; does not follow later factory rotations |

Notes:

- The beacons (`VeilBeacon`) are not a fifth registry: a beacon's owner is
  its factory, and the factory guardian acts through it. There is no
  separate beacon guardian to rotate.
- Existing launchers/vaults never pick up a factory rotation on their
  own. A fleet that was created under guardian A and later had its
  factories rotated to guardian B is in a mixed state until every
  existing launcher and vault is rotated individually. Mixed state is
  exactly how rotations get mis-recorded, so the inventory below is
  mandatory, not bookkeeping decoration.
- Enumerate existing instances from chain events, not from memory:
  `VeilLauncherCreated` logs from the launcher factory and
  `VeilVaultCreated` logs from the vault factory, from each factory's
  deployment block to the current head. Cross-check the count against
  any local deployment records; investigate any difference before
  rotating.

## Rotation order

Rotate in this order, completing and verifying each step before the next:

1. **Both factories first** (`VeilVaultFactory`, then
   `VeilLauncherFactory`, or vice versa — but both before anything
   else). Reason: any launcher/vault created during the rotation then
   starts life under the new guardian instead of being born under the
   old key and needing its own rotation afterwards.
2. **Every existing launcher**, one by one.
3. **Every existing vault**, one by one.

If new launches cannot be paused during the rotation, re-run the event
enumeration after step 3 and rotate anything created in the meantime;
repeat until a full enumeration shows no instance still on the old key.

## Per-contract procedure (all four registry types)

Every registry uses the same two-step pattern with a 7-day expiry:
`rotateGuardian(newGuardian)` (current guardian proposes),
`acceptGuardian()` (pending guardian accepts),
`cancelGuardianRotation()` (current guardian revokes a pending proposal).

For each contract, in order:

1. Read and record `guardian()`, `pendingGuardian()` and
   `pendingGuardianExpiry()` before touching anything. If a pending
   proposal already exists, decide explicitly whether it is yours:
   an unexpected pending guardian means someone with the current key
   already proposed a rotation — stop and investigate before
   overwriting it.
2. Check the new guardian address against that contract's separation
   rules before proposing (a rejected proposal wastes a transaction;
   a wrong-but-accepted address is worse). In particular the new
   guardian must not be the zero address, the current guardian, the
   hub/Portal, either factory, the beacon, or — per contract — the
   creator, operator, launcher, tax token or quote token. The exact
   blacklist differs slightly per contract; read its `rotateGuardian`
   before sending.
3. Current guardian sends `rotateGuardian(newGuardian)`.
4. Read back `pendingGuardian() == newGuardian` and
   `pendingGuardianExpiry()` ≈ now + 7 days. Do not rely on the
   transaction receipt alone.
5. New guardian sends `acceptGuardian()` from the new address itself.
   This proves the new key is alive and controlled before the old key
   gives up power. If the new guardian is a multisig, the accept call
   must be executed by the multisig contract address.
6. Read back all three values: `guardian() == newGuardian`,
   `pendingGuardian() == address(0)`, `pendingGuardianExpiry() == 0`.
   Record the contract address, old guardian, new guardian, and both
   transaction hashes in the rotation log (template below). A contract
   is not "rotated" until this read-back is recorded.
7. Only then move to the next contract.

### Pending proposals: expiry and cancellation

- A proposal expires 7 days after it is made. `acceptGuardian()` after
  expiry reverts; the current guardian must re-propose (a fresh
  `rotateGuardian` call overwrites the pending address and resets the
  expiry) or cancel.
- `cancelGuardianRotation()` by the current guardian clears the pending
  address and expiry immediately. Cancel any proposal you did not
  intend, and cancel stale proposals at the end of a rotation so no
  live pending guardian is left behind.
- Until `acceptGuardian()` lands, the **old** guardian retains full
  power and the pending guardian has none. A proposed-but-unaccepted
  rotation changes nothing about who can veto, cancel or upgrade.
- If the current guardian key is compromised, the attacker can also
  propose/cancel rotations and race the legitimate accept. Rotating
  under active compromise is a race, not a procedure: prioritise the
  factories (upgrade power over every proxy) and treat any registry
  the attacker reaches first as still compromised.
- If the current guardian key is lost, there is no recovery path in
  these contracts: no admin override, no factory-side reset of an
  existing instance's guardian. That registry keeps the lost address
  as guardian permanently. This is a known limitation of the current
  design, disclosed here rather than worked around.

## What a missed rotation leaves behind

- **Missed vault factory**: old key can still upgrade the vault
  implementation for every vault proxy — the highest-impact miss.
- **Missed launcher factory**: old key can still upgrade the launcher
  implementation for every launcher proxy.
- **Missed vault**: old key can still veto/emergency-close epochs and
  rotate that vault's operator.
- **Missed launcher**: old key can still cancel that launcher's raise
  before launch.
- **Factories rotated, instances missed** (the easy mistake): new
  launches are safe, existing instances are not, and the fleet looks
  rotated in any check that only reads the factories. Final
  verification must read `guardian()` on **every** enumerated instance,
  not a sample.

## Multisig and upgrade-power recommendations

- The guardian should be a multisig (for example a Safe) with a
  threshold of at least 2-of-3, not a single EOA. Nothing in the
  contracts enforces this; it is an operational requirement this
  runbook imposes. Test that the multisig can execute `acceptGuardian`
  on a throwaway registry before proposing it anywhere real.
- Keep guardian, operator and creator as three separate parties. The
  contracts enforce several of these separations at creation/rotation
  time; do not defeat them by putting two roles behind one multisig
  with the same signer set.
- There is no on-chain timelock or announcement delay on upgrades:
  a guardian transaction can replace an implementation immediately.
  Impose a procedural delay (public announcement, waiting period,
  independent review of the new implementation bytecode and storage
  layout) before any `upgradeVaultImplementation` call (either factory;
  the launcher factory's `upgradeLauncherImplementation` alias included).
- The beacon's `veilKind()` and `initialized()` checks are
  **mistake-proofing, not a security boundary**: both values are
  forgeable by a purpose-built implementation contract, and a fake
  implementation returning the correct kind and `initialized() == true`
  passes the beacon checks (verified in audit scratch tests,
  2026-12-27). They stop an operator pasting the wrong contract
  address; they do not stop a malicious or compromised guardian.
  The real boundary is the guardian key itself — which is why the
  multisig and procedural-delay requirements above exist.
- Rotation does not authenticate instances. Anyone can deploy a
  look-alike beacon proxy with the same code and their own
  operator/guardian; only the factory addresses (and instances
  enumerated from factory events) identify the real fleet. Verify
  factory addresses out-of-band before trusting any launcher/vault
  address presented by a UI or a third party.

## Rotation log template

One row per contract; the rotation is complete only when every
enumerated contract has a row with a verified read-back.

| Contract | Type | Old guardian | New guardian | Propose tx | Accept tx | `guardian()` read-back | `pendingGuardian()` read-back |
|---|---|---|---|---|---|---|---|
| `0x…` | vault factory / launcher factory / launcher / vault | `0x…` | `0x…` | `0x…` | `0x…` | `0x…` (= new) | `0x000…0` |

Final check before declaring completion: re-enumerate launchers/vaults
from factory events, read `guardian()` on both factories and every
instance, and confirm every value equals the new guardian and every
`pendingGuardian()` is zero.

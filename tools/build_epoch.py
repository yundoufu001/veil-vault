#!/usr/bin/env python3
"""VeilVault epoch eligibility builder (C3).

Rule v1 (README): retrospective snapshot / TWAB-qualified address = 1 leaf,
participation reward not pro-rata dividend, denomination independent of
holding size. Shared-funder fresh clusters are excluded by the published
standard below; excluded holders may appeal during the on-chain challenge
period. Ephemeral keys are one-epoch-only.

Sybil economics (BUG-HUNT-11A, operator policy, not enforced here): one
leaf per address at a uniform denomination means a whale can split into
N threshold-sized addresses for N leaves. That is only unprofitable if
denomination < per-address round-trip cost of acquiring and holding the
threshold for the TWAB window (buy+sell tax while the 10%/10% tax runs,
AMM fee/slippage, capital lockup, price risk, claim gas x2). Two traps:
(1) after the 30-day tax ends the round-trip cost collapses to AMM
fee/slippage only, so post-tax epochs need a higher threshold and/or a
lower denomination than tax-period epochs, or sybils funded from the
earlier tax take the pool; (2) the >=3 shared-funder rule is a heuristic
(2 per funder, aged wallets, exchange-funded wallets all bypass it), so
it raises sybil cost, it does not bound sybil count. Price the
denomination against the sybil cost at snapshot time, every epoch.

Input JSON:
{
  "chainId": 97, "vault": "0x...", "epochId": 1,
  "snapshotBlock": 123, "threshold": "1000000000000000000",
  "ruleVersion": "veil-eligibility-v1",
  "holders": [{"address": "0x...", "twab": "123", "funder": "0x...", "fresh": true}],
  "ephemerals": [{"holder": "0x...", "ephemeral": "0x..."}]
}
Output JSON: sorted leaf hashes, root, leafCount, excluded (ephemeral hash +
reason code; a hash of the public holder address would be dictionary-
reversible over the known holder set, the one-time ephemeral is not),
and dataHash under the single unified definition below (the same function
contracts/script/deploy.py uses for its demo epoch; there is no second
demo-only definition). Anyone with the same input recomputes the same
root and dataHash regardless of input ordering. Duplicate
ephemeral/holder, duplicate snapshot rows, zero addresses and
ephemeral == holder (claim calldata would name the holder) = hard error.
Requires eth_hash (PC) or pysha3; falls back to a clear error, never SHA3.
"""
import json
import os
import sys


def keccak(data: bytes) -> bytes:
    try:
        from eth_hash.auto import keccak as _k
        return _k(data)
    except ImportError:
        pass
    try:
        import sha3
        return sha3.keccak_256(data).digest()
    except ImportError:
        sys.exit("BLOCKED: need eth_hash or pysha3 for Keccak-256 (not NIST SHA3)")


def addr_bytes(a: str) -> bytes:
    a = a.lower().removeprefix("0x")
    if len(a) != 40:
        raise ValueError(f"bad address {a}")
    return bytes.fromhex(a)


def leaf(chain_id: int, vault: str, epoch_id: int, ephemeral: str) -> bytes:
    enc = (
        chain_id.to_bytes(32, "big")
        + bytes(12) + addr_bytes(vault)
        + epoch_id.to_bytes(32, "big")
        + bytes(12) + addr_bytes(ephemeral)
    )
    return keccak(enc)


def pair(a: bytes, b: bytes) -> bytes:
    return keccak(a + b) if a < b else keccak(b + a)


def merkle_root(leaves):
    level = sorted(leaves)
    if not level:
        raise ValueError("no leaves")
    while len(level) > 1:
        if len(level) % 2:
            level.append(level[-1])
        level = [pair(level[i], level[i + 1]) for i in range(0, len(level), 2)]
    return level[0]


ZERO = "0x" + "00" * 20

# Unified dataHash definition (veil-datahash-v1, 2026-12-27). This is the
# ONLY dataHash definition for both eligibility epochs (this builder) and
# the deploy.py demo epoch. Pre-v9 demo epochs (e.g. v8) used a different
# encoding (keccak of the sorted leaf-hex JSON list, hex without 0x); those
# files are legacy and must not be presented as recomputing under v1.
#   dataHash = keccak256(canonical JSON of
#     {"epochId": int, "leafCount": int,
#      "leaves": ["0x<64 lowercase hex>", ...] sorted ascending,
#      "ruleVersion": str})
# Canonical JSON = json.dumps(obj, sort_keys=True, separators=(",", ":"),
# ensure_ascii=False).encode("utf-8"). Leaves already bind chainId, vault
# and epochId via leafOf, so they are not repeated in the payload.
# Scope limit, stated plainly: dataHash pins the leaf set, epoch and rule
# version only. inputHash / excluded / snapshotBlock in the published
# full output are NOT pinned by dataHash; the guardian must archive the
# full published output (and its hash) at openEpoch time -- see README
# "Epoch publication procedure".
DATA_HASH_DEFINITION = (
    "veil-datahash-v1: keccak256(canonical JSON "
    "{epochId,leafCount,leaves(sorted,0x-lowercase),ruleVersion}; "
    "sort_keys, separators=(',',':'), utf-8)"
)


def _normalise_leaf(x) -> str:
    if isinstance(x, (bytes, bytearray)):
        if len(x) != 32:
            raise ValueError(f"leaf must be 32 bytes, got {len(x)}")
        return "0x" + bytes(x).hex()
    s = str(x).lower()
    if s.startswith("0x"):
        s = s[2:]
    if len(s) != 64:
        raise ValueError(f"leaf hex must be 64 chars, got {len(s)}")
    bytes.fromhex(s)  # validate hex
    return "0x" + s


def compute_data_hash(epoch_id, leaves, rule_version) -> bytes:
    """Unified veil-datahash-v1. leaves: iterable of 32-byte values or
    64-char hex strings (0x optional); order does not matter."""
    if isinstance(epoch_id, bool) or int(epoch_id) <= 0:
        raise ValueError("epochId must be a positive integer")
    if not isinstance(rule_version, str) or not rule_version:
        raise ValueError("ruleVersion must be a non-empty string")
    normalised = sorted(_normalise_leaf(x) for x in leaves)
    if not normalised:
        raise ValueError("no leaves")
    if len(set(normalised)) != len(normalised):
        raise ValueError("duplicate leaves")
    payload = {
        "epochId": int(epoch_id),
        "leafCount": len(normalised),
        "leaves": normalised,
        "ruleVersion": rule_version,
    }
    canonical = json.dumps(
        payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False
    ).encode("utf-8")
    return keccak(canonical)


def build(inp: dict) -> dict:
    threshold = int(inp["threshold"])
    if threshold <= 0:
        raise ValueError("threshold must be positive")
    if int(inp["chainId"]) <= 0 or int(inp["epochId"]) <= 0:
        raise ValueError("chainId/epochId must be positive")
    if inp["vault"].lower() == ZERO:
        raise ValueError("vault is the zero address")
    addr_bytes(inp["vault"])  # validate hex/length early
    holders = {}
    for h in inp["holders"]:
        a = h["address"].lower()
        addr_bytes(a)
        if a == ZERO:
            raise ValueError("zero holder address in snapshot")
        if a in holders:
            raise ValueError(f"duplicate snapshot row for holder {a}")
        if isinstance(h["twab"], bool) or int(h["twab"]) < 0:
            raise ValueError(f"bad twab for holder {a}")
        if h.get("funder"):
            addr_bytes(h["funder"])  # BUG-HUNT-7: unvalidated funder strings
        holders[a] = h
    # Shared-funder fresh cluster exclusion (published standard v1):
    # >=3 fresh addresses sharing one funder are all excluded.
    funder_groups = {}
    for h in inp["holders"]:
        if "fresh" in h and not isinstance(h["fresh"], bool):
            raise ValueError("fresh must be a boolean, not a truthy string")
        if h.get("fresh") and h.get("funder") and h["funder"].lower() != ZERO:
            funder_groups.setdefault(h["funder"].lower(), []).append(h["address"].lower())
    clustered = {a for group in funder_groups.values() if len(group) >= 3 for a in group}

    excluded = []
    seen_ephemeral = set()
    seen_holder = set()
    leaves = []
    for e in inp["ephemerals"]:
        holder = e["holder"].lower()
        ephemeral = e["ephemeral"].lower()
        if ephemeral in seen_ephemeral:
            raise ValueError(f"duplicate ephemeral {ephemeral}")
        if holder in seen_holder:
            raise ValueError(f"duplicate holder {holder} (1 leaf per holder)")
        addr_bytes(ephemeral)
        addr_bytes(holder)
        if ephemeral == ZERO or holder == ZERO:
            raise ValueError("zero ephemeral/holder address (claim would revert)")
        if ephemeral == holder:
            raise ValueError("ephemeral == holder: claim calldata would name the holder")
        seen_ephemeral.add(ephemeral)
        seen_holder.add(holder)
        h = holders.get(holder)
        reason = None
        if h is None:
            reason = "NOT_IN_SNAPSHOT"
        elif int(h["twab"]) < threshold:
            reason = "BELOW_THRESHOLD"
        elif holder in clustered:
            reason = "SHARED_FUNDER_FRESH_CLUSTER"
        if reason:
            excluded.append({
                "ephemeralHash": "0x" + keccak(addr_bytes(ephemeral)).hex(),
                "reason": reason,
            })
            continue
        leaves.append(leaf(inp["chainId"], inp["vault"], inp["epochId"], ephemeral))
    if len(leaves) < 16:
        raise ValueError(f"leafCount {len(leaves)} < MIN_LEAVES 16: do not open epoch, accumulate set")
    leaves_sorted = sorted(leaves)
    excluded.sort(key=lambda x: (x["ephemeralHash"], x["reason"]))
    # Completeness: qualified holders who never submitted an ephemeral are
    # counted (not silently omitted); inputHash pins the full snapshot input
    # so the operator cannot quietly edit twab/funder after publishing.
    submitted = {e["holder"].lower() for e in inp["ephemerals"]}
    qualified_no_ephemeral = sum(
        1 for a, h in holders.items()
        if int(h["twab"]) >= threshold and a not in clustered and a not in submitted)
    # BUG-HUNT-7: canonicalise every field (funder case, twab int-vs-string,
    # fresh default) or the same snapshot hashes differently per encoder.
    def canon_holder(h):
        return {"address": h["address"].lower(), "twab": str(int(h["twab"])),
                "funder": (h.get("funder") or ZERO).lower(),
                "fresh": bool(h.get("fresh", False))}
    # BUG-HUNT-10: inputHash must pin the full context, else the same hash
    # can be replayed across vault/epoch/threshold/rule/snapshot.
    input_canonical = json.dumps(
        {"chainId": int(inp["chainId"]), "vault": inp["vault"].lower(),
         "epochId": int(inp["epochId"]), "threshold": str(threshold),
         "ruleVersion": inp["ruleVersion"], "snapshotBlock": inp["snapshotBlock"],
         "holders": sorted((canon_holder(h) for h in inp["holders"]),
            key=lambda h: h["address"]),
         "ephemerals": sorted(
            ({**e, "holder": e["holder"].lower(), "ephemeral": e["ephemeral"].lower()}
             for e in inp["ephemerals"]), key=lambda e: e["holder"])},
        sort_keys=True, separators=(",", ":")).encode()
    out = {
        "ruleVersion": inp["ruleVersion"],
        "snapshotBlock": inp["snapshotBlock"],
        "threshold": str(threshold),
        "chainId": int(inp["chainId"]),
        "vault": inp["vault"].lower(),
        "epochId": int(inp["epochId"]),
        "inputHash": "0x" + keccak(input_canonical).hex(),
        "qualifiedNoEphemeral": qualified_no_ephemeral,
        "leafCount": len(leaves_sorted),
        "leaves": ["0x" + x.hex() for x in leaves_sorted],
        "root": "0x" + merkle_root(leaves_sorted).hex(),
        "excluded": excluded,
        "dataHashDefinition": DATA_HASH_DEFINITION,
    }
    out["dataHash"] = "0x" + compute_data_hash(
        out["epochId"], leaves_sorted, out["ruleVersion"]).hex()
    return out


def proof_for(leaves_sorted, leaf_hash):
    """Merkle proof matching the contract verifier (duplicate-last odd)."""
    level = list(leaves_sorted)
    idx = level.index(leaf_hash)
    proof = []
    while len(level) > 1:
        if len(level) % 2:
            level = level + [level[-1]]
        proof.append("0x" + level[idx ^ 1].hex())
        level = [pair(level[i], level[i + 1]) for i in range(0, len(level), 2)]
        idx //= 2
    return proof


if __name__ == "__main__":
    inp = json.load(open(sys.argv[1]))
    out = build(inp)
    print(json.dumps(out, indent=2))
    if len(sys.argv) > 2:  # private per-holder proof packages, never publish
        leaves_sorted = [bytes.fromhex(x[2:]) for x in out["leaves"]]
        packages = {}
        for e in inp["ephemerals"]:
            lh = leaf(inp["chainId"], inp["vault"], inp["epochId"], e["ephemeral"])
            if lh in leaves_sorted:
                packages[e["holder"].lower()] = {
                    "ephemeral": e["ephemeral"].lower(),
                    "proof": proof_for(leaves_sorted, lh),
                }
        # Holder->ephemeral mapping is the privacy-critical secret: 0600.
        fd = os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(packages, f, indent=2)

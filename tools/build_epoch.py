#!/usr/bin/env python3
"""VeilVault epoch eligibility builder (C3).

Rule v1 (README): retrospective snapshot / TWAB-qualified address = 1 leaf,
participation reward not pro-rata dividend, denomination independent of
holding size. Shared-funder fresh clusters are excluded by the published
standard below; excluded holders may appeal during the on-chain challenge
period. Ephemeral keys are one-epoch-only.

Input JSON:
{
  "chainId": 97, "vault": "0x...", "epochId": 1,
  "snapshotBlock": 123, "threshold": "1000000000000000000",
  "ruleVersion": "veil-eligibility-v1",
  "holders": [{"address": "0x...", "twab": "123", "funder": "0x...", "fresh": true}],
  "ephemerals": [{"holder": "0x...", "ephemeral": "0x..."}]
}
Output JSON: sorted leaf hashes, root, leafCount, excluded (address hash +
reason code), dataHash pinning this exact output. Anyone with the same
input recomputes the same root. Duplicate ephemeral/holder = hard error.
Requires eth_hash (PC) or pysha3; falls back to a clear error, never SHA3.
"""
import json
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


def build(inp: dict) -> dict:
    threshold = int(inp["threshold"])
    holders = {h["address"].lower(): h for h in inp["holders"]}
    # Shared-funder fresh cluster exclusion (published standard v1):
    # >=3 fresh addresses sharing one funder are all excluded.
    funder_groups = {}
    for h in inp["holders"]:
        if h.get("fresh") and h.get("funder"):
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
                "addressHash": "0x" + keccak(addr_bytes(holder)).hex(),
                "reason": reason,
            })
            continue
        leaves.append(leaf(inp["chainId"], inp["vault"], inp["epochId"], ephemeral))
    if len(leaves) < 16:
        raise ValueError(f"leafCount {len(leaves)} < MIN_LEAVES 16: do not open epoch, accumulate set")
    leaves_sorted = sorted(leaves)
    out = {
        "ruleVersion": inp["ruleVersion"],
        "snapshotBlock": inp["snapshotBlock"],
        "threshold": inp["threshold"],
        "chainId": inp["chainId"],
        "vault": inp["vault"],
        "epochId": inp["epochId"],
        "leafCount": len(leaves_sorted),
        "leaves": ["0x" + x.hex() for x in leaves_sorted],
        "root": "0x" + merkle_root(leaves_sorted).hex(),
        "excluded": excluded,
    }
    canonical = json.dumps(out, sort_keys=True, separators=(",", ":")).encode()
    out["dataHash"] = "0x" + keccak(canonical).hex()
    return out


if __name__ == "__main__":
    inp = json.load(open(sys.argv[1]))
    print(json.dumps(build(inp), indent=2))

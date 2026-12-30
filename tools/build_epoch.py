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
BUG-HUNT-15C: unclaimable leaves are hard errors too -- an ephemeral in
the precompile range (<0x100, no key can sign) or listed in the optional
"reservedAddresses" input (operator/guardian/launcher/token/quote/
factories/beacons; claim() reverts StealthNotFresh for role ephemerals)
previously counted toward leafCount/the anonymity set while being unable
to ever claim, padding the set and locking its budget share. The
reserved list is published in the output and pinned by inputHash; the
operator must populate it from the live deployment every epoch.
Addresses are normalised to 0x-lowercase before every comparison
(BUG-HUNT-12B: a bare 40-hex form previously bypassed duplicate-holder,
zero-address, ephemeral==holder and shared-funder checks). leafCount
must be within the contract bounds [16, 65536].
Requires eth_hash (PC) or pysha3; falls back to a clear error, never SHA3.
"""
import json
import os
import re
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


_ADDR_HEX = re.compile(r"[0-9a-f]{40}")
_LEAF_HEX = re.compile(r"[0-9a-f]{64}")


def addr_bytes(a: str) -> bytes:
    # FINAL-A: bytes.fromhex tolerates embedded whitespace, so a
    # 40-char string with spaces decoded to a <20-byte "address" that
    # normalised differently from every other parser. Exact hex only.
    if not isinstance(a, str):
        raise ValueError(f"address must be a string, got {type(a).__name__}")
    a = a.strip().lower().removeprefix("0x")
    if not _ADDR_HEX.fullmatch(a):
        raise ValueError(f"bad address {a!r}")
    return bytes.fromhex(a)


def leaf(chain_id: int, vault: str, epoch_id: int, ephemeral: str) -> bytes:
    # VERIFY low (v18): clean ValueError, not a to_bytes traceback.
    for _v, _n in ((chain_id, "chainId"), (epoch_id, "epochId")):
        if isinstance(_v, bool) or not isinstance(_v, int) or not (0 < _v < 2 ** 256):
            raise ValueError(f"{_n} must be an integer in (0, 2**256)")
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
MIN_LEAVES = 16
MAX_LEAVES = 65536  # VeilVault.MAX_LEAVES (BUG-HUNT-11A); builder must not
# publish an epoch the contract will reject at openEpoch.


def norm_addr(a) -> str:
    """Canonical 0x-lowercase address; rejects non-strings and bad hex."""
    if not isinstance(a, str):
        raise ValueError(f"address must be a string, got {type(a).__name__}")
    return "0x" + addr_bytes(a.strip()).hex()


def strict_int(v, name: str) -> int:
    """JSON int only: bool/float/str are encoder bugs, never truncated."""
    if isinstance(v, bool) or not isinstance(v, int):
        raise ValueError(f"{name} must be a JSON integer, got {v!r}")
    return v


def strict_amount(v, name: str) -> int:
    """Wei amount: JSON int or decimal string; float/bool/hex rejected
    (float silently loses precision above 2^53)."""
    if isinstance(v, bool):
        raise ValueError(f"{name} must be an integer amount, got {v!r}")
    if isinstance(v, int):
        return v
    # FINAL-A: str.isdigit() accepts non-ASCII digits (Arabic-Indic
    # parse via int(), superscripts crash it). ASCII decimal only.
    if isinstance(v, str) and re.fullmatch(r"[0-9]+", v):
        return int(v)
    raise ValueError(f"{name} must be an integer or decimal string, got {v!r}")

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
    if not isinstance(x, str):  # FINAL-A: no int-as-decimal-hex coercion
        raise ValueError(f"leaf must be a hex string, got {type(x).__name__}")
    s = x.strip().lower().removeprefix("0x")
    if not _LEAF_HEX.fullmatch(s):  # fromhex whitespace tolerance rejected
        raise ValueError("leaf hex must be exactly 64 hex chars")
    return "0x" + s


def compute_data_hash(epoch_id, leaves, rule_version) -> bytes:
    """Unified veil-datahash-v1. leaves: iterable of 32-byte values or
    64-char hex strings (0x optional); order does not matter."""
    if isinstance(epoch_id, bool) or not isinstance(epoch_id, int) or epoch_id <= 0:
        raise ValueError("epochId must be a positive integer")
    if not isinstance(rule_version, str) or not rule_version or len(rule_version) > 128:
        raise ValueError("ruleVersion must be a non-empty string (<=128 chars)")
    normalised = sorted(_normalise_leaf(x) for x in leaves)
    if not normalised:
        raise ValueError("no leaves")
    if len(set(normalised)) != len(normalised):
        raise ValueError("duplicate leaves")
    payload = {
        "epochId": epoch_id,
        "leafCount": len(normalised),
        "leaves": normalised,
        "ruleVersion": rule_version,
    }
    canonical = json.dumps(
        payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False
    ).encode("utf-8")
    return keccak(canonical)


def build(inp: dict) -> dict:
    if not isinstance(inp, dict):
        raise ValueError("input must be a JSON object")
    for key in ("chainId", "vault", "epochId", "snapshotBlock", "threshold",
                "ruleVersion", "holders", "ephemerals"):
        if key not in inp:
            raise ValueError(f"missing input field {key}")
    chain_id = strict_int(inp["chainId"], "chainId")
    epoch_id = strict_int(inp["epochId"], "epochId")
    snapshot_block = strict_int(inp["snapshotBlock"], "snapshotBlock")
    if chain_id <= 0 or epoch_id <= 0 or chain_id >= 2 ** 256 or epoch_id >= 2 ** 256:
        raise ValueError("chainId/epochId must be positive and < 2**256")
    if snapshot_block < 0:
        raise ValueError("snapshotBlock must be >= 0")
    if not isinstance(inp["ruleVersion"], str) or not inp["ruleVersion"] or len(inp["ruleVersion"]) > 128:
        raise ValueError("ruleVersion must be a non-empty string (<=128 chars)")
    threshold = strict_amount(inp["threshold"], "threshold")
    if threshold <= 0:
        raise ValueError("threshold must be positive")
    vault = norm_addr(inp["vault"])
    if vault == ZERO:
        raise ValueError("vault is the zero address")
    if not isinstance(inp["holders"], list) or not isinstance(inp["ephemerals"], list):
        raise ValueError("holders/ephemerals must be arrays")
    holders = {}
    for h in inp["holders"]:
        if not isinstance(h, dict) or "address" not in h or "twab" not in h:
            raise ValueError(f"bad holder row {h!r}")
        a = norm_addr(h["address"])
        if a == ZERO:
            raise ValueError("zero holder address in snapshot")
        if a in holders:
            raise ValueError(f"duplicate snapshot row for holder {a}")
        twab = strict_amount(h["twab"], f"twab for holder {a}")
        if twab < 0:
            raise ValueError(f"bad twab for holder {a}")
        funder = norm_addr(h["funder"]) if h.get("funder") else ZERO
        if "fresh" in h and not isinstance(h["fresh"], bool):
            raise ValueError("fresh must be a boolean, not a truthy string")
        holders[a] = {"address": a, "twab": twab, "funder": funder,
                      "fresh": bool(h.get("fresh", False))}
    # Shared-funder fresh cluster exclusion (published standard v1):
    # >=3 fresh addresses sharing one funder are all excluded.
    funder_groups = {}
    for h in holders.values():
        if h["fresh"] and h["funder"] != ZERO:
            funder_groups.setdefault(h["funder"], []).append(h["address"])
    clustered = {a for group in funder_groups.values() if len(group) >= 3 for a in group}

    reserved_raw = inp.get("reservedAddresses", [])
    if not isinstance(reserved_raw, list):
        raise ValueError("reservedAddresses must be an array")
    reserved = sorted({norm_addr(a) for a in reserved_raw})
    if vault in reserved:
        pass  # vault is already rejected as ephemeral below; listing it is fine
    known_addresses = set(holders) | {h["funder"] for h in holders.values()}
    excluded = []
    seen_ephemeral = set()
    seen_holder = set()
    leaves = []
    ephemerals_norm = []
    for e in inp["ephemerals"]:
        if not isinstance(e, dict) or "holder" not in e or "ephemeral" not in e:
            raise ValueError(f"bad ephemeral row {e!r}")
        holder = norm_addr(e["holder"])
        ephemeral = norm_addr(e["ephemeral"])
        if ephemeral in seen_ephemeral:
            raise ValueError(f"duplicate ephemeral {ephemeral}")
        if holder in seen_holder:
            raise ValueError(f"duplicate holder {holder} (1 leaf per holder)")
        if ephemeral == ZERO or holder == ZERO:
            raise ValueError("zero ephemeral/holder address (claim would revert)")
        if ephemeral == holder:
            raise ValueError("ephemeral == holder: claim calldata would name the holder")
        if ephemeral == vault:
            raise ValueError("ephemeral == vault address (no key can sign for it)")
        if int(ephemeral, 16) < 0x100:
            raise ValueError(
                f"ephemeral {ephemeral} is in the precompile range (<0x100): "
                "no key can sign for it, the leaf could never claim "
                "(unclaimable-leaf padding)")
        if ephemeral in known_addresses:
            # FINAL-A: an ephemeral equal to a known holder/funder
            # address is claimable only by that known party and names
            # them in claim calldata -- anonymity-set padding + link.
            raise ValueError(
                f"ephemeral {ephemeral} is a snapshot holder/funder address: "
                "the leaf is claimable only by a known party (padding/link)")
        if ephemeral in reserved:
            raise ValueError(
                f"ephemeral {ephemeral} is a reserved role address: claim() "
                "reverts for role ephemerals, the leaf could never claim "
                "(unclaimable-leaf padding)")
        seen_ephemeral.add(ephemeral)
        seen_holder.add(holder)
        ephemerals_norm.append({"holder": holder, "ephemeral": ephemeral})
        h = holders.get(holder)
        reason = None
        if h is None:
            reason = "NOT_IN_SNAPSHOT"
        elif h["twab"] < threshold:
            reason = "BELOW_THRESHOLD"
        elif holder in clustered:
            reason = "SHARED_FUNDER_FRESH_CLUSTER"
        if reason:
            excluded.append({
                "ephemeralHash": "0x" + keccak(addr_bytes(ephemeral)).hex(),
                "reason": reason,
            })
            continue
        leaves.append(leaf(chain_id, vault, epoch_id, ephemeral))
    if len(leaves) < MIN_LEAVES:
        raise ValueError(f"leafCount {len(leaves)} < MIN_LEAVES {MIN_LEAVES}: do not open epoch, accumulate set")
    if len(leaves) > MAX_LEAVES:
        raise ValueError(f"leafCount {len(leaves)} > MAX_LEAVES {MAX_LEAVES}: contract rejects at openEpoch, split into multiple epochs")
    leaves_sorted = sorted(leaves)
    excluded.sort(key=lambda x: (x["ephemeralHash"], x["reason"]))
    # Completeness: qualified holders who never submitted an ephemeral are
    # counted (not silently omitted); inputHash pins the full snapshot input
    # so the operator cannot quietly edit twab/funder after publishing.
    submitted = {e["holder"] for e in ephemerals_norm}
    qualified_no_ephemeral = sum(
        1 for a, h in holders.items()
        if h["twab"] >= threshold and a not in clustered and a not in submitted)
    # Canonicalise every field (address form/case, twab int-vs-string,
    # fresh default, extra row keys dropped) or the same snapshot hashes
    # differently per encoder (BUG-HUNT-7/12B).
    input_canonical = json.dumps(
        {"chainId": chain_id, "vault": vault,
         "epochId": epoch_id, "threshold": str(threshold),
         "ruleVersion": inp["ruleVersion"], "snapshotBlock": snapshot_block,
         "holders": sorted(
            ({"address": h["address"], "twab": str(h["twab"]),
              "funder": h["funder"], "fresh": h["fresh"]}
             for h in holders.values()),
            key=lambda h: h["address"]),
         "ephemerals": sorted(ephemerals_norm, key=lambda e: e["holder"]),
         "reservedAddresses": reserved},
        sort_keys=True, separators=(",", ":")).encode()
    out = {
        "ruleVersion": inp["ruleVersion"],
        "snapshotBlock": snapshot_block,
        "threshold": str(threshold),
        "chainId": chain_id,
        "vault": vault,
        "epochId": epoch_id,
        "inputHash": "0x" + keccak(input_canonical).hex(),
        "qualifiedNoEphemeral": qualified_no_ephemeral,
        "leafCount": len(leaves_sorted),
        "leaves": ["0x" + x.hex() for x in leaves_sorted],
        "root": "0x" + merkle_root(leaves_sorted).hex(),
        "excluded": excluded,
        "reservedAddresses": reserved,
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


def _strict_object(pairs):
    """BUG-HUNT-17B/FINAL-A: duplicate JSON keys are a parser
    differential; the builder input must not carry two meanings for
    threshold/holders/ephemerals."""
    obj = {}
    for k, v in pairs:
        if k in obj:
            raise ValueError(f"duplicate JSON key {k!r}")
        obj[k] = v
    return obj


def load_json_strict(path, max_bytes=64 * 1024 * 1024):
    if os.path.getsize(path) > max_bytes:
        raise ValueError(f"file exceeds {max_bytes} bytes: {path}")
    with open(path, encoding="utf-8") as f:
        doc = json.load(
            f, object_pairs_hook=_strict_object,
            parse_constant=lambda name: (_ for _ in ()).throw(
                ValueError(f"non-JSON constant {name}")))
    stack = [(doc, 0)]
    while stack:
        cur, depth = stack.pop()
        if depth > 100:
            raise ValueError("JSON nesting deeper than 100")
        if isinstance(cur, dict):
            stack.extend((v, depth + 1) for v in cur.values())
        elif isinstance(cur, list):
            stack.extend((v, depth + 1) for v in cur)
    return doc


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit("usage: build_epoch.py input.json [private-proof-packages.json]")
    try:
        inp = load_json_strict(sys.argv[1])
    except (OSError, ValueError, RecursionError) as exc:
        sys.exit(f"BLOCKED: cannot parse builder input: {exc}")
    if len(sys.argv) > 2 and os.path.abspath(sys.argv[2]) == os.path.abspath(sys.argv[1]):
        sys.exit("BLOCKED: proof-packages output must not overwrite the builder input")
    try:
        out = build(inp)
    except (ValueError, KeyError, TypeError, RecursionError) as exc:
        sys.exit(f"BLOCKED: invalid builder input: {exc}")
    if len(sys.argv) > 2:  # private per-holder proof packages, never publish
        leaves_sorted = [bytes.fromhex(x[2:]) for x in out["leaves"]]
        packages = {}
        for e in inp["ephemerals"]:
            holder = norm_addr(e["holder"])
            ephemeral = norm_addr(e["ephemeral"])
            lh = leaf(out["chainId"], out["vault"], out["epochId"], ephemeral)
            if lh in leaves_sorted:
                packages[holder] = {
                    "ephemeral": ephemeral,
                    "proof": proof_for(leaves_sorted, lh),
                }
        # Holder->ephemeral mapping is the privacy-critical secret: write
        # atomically at 0600 (BUG-HUNT-12B: O_TRUNC on a pre-existing 0644
        # file kept it world-readable, and a crash truncated the old file).
        import tempfile
        dest = os.path.abspath(sys.argv[2])
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(dest), prefix=".proof-pkg-")
        try:
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(packages, f, indent=2)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, dest)
        except BaseException:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise
    print(json.dumps(out, indent=2))

#!/usr/bin/env python3
"""Recompute a VeilVault epoch dataHash (veil-datahash-v1) from a published
epoch-leaves / build_epoch output file. No dependencies: Keccak-256 is
implemented below (verified against the empty-string vector), so a third
party can check an epoch during the challenge period without installing
eth_hash. This is Keccak-256, not NIST SHA3-256.

Unified definition (the only one since 2026-12-27, used by both
tools/build_epoch.py and contracts/script/deploy.py):
  dataHash = keccak256(canonical JSON of
    {"epochId": int, "leafCount": int,
     "leaves": ["0x<64 lowercase hex>", ...] sorted ascending,
     "ruleVersion": str})
  canonical JSON = json.dumps(obj, sort_keys=True, separators=(",", ":"),
                              ensure_ascii=False).encode("utf-8")

Legacy files (pre-v9 demo epochs, e.g. v8 epoch-leaves-v8.json) have no
ruleVersion and used keccak of the sorted leaf-hex JSON list with hex
*without* 0x. This script reports those as LEGACY, shows the old-definition
recompute for transparency, and does NOT claim they verify under v1.

Usage:
  python3 tools/verify_datahash.py epoch-leaves.json [--expect 0x...]
      [--expect-root 0x...] [--expect-vault 0x...] [--expect-chain 97]
  python3 tools/verify_datahash.py --self-test [--legacy-file epoch-leaves-v8.json]

Exit codes: 0 = v1 recompute matches; 1 = mismatch / bad file;
2 = legacy pre-v1 file (old definition shown, v1 not applicable).
"""
import argparse
import ast
import importlib.util
import json
import os
import sys

# --- Keccak-256 (Keccak-f1600, rate 1088, suffix 01; not NIST SHA3) ---
_RC = [0x0000000000000001, 0x0000000000008082, 0x800000000000808A,
       0x8000000080008000, 0x000000000000808B, 0x0000000080000001,
       0x8000000080008081, 0x8000000000008009, 0x000000000000008A,
       0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
       0x000000008000808B, 0x800000000000008B, 0x8000000000008089,
       0x8000000000008003, 0x8000000000008002, 0x8000000000000080,
       0x000000000000800A, 0x800000008000000A, 0x8000000080008081,
       0x8000000000008080, 0x0000000080000001, 0x8000000080008008]
_ROT = [[0, 36, 3, 41, 18], [1, 44, 10, 45, 2], [62, 6, 43, 15, 61],
        [28, 55, 25, 21, 56], [27, 20, 39, 8, 14]]
_M = (1 << 64) - 1


def _rol(x, n):
    return ((x << n) | (x >> (64 - n))) & _M if n else x


def keccak(data=b""):
    a = [0] * 25
    rate = 136
    # pad10*1 (BUG-HUNT-FINAL-A): when exactly one byte remains in the
    # final block (len % 136 == 135) the pad is the single byte 0x81.
    # The previous append-0x01-then-zeros-to-rate-1 loop spilled into a
    # second block there, so ~1/136 of canonical-JSON lengths hashed
    # differently from eth_hash (builder/deploy) and a valid epoch file
    # false-MISMATCHed during the challenge period.
    padded = bytearray(data)
    q = rate - (len(data) % rate)  # 1..136 pad bytes
    if q == 1:
        padded.append(0x81)
    else:
        padded.append(0x01)
        padded.extend(b"\x00" * (q - 2))
        padded.append(0x80)
    for off in range(0, len(padded), rate):
        blk = padded[off:off + rate]
        for i in range(rate // 8):
            a[i] ^= int.from_bytes(blk[i * 8:i * 8 + 8], "little")
        for rc in _RC:
            c = [a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20]
                 for x in range(5)]
            d = [c[(x - 1) % 5] ^ _rol(c[(x + 1) % 5], 1) for x in range(5)]
            for x in range(5):
                for y in range(5):
                    a[x + 5 * y] ^= d[x]
            b = [0] * 25
            for x in range(5):
                for y in range(5):
                    b[y + 5 * ((2 * x + 3 * y) % 5)] = _rol(a[x + 5 * y], _ROT[x][y])
            for x in range(5):
                for y in range(5):
                    a[x + 5 * y] = b[x + 5 * y] ^ (
                        (~b[(x + 1) % 5 + 5 * y]) & b[(x + 2) % 5 + 5 * y]) & _M
            a[0] ^= rc
    return b"".join(a[i].to_bytes(8, "little") for i in range(4))


# Explicit check, not assert: python -O strips asserts (BUG-HUNT-10/12B).
if keccak(b"").hex() != \
        "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470":
    sys.exit("BLOCKED: keccak self-check failed")


import re as _re

_LEAF_HEX = _re.compile(r"[0-9a-f]{64}")


def _strict_object(pairs):
    """BUG-HUNT-17B/FINAL-A: duplicate JSON keys are a parser
    differential (Python last-wins, other parsers first-wins/reject);
    a leaf file must not carry two meanings for epochId/leaves/root."""
    obj = {}
    for k, v in pairs:
        if k in obj:
            raise ValueError(f"duplicate JSON key {k!r}")
        obj[k] = v
    return obj


def _check_depth(obj, max_depth=100):
    stack = [(obj, 0)]
    while stack:
        cur, depth = stack.pop()
        if depth > max_depth:
            raise ValueError(f"JSON nesting deeper than {max_depth}")
        if isinstance(cur, dict):
            stack.extend((v, depth + 1) for v in cur.values())
        elif isinstance(cur, list):
            stack.extend((v, depth + 1) for v in cur)
    return obj


def load_json_strict(path, max_bytes=16 * 1024 * 1024):
    """Strict JSON: duplicate keys, NaN/Infinity, deep nesting and
    oversized files are clean rejections (17B). 65536 leaves encode to
    ~4.6MB, so 16MB is generous for any openable epoch."""
    if os.path.getsize(path) > max_bytes:
        raise ValueError(f"file exceeds {max_bytes} bytes: {path}")
    with open(path, encoding="utf-8") as f:
        return _check_depth(json.load(
            f, object_pairs_hook=_strict_object,
            parse_constant=lambda name: (_ for _ in ()).throw(
                ValueError(f"non-JSON constant {name}"))))


def normalise_leaf(x):
    if isinstance(x, (bytes, bytearray)):
        if len(x) != 32:
            raise ValueError(f"leaf must be 32 bytes, got {len(x)}")
        return "0x" + bytes(x).hex()
    # FINAL-A: no str(x) coercion (an int leaf became decimal-as-hex)
    # and no bytes.fromhex whitespace tolerance (a 64-char string with
    # spaces decoded to <32 bytes and still "recomputed").
    if not isinstance(x, str):
        raise ValueError(f"leaf must be a hex string, got {type(x).__name__}")
    s = x.strip().lower()
    if s.startswith("0x"):
        s = s[2:]
    if not _LEAF_HEX.fullmatch(s):
        raise ValueError("leaf hex must be exactly 64 hex chars")
    return "0x" + s


def compute_data_hash(epoch_id, leaves, rule_version):
    """veil-datahash-v1, independent reimplementation for verification."""
    if isinstance(epoch_id, bool) or not isinstance(epoch_id, int) or epoch_id <= 0:
        raise ValueError("epochId must be a positive integer")
    if not isinstance(rule_version, str) or not rule_version or len(rule_version) > 128:
        raise ValueError("ruleVersion must be a non-empty string (<=128 chars)")
    normalised = sorted(normalise_leaf(x) for x in leaves)
    if not normalised:
        raise ValueError("no leaves")
    if len(set(normalised)) != len(normalised):
        raise ValueError("duplicate leaves")
    payload = {"epochId": int(epoch_id), "leafCount": len(normalised),
               "leaves": normalised, "ruleVersion": rule_version}
    canonical = json.dumps(payload, sort_keys=True, separators=(",", ":"),
                           ensure_ascii=False).encode("utf-8")
    return keccak(canonical)


def legacy_data_hash(leaves):
    """Pre-v1 demo definition (v8 and earlier): keccak of the compact JSON
    list of sorted leaf hex strings WITHOUT 0x. For identification only."""
    hexes = sorted(normalise_leaf(x)[2:] for x in leaves)
    return keccak(json.dumps(hexes, separators=(",", ":")).encode())


def merkle_root(leaves):
    level = sorted(bytes.fromhex(normalise_leaf(x)[2:]) for x in leaves)
    if not level:
        raise ValueError("no leaves")
    while len(level) > 1:
        if len(level) % 2:
            level.append(level[-1])
        level = [keccak(a + b) if a < b else keccak(b + a)
                 for a, b in zip(level[::2], level[1::2])]
    return level[0]


def verify_file(path, expect=None, expect_root=None, expect_vault=None,
                expect_chain=None):
    try:
        doc = load_json_strict(path)
    except (OSError, ValueError, RecursionError) as exc:
        print(f"MISMATCH cannot read {path}: {exc}")
        return 1
    if not isinstance(doc, dict) or not isinstance(doc.get("leaves"), list):
        print("MISMATCH file is not an epoch-leaves object with a leaves array")
        return 1
    leaves = doc["leaves"]
    # FINAL-A (17B claimed, not landed): the [16, 65536] bound must be
    # checked BEFORE normalise/Merkle -- the pure-Python recompute over
    # an unbounded leaf list hangs the guardian inside the challenge
    # window. Legacy files get the same bound (they were 16 leaves).
    if not (16 <= len(leaves) <= 65536):
        print(f"MISMATCH leafCount {len(leaves)} outside contract bounds "
              "[16, 65536]; this cannot be an opened epoch")
        return 1
    # Dual-key files (deploy.py writes camelCase + legacy snake_case)
    # must agree; silently preferring one is a parser differential.
    if "dataHash" in doc and "data_hash" in doc and \
            str(doc["dataHash"]).lower() != str(doc["data_hash"]).lower():
        print("MISMATCH dataHash and data_hash disagree")
        return 1
    if "epochId" in doc and "epoch_id" in doc and doc["epochId"] != doc["epoch_id"]:
        print("MISMATCH epochId and epoch_id disagree")
        return 1
    file_hash = doc.get("dataHash") or doc.get("data_hash") or ""
    if not isinstance(file_hash, str):
        print("MISMATCH dataHash field is not a string")
        return 1
    file_hash = file_hash.strip().lower()
    epoch_id = doc.get("epochId", doc.get("epoch_id"))
    rule_version = doc.get("ruleVersion")
    print(f"file={path} epochId={epoch_id} leaves={len(leaves)} "
          f"ruleVersion={rule_version!r} demo={doc.get('demo')} "
          f"chainId={doc.get('chainId')} vault={doc.get('vault')}")
    # BUG-HUNT-12B: root/dataHash recompute alone does NOT bind this file
    # to a vault/chain (leaves bind them, but a self-consistent file for a
    # different vault recomputes cleanly). Say so, and check expectations
    # when the guardian supplies them from chain.
    if expect_vault is None and expect_chain is None and expect_root is None:
        print("WARNING: vault/chain not checked -- a self-consistent file "
              "for a DIFFERENT vault also passes this recompute. Compare "
              "root+dataHash against the on-chain epoch (or pass "
              "--expect-root/--expect-vault/--expect-chain).")
    if expect_vault is not None:
        got = str(doc.get("vault") or "").lower()
        print(f"vault expected={expect_vault.lower()} file={got} "
              f"match={got == expect_vault.lower()}")
        if got != expect_vault.lower():
            return 1
    if expect_chain is not None:
        print(f"chainId expected={expect_chain} file={doc.get('chainId')} "
              f"match={doc.get('chainId') == expect_chain}")
        if doc.get("chainId") != expect_chain:
            return 1
    if "leafCount" in doc and (isinstance(doc["leafCount"], bool)
                               or doc["leafCount"] != len(leaves)):
        print(f"MISMATCH leafCount field {doc['leafCount']!r} != {len(leaves)} leaves")
        return 1
    try:
        normalised = [normalise_leaf(x) for x in leaves]
    except (ValueError, TypeError) as exc:
        print(f"MISMATCH bad leaf: {exc}")
        return 1
    if len(set(normalised)) != len(normalised):
        print("MISMATCH duplicate leaves")
        return 1
    root = "0x" + merkle_root(leaves).hex() if leaves else None
    if doc.get("root") is not None:
        if not isinstance(doc["root"], str):
            print("MISMATCH root field is not a string")
            return 1
        print(f"root recomputed={root} file={doc['root'].lower()} "
              f"match={root == doc['root'].lower()}")
        if root != doc["root"].lower():
            return 1
    if expect_root:
        print(f"root expected (on-chain)={expect_root.lower()} "
              f"match={root == expect_root.lower()}")
        if root != expect_root.lower():
            return 1
    if not rule_version:
        old = "0x" + legacy_data_hash(leaves).hex()
        print("LEGACY pre-v1 file: no ruleVersion, so veil-datahash-v1 "
              "does not apply and this file must not be presented as "
              "verifying under the unified definition.")
        print(f"legacy-definition recompute={old} file={file_hash} "
              f"match={old == file_hash}")
        return 2
    if isinstance(epoch_id, bool) or not isinstance(epoch_id, int):
        print(f"MISMATCH epochId must be a JSON integer, got {epoch_id!r}")
        return 1
    try:
        recomputed = "0x" + compute_data_hash(epoch_id, leaves, rule_version).hex()
    except (ValueError, TypeError) as exc:
        print(f"MISMATCH {exc}")
        return 1
    print(f"dataHash recomputed (veil-datahash-v1)={recomputed}")
    print(f"dataHash in file                      ={file_hash}")
    ok = recomputed == file_hash
    print(f"match={ok}")
    if expect:
        print(f"expected (e.g. on-chain)={expect.lower()} "
              f"match={recomputed == expect.lower()}")
        ok = ok and recomputed == expect.lower()
    return 0 if ok else 1


def _load_build_epoch():
    here = os.path.dirname(os.path.abspath(__file__))
    path = os.path.join(here, "build_epoch.py")
    spec = importlib.util.spec_from_file_location("veil_build_epoch", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    try:
        from eth_hash.auto import keccak as _k  # noqa: F401
    except ImportError:
        module.keccak = keccak  # pure-python fallback for this check only
    return module


def _load_deploy_fallback():
    """Extract deploy.py's fallback function by AST (importing deploy.py
    would pull web3/eth_account and run deployment setup)."""
    here = os.path.dirname(os.path.abspath(__file__))
    # Repo layout: tools/../contracts/script/deploy.py.
    # PC deploy layout: veil/tools/../script/deploy.py.
    candidates = [os.path.join(here, "..", "contracts", "script", "deploy.py"),
                  os.path.join(here, "..", "script", "deploy.py")]
    path = next((c for c in candidates if os.path.isfile(c)), candidates[0])
    tree = ast.parse(open(path, encoding="utf-8").read())
    fn = None
    definition = None
    for node in tree.body:
        if isinstance(node, ast.FunctionDef) and \
                node.name == "_compute_data_hash_fallback":
            fn = node
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and \
                getattr(node.targets[0], "id", None) == "DATA_HASH_DEFINITION":
            definition = ast.literal_eval(node.value)
    if fn is None:
        raise AssertionError("deploy.py _compute_data_hash_fallback not found")
    namespace = {"json": json, "keccak": keccak}
    exec(compile(ast.Module(body=[fn], type_ignores=[]), path, "exec"), namespace)
    return namespace["_compute_data_hash_fallback"], definition


def self_test(legacy_file=None):
    checks = []

    def check(name, cond):
        checks.append((name, bool(cond)))
        print(f"{'PASS' if cond else 'FAIL'} {name}")

    build_epoch = _load_build_epoch()
    deploy_fallback, deploy_definition = _load_deploy_fallback()
    check("DATA_HASH_DEFINITION identical in build_epoch.py and deploy.py",
          build_epoch.DATA_HASH_DEFINITION == deploy_definition)

    # v9-format sample: 16 demo leaves, as deploy.py will publish them.
    leaves = [keccak(b"veil-v9-sample-leaf-%d" % i) for i in range(16)]
    demo_rule = "veil-demo-deployer-generated-v1"
    h_verify = compute_data_hash(1, leaves, demo_rule)
    h_build = build_epoch.compute_data_hash(1, leaves, demo_rule)
    h_deploy = deploy_fallback(1, leaves, demo_rule)
    print(f"sample dataHash=0x{h_verify.hex()}")
    check("build_epoch == deploy fallback == verify recompute (demo sample)",
          h_verify == h_build == h_deploy)
    check("leaf order does not matter",
          compute_data_hash(1, list(reversed(leaves)), demo_rule) == h_verify)
    check("hex-string leaves (0x / bare / upper) equal byte leaves",
          compute_data_hash(1, ["0x" + x.hex().upper() for x in leaves],
                            demo_rule) == h_verify
          and compute_data_hash(1, [x.hex() for x in leaves], demo_rule) == h_verify)
    check("epochId / ruleVersion / one leaf tamper all change dataHash",
          compute_data_hash(2, leaves, demo_rule) != h_verify
          and compute_data_hash(1, leaves, "veil-eligibility-v1") != h_verify
          and compute_data_hash(1, leaves[:-1] + [keccak(b"other")],
                                demo_rule) != h_verify)
    try:
        compute_data_hash(1, leaves + [leaves[0]], demo_rule)
        check("duplicate leaves rejected", False)
    except ValueError:
        check("duplicate leaves rejected", True)

    # Full build_epoch.build() output recomputes from its published fields.
    def addr(tag):
        return "0x" + keccak(tag)[:20].hex()
    holders = [{"address": addr(b"holder-%d" % i), "twab": "2000",
                "funder": addr(b"funder-%d" % i), "fresh": False}
               for i in range(20)]
    ephemerals = [{"holder": h["address"],
                   "ephemeral": addr(b"eph-%d" % i)}
                  for i, h in enumerate(holders)]
    inp = {"chainId": 97, "vault": addr(b"vault"), "epochId": 3,
           "snapshotBlock": 12345, "threshold": "1000",
           "ruleVersion": "veil-eligibility-v1",
           "holders": holders, "ephemerals": ephemerals}
    out = build_epoch.build(inp)
    shuffled = dict(inp, holders=list(reversed(holders)),
                    ephemerals=list(reversed(ephemerals)))
    out2 = build_epoch.build(shuffled)
    check("build_epoch.build leafCount=20, shuffled input same root+dataHash",
          out["leafCount"] == 20 and out["root"] == out2["root"]
          and out["dataHash"] == out2["dataHash"])
    check("build output dataHash recomputes from {epochId,leafCount,leaves,ruleVersion}",
          "0x" + compute_data_hash(out["epochId"], out["leaves"],
                                   out["ruleVersion"]).hex() == out["dataHash"])
    check("build output root recomputes from published leaves",
          "0x" + merkle_root(out["leaves"]).hex() == out["root"])

    # Legacy definition must not accidentally equal v1 on the same leaves.
    check("legacy (pre-v1) hash != v1 hash on same leaves",
          legacy_data_hash(leaves) != h_verify)

    if legacy_file:
        # VERIFY low (v18): strict loader + leaf bound, same as main path.
        doc = load_json_strict(legacy_file)
        if not isinstance(doc, dict) or not isinstance(doc.get("leaves"), list) \
                or not (0 < len(doc["leaves"]) <= 65536):
            check("legacy file leaves bounded list", False)
            failed = [n for n, ok in checks if not ok]
            print(f"self-test: {len(checks) - len(failed)}/{len(checks)} PASS, FAILED: {failed}")
            return 1
        file_hash = (doc.get("dataHash") or doc.get("data_hash") or "").lower()
        check(f"legacy file {legacy_file}: no ruleVersion (pre-v1 format)",
              not doc.get("ruleVersion"))
        check("legacy file recomputes under OLD definition only",
              "0x" + legacy_data_hash(doc["leaves"]).hex() == file_hash)
        unified = "0x" + compute_data_hash(
            doc.get("epochId", doc.get("epoch_id")), doc["leaves"],
            demo_rule).hex()
        print(f"legacy file hash={file_hash}\n"
              f"same leaves under veil-datahash-v1 (demo rule)={unified}")
        check("legacy file does NOT recompute under unified v1 (explicit)",
              unified != file_hash)
        check("legacy file root still recomputes from leaves",
              "0x" + merkle_root(doc["leaves"]).hex() == doc["root"].lower())

    failed = [n for n, ok in checks if not ok]
    print(f"self-test: {len(checks) - len(failed)}/{len(checks)} PASS"
          + (f", FAILED: {failed}" if failed else ""))
    return 1 if failed else 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("file", nargs="?", help="epoch-leaves / build output JSON")
    parser.add_argument("--expect", help="expected dataHash, e.g. on-chain value")
    parser.add_argument("--expect-root", help="expected Merkle root, e.g. on-chain epochs(id).root")
    parser.add_argument("--expect-vault", help="expected vault address the file must name")
    parser.add_argument("--expect-chain", type=int, help="expected chainId the file must name")
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--legacy-file", help="pre-v1 epoch-leaves file to "
                        "demonstrate explicit non-recompute under v1")
    args = parser.parse_args()
    if args.self_test:
        sys.exit(self_test(args.legacy_file))
    if not args.file:
        parser.error("give an epoch-leaves file or --self-test")
    sys.exit(verify_file(args.file, args.expect, args.expect_root,
                         args.expect_vault, args.expect_chain))

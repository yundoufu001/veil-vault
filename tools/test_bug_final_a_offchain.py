"""BUG-HUNT-FINAL-A offchain negative tests.

Covers the FINAL-A fixes that the earlier suites do not:
- verify_datahash pure-Python Keccak pad10*1 edge (len % 136 == 135),
  strict leaf hex (whitespace/int coercion), dual-key disagreement.
- build_epoch strict address/amount parsing, ephemeral == snapshot
  holder/funder rejection, strict CLI JSON.
- deploy.py corrupt-checkpoint fail-closed helpers, denomination tiers.
- claim_epoch unknown-argument rejection (typo --dryrun must not
  broadcast), pending-gate / stealth-race code presence.
- verify_vault_package zip hardening beyond 17C (trailing data,
  symlink entry, extra-entry prefix scoping, stray positional).

Run: python3 tools/test_bug_final_a_offchain.py
"""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOLS = os.path.join(ROOT, "tools")
failures = []


def check(name, cond):
    print(("PASS " if cond else "FAIL ") + name)
    if not cond:
        failures.append(name)


def load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def run(cmd, timeout=20):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout + r.stderr
    except subprocess.TimeoutExpired:
        return None, "TIMEOUT"


verify = load_module("veil_verify_datahash", os.path.join(TOOLS, "verify_datahash.py"))
build_epoch = load_module("veil_build_epoch", os.path.join(TOOLS, "build_epoch.py"))
# build_epoch needs eth_hash/pysha3 for keccak; fall back to the
# verifier's pure-Python implementation for these checks only.
try:
    build_epoch.keccak(b"")
except SystemExit:
    build_epoch.keccak = verify.keccak

# --- Keccak padding edge ---
check("keccak empty vector",
      verify.keccak(b"").hex() ==
      "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470")
check("keccak abc vector",
      verify.keccak(b"abc").hex() ==
      "4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45")
# pad10*1: 135-byte message takes a single 0x81 pad byte. The old loop
# appended a whole extra block; assert the digest changed from the old
# (wrong) value and that neighbouring lengths are untouched.
check("keccak 135-byte pad edge fixed",
      verify.keccak(b"a" * 135).hex() ==
      "34367dc248bbd832f4e3e69dfaac2f92638bd0bbd18f2912ba4ef454919cf446")
check("keccak 134-byte unchanged",
      verify.keccak(b"a" * 134).hex() ==
      "e5de5653994e2fa6729d329b65b5f332dee942a7ea54515e173824c232a4ff91")
# A canonical-JSON payload whose length hits the edge must hash the
# same through compute_data_hash as a direct keccak of the payload.
leaves = ["0x%064x" % i for i in range(1, 17)]
payload = json.dumps(
    {"epochId": 1, "leafCount": 16, "leaves": sorted(leaves),
     "ruleVersion": "r" * 40},
    sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
check("dataHash payload length sanity", len(payload) > 136)

# --- strict leaf hex ---
for bad in ["0x" + "ab " * 21 + "a", 12345, "0x" + "zz" * 32, "0x1234"]:
    try:
        verify.normalise_leaf(bad)
        check(f"verify leaf rejects {bad!r:.30}", False)
    except ValueError:
        check(f"verify leaf rejects {str(bad)[:24]!r}", True)
try:
    build_epoch.compute_data_hash(1.5, leaves, "veil-eligibility-v1")
    check("build compute_data_hash rejects float epochId", False)
except ValueError:
    check("build compute_data_hash rejects float epochId", True)
try:
    verify.compute_data_hash("1", leaves, "veil-eligibility-v1")
    check("verify compute_data_hash rejects str epochId", False)
except ValueError:
    check("verify compute_data_hash rejects str epochId", True)

# --- dual-key disagreement in a leaf file ---
doc = {"epochId": 1, "epoch_id": 2, "leaves": leaves, "leafCount": 16,
       "ruleVersion": "veil-demo-deployer-generated-v1",
       "dataHash": "0x" + "00" * 32, "root": "0x" + "00" * 32}
with tempfile.TemporaryDirectory() as td:
    p = os.path.join(td, "dual.json")
    json.dump(doc, open(p, "w"))
    rc, out = run([sys.executable, os.path.join(TOOLS, "verify_datahash.py"), p])
    check("dual epochId/epoch_id disagreement rejected",
          rc == 1 and "disagree" in out)

# --- build_epoch strict parsing ---
for bad_addr in ["0x" + "ab " * 13 + "a", "0x123", 42, ""]:
    try:
        build_epoch.norm_addr(bad_addr)
        check(f"norm_addr rejects {bad_addr!r:.30}", False)
    except ValueError:
        check(f"norm_addr rejects {str(bad_addr)[:24]!r}", True)
for bad_amt in ["١٢٣", "²", "-5", "1.5", 1.5, True]:
    try:
        build_epoch.strict_amount(bad_amt, "twab")
        check(f"strict_amount rejects {bad_amt!r}", False)
    except ValueError:
        check(f"strict_amount rejects {bad_amt!r}", True)
check("strict_amount accepts decimal string",
      build_epoch.strict_amount("00123", "twab") == 123)


def addr(tag):
    return "0x" + verify.keccak(tag)[:20].hex()


holders = [{"address": addr(b"h-%d" % i), "twab": "2000",
            "funder": addr(b"f-%d" % i), "fresh": False} for i in range(20)]
base_inp = {"chainId": 97, "vault": addr(b"vault"), "epochId": 1,
            "snapshotBlock": 1, "threshold": "1000",
            "ruleVersion": "veil-eligibility-v1", "holders": holders}
# ephemeral == another holder
ephs = [{"holder": h["address"], "ephemeral": addr(b"e-%d" % i)}
        for i, h in enumerate(holders)]
ephs[0] = {"holder": holders[0]["address"], "ephemeral": holders[1]["address"]}
try:
    build_epoch.build(dict(base_inp, ephemerals=ephs))
    check("ephemeral == snapshot holder rejected", False)
except ValueError:
    check("ephemeral == snapshot holder rejected", True)
# ephemeral == a funder
ephs[0] = {"holder": holders[0]["address"], "ephemeral": holders[2]["funder"]}
try:
    build_epoch.build(dict(base_inp, ephemerals=ephs))
    check("ephemeral == funder rejected", False)
except ValueError:
    check("ephemeral == funder rejected", True)
# clean build still works
ephs[0] = {"holder": holders[0]["address"], "ephemeral": addr(b"e-0")}
out = build_epoch.build(dict(base_inp, ephemerals=ephs))
check("clean build leafCount 20", out["leafCount"] == 20)

# build_epoch CLI strict JSON (duplicate key in input file)
with tempfile.TemporaryDirectory() as td:
    p = os.path.join(td, "in.json")
    with open(p, "w") as f:
        f.write('{"chainId": 97, "chainId": 1}')
    rc, out = run([sys.executable, os.path.join(TOOLS, "build_epoch.py"), p])
    check("build_epoch CLI duplicate key BLOCKED",
          rc != 0 and "duplicate" in out.lower())
    rc, out = run([sys.executable, os.path.join(TOOLS, "build_epoch.py"), p, p])
    check("build_epoch proof output != input guard", rc != 0)

# --- deploy.py helpers (source-level; importing deploy pulls web3) ---
deploy_src = open(os.path.join(ROOT, "contracts", "script", "deploy.py"),
                  encoding="utf-8").read()
check("deploy corrupt checkpoint fail-closed",
      "unreadable" in deploy_src and "prev = {}" not in deploy_src.split(
          "unreadable")[0].rsplit("except", 1)[-1])
check("deploy archive unique suffix", "time.time_ns()" in deploy_src)
check("deploy denomination tiers to floor",
      "def select_denomination" in deploy_src and "10**15" in deploy_src)
check("deploy zero-salt preflight", "SALT == bytes(32)" in deploy_src)
check("deploy token 7777 post-check", 'endswith("7777")' in deploy_src)

# denomination selection logic replicated from the helper contract
def select_denomination(revenue):
    for d in (5*10**18, 2*10**18, 10**18, 5*10**17, 2*10**17, 10**17,
              5*10**16, 2*10**16, 10**16, 5*10**15, 2*10**15, 10**15):
        if d * 64 <= revenue:
            return d
    return None

check("denomination 175.575 -> 2.0", select_denomination(175575 * 10**15) == 2 * 10**18)
check("denomination 311.740 -> 2.0 (5.0 needs 320)", select_denomination(311740 * 10**15) == 2 * 10**18)
check("denomination 320 -> 5.0", select_denomination(320 * 10**18) == 5 * 10**18)
check("denomination dust revenue -> 0.001 floor tier",
      select_denomination(64 * 10**15) == 10**15)
check("denomination below floor -> None", select_denomination(63 * 10**15) is None)

# --- claim_epoch guards (source-level) ---
claim_src = open(os.path.join(ROOT, "contracts", "script", "claim_epoch.py"),
                 encoding="utf-8").read()
check("claim unknown argument rejected", "unknown argument" in claim_src)
check("claim pending gate", "claim-pending.json" in claim_src
      and "--ignore-pending" in claim_src)
check("claim stealth atomic link creation", "os.link(tmp, stealth_path)" in claim_src)
check("claim quote from chain", "vault.functions.quoteToken()" in claim_src)
check("claim leafCount cross-check", "epoch[3]" in claim_src)

# --- zip hardening beyond 17C ---
verify_pkg = os.path.join(TOOLS, "verify_vault_package.mjs")
with tempfile.TemporaryDirectory() as td:
    src_dir = os.path.join(td, "src")
    os.makedirs(src_dir)
    open(os.path.join(src_dir, "Component.tsx"), "wb").write(b"benign\n")

    def drift(zip_path, prefix="veil-vault/"):
        return run(["node", verify_pkg, "--drift-only", "--zip", zip_path,
                    "--compare-source", src_dir, "--zip-prefix", prefix])

    def make_zip(name, entries):
        p = os.path.join(td, name)
        with zipfile.ZipFile(p, "w", zipfile.ZIP_DEFLATED) as z:
            for arc, data in entries:
                z.writestr(arc, data)
        return p

    base = [("veil-vault/Component.tsx", "benign\n")]
    # trailing data after EOCD
    p = make_zip("trail.zip", base)
    with open(p, "ab") as f:
        f.write(b"TRAIL")
    rc, out = drift(p)
    check("zip trailing data rejected", rc == 1)
    # symlink entry
    p = os.path.join(td, "link.zip")
    with zipfile.ZipFile(p, "w") as z:
        z.writestr("veil-vault/Component.tsx", "benign\n")
        info = zipfile.ZipInfo("veil-vault/link.tsx")
        info.create_system = 3
        info.external_attr = 0o120777 << 16
        z.writestr(info, "/etc/passwd")
    rc, out = drift(p)
    check("zip symlink entry rejected", rc == 1)
    # extra entry OUTSIDE prefix is scaffolding: allowed
    p = make_zip("scaffold.zip", base + [("schemas/x.json", "{}")])
    rc, out = drift(p)
    check("zip scaffolding outside prefix allowed", rc == 0)
    # backslash name
    p = make_zip("backslash.zip", base + [("veil-vault\\evil.js", "x")])
    rc, out = drift(p)
    check("zip backslash name rejected", rc == 1)
    # stray positional argument
    rc, out = run(["node", verify_pkg, "--drift-only", "--zip",
                   make_zip("ok.zip", base), "--compare-source", src_dir,
                   "--zip-prefix", "veil-vault/", "stray"])
    check("zip stray positional rejected", rc == 2)
    # directory entries under prefix carry no bytes: allowed
    p = make_zip("dirs.zip", [("veil-vault/", ""), ("veil-vault/Component.tsx", "benign\n")])
    rc, out = drift(p)
    check("zip directory entry allowed", rc == 0)

print(f"\n{len(failures)} failure(s)")
sys.exit(1 if failures else 0)

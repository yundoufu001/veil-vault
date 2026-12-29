"""BUG-HUNT-17B/C negative tests (JSON parser differentials / package
provenance).

17B: every JSON file this project trusts (epoch leaf list, builder input,
deploy-output, key files) was parsed with Python's default json.load:
duplicate object keys silently last-wins (RFC 8259 says behaviour is
unpredictable; other parsers first-wins or reject -- the CouchDB
CVE-2017-12635 class), NaN/Infinity constants are accepted although they
are not JSON, deeply nested input crashes with a RecursionError
traceback, and verify_datahash recomputed the Merkle root over an
unbounded leaf list before checking the [16, 65536] bound, so an
oversized published leaf file hangs the guardian's pure-Python verifier
inside the challenge window.

17C: verify_vault_package.mjs --drift-only only checked that each source
file exists in the zip with equal bytes. Extra entries, duplicate entry
names (Map last-wins; extractors disagree which copy lands), traversal
names, local/central header name mismatches, bad CRCs and decompression
bombs all passed. The vault component likewise trusted host-supplied
factory/token strings and reported the vault itself "unverified" while
still enabling claim, so a clone vault returning the real taxToken
passed binding with no mismatch.

Run: python3 tools/test_bug17_offchain.py
"""
import json
import os
import struct
import subprocess
import sys
import tempfile
import time
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOLS = os.path.join(ROOT, "tools")
failures = []


def check(name, cond):
    print(("PASS " if cond else "FAIL ") + name)
    if not cond:
        failures.append(name)


def run(cmd, timeout=20):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout + r.stderr
    except subprocess.TimeoutExpired:
        return None, "TIMEOUT"


# ---------- 17B: verify_datahash strict JSON ----------
leaf_file = os.path.join(ROOT, "docs", "epoch-1-leaves-v15.json")
if not os.path.exists(leaf_file):  # local (non-repo) layout
    leaf_file = os.path.join(ROOT, "submission", "repo-public", "docs",
                             "epoch-1-leaves-v15.json")
doc = json.load(open(leaf_file, encoding="utf-8"))
verify = os.path.join(TOOLS, "verify_datahash.py")

with tempfile.TemporaryDirectory() as td:
    def write(name, text):
        p = os.path.join(td, name)
        with open(p, "w", encoding="utf-8") as f:
            f.write(text)
        return p

    good = write("good.json", json.dumps(doc))
    rc, out = run([sys.executable, verify, good])
    check("17B valid leaf file still passes", rc == 0)

    # Duplicate epochId: first-wins readers see 999, Python sees 1 and the
    # recompute matches -- one file, two meanings.
    dup = write("dup.json", '{"epochId": 999, "epochId": 1, "leaves": '
                + json.dumps(doc["leaves"]) + ', "leafCount": 16, "root": '
                + json.dumps(doc["root"]) + ', "ruleVersion": '
                + json.dumps(doc["ruleVersion"]) + ', "dataHash": '
                + json.dumps(doc["dataHash"]) + "}")
    rc, out = run([sys.executable, verify, dup])
    check("17B duplicate JSON key rejected", rc == 1 and "duplicate" in out.lower())

    nan = write("nan.json", json.dumps(doc)[:-1] + ', "demo": NaN}')
    rc, out = run([sys.executable, verify, nan])
    check("17B NaN constant rejected (not JSON)", rc == 1)

    deep = write("deep.json", json.dumps(doc)[:-1]
                 + ', "x": ' + "[" * 5000 + "]" * 5000 + "}")
    rc, out = run([sys.executable, verify, deep])
    check("17B deep nesting clean MISMATCH, no traceback",
          rc == 1 and "Traceback" not in out)

    big_leaves = ["0x%064x" % i for i in range(1, 70001)]
    big = write("big.json", json.dumps(
        {"epochId": 1, "leaves": big_leaves, "leafCount": len(big_leaves),
         "ruleVersion": "veil-demo-deployer-generated-v1",
         "dataHash": "0x" + "00" * 32}))
    t0 = time.time()
    rc, out = run([sys.executable, verify, big], timeout=15)
    check("17B oversized leaf list rejected before Merkle recompute (<15s)",
          rc == 1 and time.time() - t0 < 15)

# Strict loaders must exist in the other JSON consumers.
for label, rel in [("build_epoch", os.path.join("tools", "build_epoch.py")),
                   ("claim_epoch", os.path.join("contracts", "script", "claim_epoch.py")),
                   ("deploy", os.path.join("contracts", "script", "deploy.py"))]:
    path = os.path.join(ROOT, rel)
    if not os.path.exists(path):
        path = os.path.join(os.path.dirname(ROOT), rel)
    src = open(path, encoding="utf-8").read() if os.path.exists(path) else ""
    check(f"17B {label} strict JSON loader (duplicate-key reject)",
          "object_pairs_hook" in src and "duplicate" in src.lower())

# ---------- 17C: zip drift provenance ----------
verify_pkg = os.path.join(TOOLS, "verify_vault_package.mjs")
with tempfile.TemporaryDirectory() as td:
    src_dir = os.path.join(td, "src")
    os.makedirs(src_dir)
    # Binary writes: text mode on Windows would CRLF-translate and the
    # byte-compare would (correctly) report drift against the LF zip.
    with open(os.path.join(src_dir, "Component.tsx"), "wb") as f:
        f.write(b"benign component\n")
    with open(os.path.join(src_dir, "manifest.json"), "wb") as f:
        f.write(b"{}\n")

    def make_zip(name, entries):
        p = os.path.join(td, name)
        with zipfile.ZipFile(p, "w", zipfile.ZIP_DEFLATED) as z:
            for arc, data in entries:
                z.writestr(arc, data)
        return p

    def drift(zip_path):
        return run(["node", verify_pkg, "--drift-only", "--zip", zip_path,
                    "--compare-source", src_dir, "--zip-prefix", "veil-vault/"])

    base = [("veil-vault/Component.tsx", "benign component\n"),
            ("veil-vault/manifest.json", "{}\n")]
    rc, out = drift(make_zip("good.zip", base))
    check("17C clean zip still passes drift", rc == 0)

    rc, out = drift(make_zip("extra.zip", base + [("veil-vault/evil.js", "x")]))
    check("17C extra zip entry rejected", rc == 1)

    dup_zip = os.path.join(td, "dup.zip")
    with zipfile.ZipFile(dup_zip, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("veil-vault/Component.tsx", "MALICIOUS\n")
        z.writestr("veil-vault/Component.tsx", "benign component\n")
        z.writestr("veil-vault/manifest.json", "{}\n")
    rc, out = drift(dup_zip)
    check("17C duplicate zip entry rejected", rc == 1)

    rc, out = drift(make_zip("trav.zip", base + [("../evil.js", "x")]))
    check("17C traversal zip entry rejected", rc == 1)

    # Corrupt the CRC in the central directory of Component.tsx.
    crc_zip = make_zip("crc.zip", base)
    data = bytearray(open(crc_zip, "rb").read())
    cd = data.rfind(b"PK\x01\x02")
    # first central entry: CRC at +16
    first_cd = data.find(b"PK\x01\x02")
    data[first_cd + 16] ^= 0xFF
    open(crc_zip, "wb").write(data)
    rc, out = drift(crc_zip)
    check("17C bad CRC rejected", rc == 1)

    # Local header name differs from central directory name.
    name_zip = make_zip("name.zip", base)
    data = bytearray(open(name_zip, "rb").read())
    local = data.find(b"PK\x03\x04")
    data[local + 30] = ord("X")  # first byte of local entry name
    open(name_zip, "wb").write(data)
    rc, out = drift(name_zip)
    check("17C local/central name mismatch rejected", rc == 1)

    # Decompression bomb: source itself is 40MB of zeros, zip is tiny;
    # drift byte-compare would pass, size cap must reject.
    bomb_src = os.path.join(td, "bomb-src")
    os.makedirs(bomb_src)
    with open(os.path.join(bomb_src, "Component.tsx"), "wb") as f:
        f.write(b"\0" * (40 * 1024 * 1024))
    with open(os.path.join(bomb_src, "manifest.json"), "wb") as f:
        f.write(b"{}\n")
    bomb_zip = os.path.join(td, "bomb.zip")
    with zipfile.ZipFile(bomb_zip, "w", zipfile.ZIP_DEFLATED) as z:
        z.write(os.path.join(bomb_src, "Component.tsx"), "veil-vault/Component.tsx")
        z.writestr("veil-vault/manifest.json", "{}\n")
    rc, out = run(["node", verify_pkg, "--drift-only", "--zip", bomb_zip,
                   "--compare-source", bomb_src, "--zip-prefix", "veil-vault/"])
    check("17C oversized inflated entry rejected", rc == 1)

# ---------- 17C: component clone-vault binding ----------
comp_path = os.path.join(ROOT, "vault-component", "veil-vault", "Component.tsx")
if not os.path.exists(comp_path):
    comp_path = os.path.join(ROOT, "submission", "repo-public",
                             "vault-component", "veil-vault", "Component.tsx")
comp = open(comp_path, encoding="utf-8").read()
check("17C component pins EXPECTED_VAULT_ADDRESS",
      "EXPECTED_VAULT_ADDRESS" in comp)
check("17C vault binding can be verified/mismatch (not unverified-only)",
      "sameAddress(context.vaultAddress, EXPECTED_VAULT_ADDRESS)" in comp)
check("17C factory binding read on-chain via launcher",
      '"vaultFactory"' in comp or "'vaultFactory'" in comp
      or "functionName: \"launcher\"" in comp)

print(f"\n{len(failures)} failure(s)")
sys.exit(1 if failures else 0)

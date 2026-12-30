#!/usr/bin/env python3
"""VeilVault release gate: single-source reconciliation, fail-closed.

Why this exists (ROOT-CAUSE-1230): every version bump hand-syncs the same
addresses / counts / hashes into ~10 material files, 2 components, 2 zips
and 3 source trees. Hand-sync missed at least one copy in almost every
round (BUG-HUNT-2 material list -> DEEP5 G1 launcher EXPECTED -> ui/*.zip
still v20). This gate derives the truth from deploy-output + physical
artifacts and checks every copy against it. Any mismatch = exit 1.

Layouts:
  project root : tools/gate.py, contracts/deploy-output-v<N>.json,
                 submission/repo-public/..., ui/, submission/*.md
  repo-public  : tools/gate.py, README.md, ui/*.zip, vault-component/...
                 (truth derived from README live table + manifests)

Usage:
  python3 tools/gate.py [--root DIR] [--version N] [--pc-root DIR]
                        [--claimed N] [--canary]
  --pc-root   optional third source tree (e.g. PC checkout) hash-compared
              file-by-file against local contracts/ + tools/
  --claimed   claimedCount for the current epoch (default 0); materials
              must contain "<claimed>/16"
  --canary    copy the checked tree to a temp dir, plant 3 errors
              (material hash, EXPECTED_*, stale zip), require the gate
              to go red on each, then delete the copy and read back gone.

No network, no writes outside --canary's temp dir. Unknown argv is an
error (argparse), never silently ignored.
"""
import argparse, hashlib, json, re, shutil, sys, tempfile
from pathlib import Path

ADDR = re.compile(r"0x[0-9a-fA-F]{40}")
HIST = re.compile(r"历史|historical|superseded|已被|更新行|旧版|修前|当时|v\d+ (?:部署|更新|epoch|demo|package|fixes|fixed|was|supersedes)|supersedes|earlier|previous", re.I)

class Gate:
    def __init__(self, root, version=None, pc_root=None, claimed=0):
        self.root = Path(root).resolve()
        self.pc = Path(pc_root).resolve() if pc_root else None
        self.claimed = claimed
        self.fails, self.passes = [], 0
        self.project = (self.root / "submission/repo-public").is_dir()
        self.repo = self.root / "submission/repo-public" if self.project else self.root
        self.version = version or self._detect_version()
        self.truth = self._truth()

    def ok(self, cond, label, detail=""):
        if cond: self.passes += 1
        else: self.fails.append(f"{label} {detail}".strip())
        return cond

    def _detect_version(self):
        cands = [int(m.group(1)) for p in (self.root / "contracts").glob("deploy-output-v*.json")
                 if (m := re.search(r"-v(\d+)\.json$", p.name))]
        if cands: return max(cands)
        readme = self.repo / "README.md"
        if readme.exists():
            m = re.search(r"Live testnet deployment v(\d+)", readme.read_text(errors="ignore"))
            if m: return int(m.group(1))
        raise SystemExit("gate: cannot detect version (no deploy-output, no README live table)")

    def _truth(self):
        v = self.version
        dep = self.root / f"contracts/deploy-output-v{v}.json"
        if dep.exists():
            d = json.loads(dep.read_text())
            t = {"vault": d["vault"], "token": d["token"], "launcher": d["launcher"],
                 "pool": d["pool"], "operator": d["operator"], "chain": d["chain_id"],
                 "vault_factory": d["deploy_vault_factory"]["address"],
                 "launcher_factory": d["deploy_launcher_factory"]["address"],
                 "root": d["epoch_root"], "data_hash": d["epoch_data_hash"]}
        else:  # repo layout: README live table is the only source
            txt = (self.repo / "README.md").read_text(errors="ignore")
            def grab(label):
                m = re.search(label + r".*?(0x[0-9a-fA-F]{40})", txt)
                return m.group(1) if m else None
            t = {"vault": grab(r"VeilVault \|"), "token": grab(r"Tax token"),
                 "launcher": grab(r"\| Launcher \|"), "pool": grab(r"\| Pool \|"),
                 "operator": grab(r"\| Operator \|"), "chain": 97,
                 "vault_factory": grab(r"VeilVaultFactory"),
                 "launcher_factory": grab(r"VeilLauncherFactory"),
                 "root": (re.search(r"root `(0x[0-9a-f]{64})`", txt) or [None, None])[1],
                 "data_hash": (re.search(r"dataHash `(0x[0-9a-f]{64})`", txt) or [None, None])[1]}
            for k, val in t.items():
                self.ok(val is not None, f"truth:{k}", "not found in README live table")
        # physical zips
        for name in ("veil-vault", "veil-launcher"):
            z = self.repo / f"ui/{name}.zip"
            if self.ok(z.exists(), f"zip:{name}", f"missing {z}"):
                b = z.read_bytes()
                t[name + "_zip_sha"] = hashlib.sha256(b).hexdigest()
                t[name + "_zip_size"] = len(b)
        # test count from source, not from materials
        tdir = (self.root if self.project else self.repo) / "contracts/test"
        n = 0
        for p in sorted(tdir.glob("*.sol")):
            n += len(re.findall(r"function (?:test|invariant)\w*\s*\(", p.read_text(errors="ignore")))
        t["tests"] = n
        return t

    def read(self, p):
        p = Path(p)
        return p.read_text(errors="ignore") if p.exists() else None

    def check_materials(self):
        t, v = self.truth, self.version
        claim = f"{self.claimed}/16"
        # (path, required substrings) — every hand-synced copy is listed;
        # adding a copy without listing it here is how stale copies survive.
        R, P = self.repo, self.root
        mats = [
            (R / "README.md", [t["vault"], t["vault_factory"], t["launcher_factory"],
                               f"{t['tests']} tests", claim, t["veil-vault_zip_sha"],
                               t["veil-launcher_zip_sha"], f"epoch-1-leaves-v{v}.json"]),
            (R / "docs/index.html", [t["vault"], claim]),
            (R / "ui/index.html", [t["vault"], claim]),
        ]
        if self.project:
            mats += [
                (P / "contracts/DEPLOY.md", [f"当前部署为 v{v}", t["vault"],
                     f"{t['tests']} PASS", claim, t["veil-vault_zip_sha"],
                     f"deploy-output-v{v}.json"]),
                (P / "submission/SUBMISSION-CHECKLIST.md", [t["vault"], str(t["tests"]), claim]),
                (P / "submission/X-POST-DRAFT.md", [t["vault"], str(t["tests"])]),
                (P / "ui/TG-HANDOFF-DRAFT.md", [t["vault"], t["veil-vault_zip_sha"]]),
                (P / "ui/index.html", [t["vault"], claim]),
            ]
        for path, needles in mats:
            txt = self.read(path)
            if not self.ok(txt is not None, f"material:{path.name}", f"missing {path}"):
                continue
            for nd in needles:
                self.ok(nd.lower() in txt.lower(), f"material:{path.relative_to(P) if self.project else path.name}",
                        f"missing {nd[:48]}")
            # zip sizes where the file states them at all
            for name in ("veil-vault", "veil-launcher"):
                size = f"{t[name + '_zip_size']:,}"
                if t[name + "_zip_sha"] in txt:
                    self.ok(size in txt or str(t[name + "_zip_size"]) in txt,
                            f"material-size:{path.name}", f"{name} sha present but size {size} absent")
        # App copies byte-identical
        apps = [R / "docs/index.html", R / "ui/index.html"] + ([P / "ui/index.html"] if self.project else [])
        hashes = {hashlib.sha256(p.read_bytes()).hexdigest() for p in apps if p.exists()}
        self.ok(len(hashes) == 1, "app-copies-identical", f"{len(hashes)} distinct hashes")
        # leaf file present in repo docs
        self.ok((R / f"docs/epoch-1-leaves-v{v}.json").exists(), "leaf-file", f"v{v} missing")

    def check_components(self):
        t = self.truth
        comp_dirs = [(self.repo / "vault-component/veil-vault", {
                        "EXPECTED_FACTORY_ADDRESS": t["vault_factory"],
                        "EXPECTED_VAULT_ADDRESS": t["vault"],
                        "EXPECTED_LAUNCHER_ADDRESS": t["launcher"]}),
                     (self.repo / "launcher-component/veil-launcher", {
                        "EXPECTED_FACTORY_ADDRESS": t["launcher_factory"]})]
        if self.project:  # stale duplicate copies are copies too
            comp_dirs.append((self.root / "submission/launcher-component/veil-launcher",
                              {"EXPECTED_FACTORY_ADDRESS": t["launcher_factory"]}))
        for d, expect in comp_dirs:
            src = self.read(d / "Component.tsx")
            if not self.ok(src is not None, f"component:{d.parent.name}", f"missing {d}/Component.tsx"):
                continue
            for const, want in expect.items():
                m = re.search(const + r'\s*=\s*"(0x[0-9a-fA-F]{40})"', src)
                self.ok(m and m.group(1).lower() == want.lower(),
                        f"EXPECTED:{d.relative_to(self.root) if self.project else d.name}:{const}",
                        f"got {m.group(1) if m else 'ABSENT'} want {want}")
            man = self.read(d / "manifest.json")
            if man:
                addrs = {a.lower() for a in ADDR.findall(man)}
                for const, want in expect.items():
                    if const == "EXPECTED_LAUNCHER_ADDRESS": continue
                    self.ok(want.lower() in addrs, f"manifest:{d.name}", f"{want} absent")

    def check_zips_and_sources(self):
        # ui/ copies (project) must equal repo ui/ physical zips
        if self.project:
            for name in ("veil-vault", "veil-launcher"):
                a, b = self.root / f"ui/{name}.zip", self.repo / f"ui/{name}.zip"
                self.ok(a.exists() and b.exists() and a.read_bytes() == b.read_bytes(),
                        f"zip-copy:{name}", "ui/ copy != repo-public/ui copy (stale copy)")
        # source trees: local vs repo-public (+ optional PC), file by file
        pairs = [("contracts/src", "*.sol"), ("contracts/test", "*.sol"),
                 ("contracts/script", "*.py"), ("tools", "*.py"), ("tools", "*.mjs")]
        seen = set()
        for sub, pat in pairs:
            base = (self.root if self.project else self.repo) / sub
            for p in sorted(base.glob(pat)):
                if p.name in seen or p.name.startswith(("resume", "sync_claim", "verify_privacy")):
                    continue  # local-only historical scripts, listed explicitly
                seen.add(p.name)
                rel = f"{sub}/{p.name}"
                if self.project:
                    q = self.repo / rel
                    self.ok(q.exists() and q.read_bytes() == p.read_bytes(),
                            f"source-sync:{rel}", "local != repo-public (or missing)")
                if self.pc:
                    q = self.pc / rel
                    self.ok(q.exists() and q.read_bytes() == p.read_bytes(),
                            f"source-pc:{rel}", "local != PC tree (or missing)")
        if self.project:
            a = self.root / "contracts/foundry.toml"; b = self.repo / "contracts/foundry.toml"
            self.ok(a.read_bytes() == b.read_bytes(), "source-sync:foundry.toml", "differs")

    def check_old_residue(self):
        """Previous version's addresses must not appear in current-facing
        files except on explicitly historical lines / historical leaf files."""
        if not self.project: return
        prev = self.root / f"contracts/deploy-output-v{self.version - 1}.json"
        if not prev.exists(): return
        d = json.loads(prev.read_text())
        old = {d[k].lower() for k in ("vault", "token", "launcher", "pool") if k in d}
        old |= {d[k]["address"].lower() for k in ("deploy_vault_factory", "deploy_launcher_factory") if k in d}
        scan = [self.repo / "README.md", self.repo / "docs/index.html", self.repo / "ui/index.html",
                self.root / "ui/index.html", self.root / "submission/SUBMISSION-CHECKLIST.md",
                self.root / "submission/X-POST-DRAFT.md", self.root / "ui/TG-HANDOFF-DRAFT.md",
                self.repo / "vault-component/veil-vault/Component.tsx",
                self.repo / "launcher-component/veil-launcher/Component.tsx",
                self.root / "submission/launcher-component/veil-launcher/Component.tsx"]
        for p in scan:
            txt = self.read(p)
            if txt is None: continue
            for i, line in enumerate(txt.splitlines(), 1):
                if HIST.search(line): continue
                for a in ADDR.findall(line):
                    self.ok(a.lower() not in old, f"old-residue:{p.name}:{i}",
                            f"v{self.version-1} address {a} on non-historical line")

    def run(self):
        self.check_materials(); self.check_components()
        self.check_zips_and_sources(); self.check_old_residue()
        return self.fails

def canary(root, version, claimed):
    """Plant 3 known error classes in a temp copy; gate must go red on each."""
    src = Path(root).resolve()
    tmp = Path(tempfile.mkdtemp(prefix="veil-gate-canary-"))
    results = []
    try:
        # minimal copy: whole tree minus build/cache/evidence bulk
        def ignore(d, names):
            return [n for n in names if n in ("out", "cache", "__pycache__", ".git",
                    "deep4-evidence", "video-frames") or n.endswith((".mp4", ".png"))]
        shutil.copytree(src, tmp / "tree", ignore=ignore)
        tree = tmp / "tree"
        project = (tree / "submission/repo-public").is_dir()
        repo = tree / "submission/repo-public" if project else tree
        cases = []
        readme = repo / "README.md"; orig = readme.read_text()
        cur_sha = Gate(tree, version, claimed=claimed).truth["veil-vault_zip_sha"]
        bad_sha = cur_sha[:-1] + ("0" if cur_sha[-1] != "0" else "1")
        cases.append(("material-hash", readme, orig, orig.replace(cur_sha, bad_sha)))
        comp = repo / "launcher-component/veil-launcher/Component.tsx"; corig = comp.read_text()
        cases.append(("expected-factory", comp, corig,
                      re.sub(r'(EXPECTED_FACTORY_ADDRESS\s*=\s*"0x)[0-9a-fA-F]',
                             lambda m: m.group(1) + ("0" if m.group(0)[-1] != "0" else "1"), corig, count=1)))
        for label, path, orig_txt, mutated in cases:
            assert mutated != orig_txt, f"canary {label}: mutation was a no-op"
            path.write_text(mutated)
            fails = Gate(tree, version, claimed=claimed).run()
            results.append((label, len(fails) > 0, fails[:2]))
            path.write_text(orig_txt)
            assert path.read_text() == orig_txt
        if project:  # stale zip copy (the ui/*.zip v20 class)
            z = tree / "ui/veil-vault.zip"; zb = z.read_bytes()
            z.write_bytes(zb[:-1] + bytes([zb[-1] ^ 1]))
            fails = Gate(tree, version, claimed=claimed).run()
            results.append(("stale-zip-copy", len(fails) > 0, fails[:2]))
            z.write_bytes(zb); assert z.read_bytes() == zb
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    gone = not tmp.exists()
    for label, red, sample in results:
        print(f"canary {label}: {'RED (caught)' if red else 'GREEN (MISSED!)'} {sample if red else ''}")
    print(f"canary cleanup: temp copy {'deleted, read-back absent' if gone else 'STILL PRESENT'}")
    return all(r for _, r, _ in results) and gone

def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    ap.add_argument("--version", type=int)
    ap.add_argument("--pc-root")
    ap.add_argument("--claimed", type=int, default=0)
    ap.add_argument("--canary", action="store_true")
    a = ap.parse_args(argv)
    if a.canary:
        return 0 if canary(a.root, a.version, a.claimed) else 1
    g = Gate(a.root, a.version, a.pc_root, a.claimed)
    fails = g.run()
    print(f"gate v{g.version} vault={g.truth['vault']} tests={g.truth['tests']} "
          f"claimed={a.claimed}/16 checks_pass={g.passes} fails={len(fails)}")
    for f in fails: print("FAIL", f)
    print("GATE PASS" if not fails else "GATE FAIL")
    return 0 if not fails else 1

if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env node
// True-evidence guard for the Flap vault-component template on Windows.
//
// Why this exists (VERIFY-A, 2026-12-25): `yarn vault:check`,
// `yarn vault:verify-package` and the `check-template-fresh.mjs` pre-step
// silently no-op with exit 0 on Windows (entry guard
// `import.meta.url === file://${process.argv[1]}` never matches a Windows
// path). Exit 0 from those commands is NOT evidence anything was checked.
//
// This guard imports the exported functions directly and runs a negative
// control: a nonexistent folder / zip must fail. If the negative control
// passes, the checker itself is idle and this script exits nonzero.
//
// Usage (from the template checkout root, after copying this file there or
// passing --template):
//   node verify_vault_package.mjs --template C:\AI\...\flap-vault-component-template \
//        --folder veil-vault --zip dist/veil-vault.zip \
//        [--expect-sha256 <hex>] [--compare-source <dir> --zip-prefix <prefix/>]
// Standalone drift check (no template checkout needed, BUG-HUNT-12B):
// check(folder) and verify(zip) passing separately does NOT prove the zip
// was built from that folder -- a stale zip beside fresh source passed
// both. --compare-source byte-compares every source file against its zip
// entry; add --drift-only to run only that (plus --expect-sha256).
// Network: token-contract checks may need the fleet proxy env already set
// by the caller (HTTPS_PROXY); this script sets no proxy itself.
import { pathToFileURL } from "node:url";
import path from "node:path";
import fs from "node:fs";
import crypto from "node:crypto";
import zlib from "node:zlib";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const args = process.argv.slice(2);
const opt = (name, dflt) => {
  const i = args.indexOf(name);
  return i >= 0 && args[i + 1] ? args[i + 1] : dflt;
};
const template = path.resolve(opt("--template", process.cwd()));
const folder = opt("--folder", "veil-vault");
const zip = opt("--zip", "dist/veil-vault.zip");
const expectSha256 = opt("--expect-sha256", null);
const compareSource = opt("--compare-source", null);
const zipPrefix = opt("--zip-prefix", "");
const driftOnly = args.includes("--drift-only");
{
  const known = new Set(["--template", "--folder", "--zip", "--expect-sha256",
    "--compare-source", "--zip-prefix", "--drift-only", "--child-verify"]);
  for (let i = 0; i < args.length; i++) {
    if (!args[i].startsWith("--")) continue;
    if (!known.has(args[i])) { console.error(`FAIL unknown argument ${args[i]}`); process.exit(2); }
    if (args[i] !== "--drift-only" && !args[i + 1]) {
      console.error(`FAIL ${args[i]} needs a value`); process.exit(2);
    }
  }
}

// Minimal zip reader (stored + deflate entries) for the drift check; the
// guard must not need a template checkout or an unzip dependency to prove
// zip entries equal the source tree byte for byte.
function readZipEntries(zipPath) {
  const buf = fs.readFileSync(zipPath);
  let eocd = -1;
  for (let i = buf.length - 22; i >= Math.max(0, buf.length - 22 - 65536); i--) {
    if (buf.readUInt32LE(i) === 0x06054b50) { eocd = i; break; }
  }
  if (eocd < 0) throw new Error("no zip end-of-central-directory");
  const count = buf.readUInt16LE(eocd + 10);
  let off = buf.readUInt32LE(eocd + 16);
  const entries = new Map();
  for (let n = 0; n < count; n++) {
    if (buf.readUInt32LE(off) !== 0x02014b50) throw new Error("bad central directory");
    const method = buf.readUInt16LE(off + 10);
    const compSize = buf.readUInt32LE(off + 20);
    const nameLen = buf.readUInt16LE(off + 28);
    const extraLen = buf.readUInt16LE(off + 30);
    const commentLen = buf.readUInt16LE(off + 32);
    const localOff = buf.readUInt32LE(off + 42);
    const name = buf.toString("utf8", off + 46, off + 46 + nameLen);
    if (buf.readUInt32LE(localOff) !== 0x04034b50) throw new Error(`bad local header ${name}`);
    const lNameLen = buf.readUInt16LE(localOff + 26);
    const lExtraLen = buf.readUInt16LE(localOff + 28);
    const dataStart = localOff + 30 + lNameLen + lExtraLen;
    const comp = buf.subarray(dataStart, dataStart + compSize);
    const data = method === 0 ? Buffer.from(comp)
      : method === 8 ? zlib.inflateRawSync(comp)
      : (() => { throw new Error(`unsupported zip method ${method} for ${name}`); })();
    entries.set(name, data);
    off += 46 + nameLen + extraLen + commentLen;
  }
  return entries;
}

function driftCheck(zipPath) {
  let ok = true;
  const zipAbs = path.resolve(zipPath);
  if (expectSha256) {
    const sha = crypto.createHash("sha256").update(fs.readFileSync(zipAbs)).digest("hex");
    const match = sha === expectSha256.toLowerCase().replace(/^0x/, "");
    console.log(`${match ? "PASS" : "FAIL"} zip sha256=${sha} expected=${expectSha256}`);
    if (!match) ok = false;
  }
  if (compareSource) {
    const entries = readZipEntries(zipAbs);
    const srcDir = path.resolve(compareSource);
    const walk = (dir, rel) => fs.readdirSync(dir, { withFileTypes: true })
      .flatMap((e) => e.isDirectory() ? walk(path.join(dir, e.name), `${rel}${e.name}/`)
        : [`${rel}${e.name}`]);
    for (const rel of walk(srcDir, "")) {
      const entryName = zipPrefix + rel;
      const inZip = entries.get(entryName);
      const same = inZip !== undefined && inZip.equals(fs.readFileSync(path.join(srcDir, rel)));
      console.log(`${same ? "PASS" : "FAIL"} drift ${entryName} ${inZip === undefined ? "missing from zip" : same ? "== source" : "!= source (stale zip?)"}`);
      if (!same) ok = false;
    }
  }
  return ok;
}

if (driftOnly) {
  if (!expectSha256 && !compareSource) {
    console.error("FAIL --drift-only needs --expect-sha256 and/or --compare-source");
    process.exit(2);
  }
  try { process.exit(driftCheck(zip) ? 0 : 1); }
  catch (e) { console.error(`FAIL drift check: ${e.message}`); process.exit(1); }
}
process.chdir(template);

// verifyPackage() calls process.exit itself on failure, so it must run in
// a child process for the guard to judge both negative and real cases.
const imp = (rel) => import(pathToFileURL(path.join(template, rel)).href);
if (args[0] === "--child-verify") {
  const { verifyPackage } = await imp("scripts/vault-verify-package.mjs");
  const r = await verifyPackage(args[1]);
  console.log("RESULT_JSON " + JSON.stringify({ ok: r?.ok === true, sha256: r?.sha256 ?? null, message: r?.message ?? null }));
  process.exit(r?.ok === true ? 0 : 1);
}
function verifyInChild(zipPath) {
  try {
    const out = execFileSync(process.execPath,
      [fileURLToPath(import.meta.url), "--child-verify", zipPath, "--template", template],
      { cwd: template, encoding: "utf8", env: process.env });
    const line = out.split(/\r?\n/).find((l) => l.startsWith("RESULT_JSON "));
    return line ? JSON.parse(line.slice(12)) : { ok: false, message: "no RESULT_JSON" };
  } catch (e) {
    const out = String(e.stdout ?? "");
    const line = out.split(/\r?\n/).find((l) => l.startsWith("RESULT_JSON "));
    if (line) return JSON.parse(line.slice(12));
    return { ok: false, message: `child exit ${e.status}` };
  }
}

const { runVaultCheckWithTokenContracts } = await imp("scripts/vault-check.mjs");

let failed = false;
const report = (label, ok, detail) => {
  console.log(`${ok ? "PASS" : "FAIL"} ${label} ${detail ?? ""}`);
  if (!ok) failed = true;
};

// Negative controls first: prove the checker is actually running.
try {
  const bad = await runVaultCheckWithTokenContracts("no-such-vault-xyz-guard");
  report("negative-control check(nonexistent)", bad?.ok === false,
    `ok=${bad?.ok} blocking=${bad?.summary?.blocking}`);
} catch (e) {
  report("negative-control check(nonexistent)", true, `threw: ${e.message}`);
}
{
  const badZip = verifyInChild("dist/no-such-package-guard.zip");
  report("negative-control verify(nonexistent zip)", badZip.ok === false, `ok=${badZip.ok}`);
}

// Real checks.
const check = await runVaultCheckWithTokenContracts(folder);
report(`check(${folder})`, check?.ok === true && check?.summary?.blocking === 0,
  `ok=${check?.ok} blocking=${check?.summary?.blocking} warning=${check?.summary?.warning} verdict=${check?.agent?.verdict}`);
if (check?.issues?.length) console.log(JSON.stringify(check.issues, null, 2));

const verify = verifyInChild(zip);
report(`verify(${zip})`, verify?.ok === true,
  `ok=${verify?.ok} sha256=${verify?.sha256 ?? ""} ${verify?.message ?? ""}`);
if (expectSha256 && verify?.sha256
    && String(verify.sha256).toLowerCase() !== expectSha256.toLowerCase().replace(/^0x/, "")) {
  report("verify sha256 == expected", false, `verify=${verify.sha256} expected=${expectSha256}`);
}
if (expectSha256 || compareSource) {
  try { if (!driftCheck(zip)) failed = true; }
  catch (e) { report("drift check", false, e.message); }
}

process.exit(failed ? 1 : 0);

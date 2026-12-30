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
  const seen = new Set();
  for (let i = 0; i < args.length; i++) {
    if (!args[i].startsWith("--")) {
      // FINAL-A: stray positionals were silently ignored; only the
      // internal --child-verify <zip> form carries one.
      if (args[0] === "--child-verify" && i === 1) continue;
      if (i > 0 && known.has(args[i - 1]) && args[i - 1] !== "--drift-only"
          && args[i - 1] !== "--child-verify") continue; // flag value
      console.error(`FAIL unexpected argument ${args[i]}`); process.exit(2);
    }
    if (!known.has(args[i])) { console.error(`FAIL unknown argument ${args[i]}`); process.exit(2); }
    if (seen.has(args[i])) { console.error(`FAIL duplicate argument ${args[i]}`); process.exit(2); }
    seen.add(args[i]);
    if (args[i] !== "--drift-only" && !args[i + 1]) {
      console.error(`FAIL ${args[i]} needs a value`); process.exit(2);
    }
  }
  if (expectSha256 && !/^(0x)?[0-9a-fA-F]{64}$/.test(expectSha256)) {
    console.error("FAIL --expect-sha256 must be 64 hex chars"); process.exit(2);
  }
}

// Minimal zip reader (stored + deflate entries) for the drift check; the
// guard must not need a template checkout or an unzip dependency to prove
// zip entries equal the source tree byte for byte.
//
// BUG-HUNT-17C hardening (re-landed in FINAL-A: the 17C fix was lost
// from the local/repo copies and test_bug17_offchain regressed to
// 11 FAIL while STATUS claimed 18/18): a zip is two copies of the
// metadata (local headers + central directory) and extractors disagree
// on duplicates/traversal/CRC lies, so the verifier rejects ambiguity
// instead of guessing -- duplicate names, traversal/absolute/drive/
// backslash names, encrypted entries, zip64 sentinel sizes, multi-disk,
// trailing data after EOCD, local!=central name, CRC32 or declared-size
// mismatch, symlink entries, >512 entries, >32MB single / >64MB total
// inflated (inflate capped with maxOutputLength).
const CRC_TABLE = (() => {
  const t = new Int32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    t[n] = c;
  }
  return t;
})();
function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}
const MAX_ENTRIES = 512;
const MAX_ENTRY_BYTES = 32 * 1024 * 1024;
const MAX_TOTAL_BYTES = 64 * 1024 * 1024;
function readZipEntries(zipPath) {
  const buf = fs.readFileSync(zipPath);
  let eocd = -1;
  for (let i = buf.length - 22; i >= Math.max(0, buf.length - 22 - 65536); i--) {
    if (buf.readUInt32LE(i) === 0x06054b50) { eocd = i; break; }
  }
  if (eocd < 0) throw new Error("no zip end-of-central-directory");
  const commentLen = buf.readUInt16LE(eocd + 20);
  if (eocd + 22 + commentLen !== buf.length) throw new Error("trailing data after end-of-central-directory");
  if (buf.readUInt16LE(eocd + 4) !== 0 || buf.readUInt16LE(eocd + 6) !== 0) {
    throw new Error("multi-disk zip rejected");
  }
  const count = buf.readUInt16LE(eocd + 10);
  if (count !== buf.readUInt16LE(eocd + 8)) throw new Error("multi-disk zip rejected (entry counts differ)");
  if (count > MAX_ENTRIES) throw new Error(`too many zip entries: ${count} > ${MAX_ENTRIES}`);
  const cdSize = buf.readUInt32LE(eocd + 12);
  let off = buf.readUInt32LE(eocd + 16);
  if (off === 0xffffffff || cdSize === 0xffffffff) throw new Error("zip64 rejected");
  if (off + cdSize !== eocd) throw new Error("central directory does not end at end-of-central-directory");
  const entries = new Map();
  const seenLower = new Set(); // VERIFY low (v18): Windows case-fold dupes
  let total = 0;
  for (let n = 0; n < count; n++) {
    if (off + 46 > eocd || buf.readUInt32LE(off) !== 0x02014b50) throw new Error("bad central directory");
    const flags = buf.readUInt16LE(off + 8);
    const method = buf.readUInt16LE(off + 10);
    const crc = buf.readUInt32LE(off + 16);
    const compSize = buf.readUInt32LE(off + 20);
    const rawSize = buf.readUInt32LE(off + 24);
    const nameLen = buf.readUInt16LE(off + 28);
    const extraLen = buf.readUInt16LE(off + 30);
    const entryCommentLen = buf.readUInt16LE(off + 32);
    const diskStart = buf.readUInt16LE(off + 34);
    const extAttrs = buf.readUInt32LE(off + 38);
    const localOff = buf.readUInt32LE(off + 42);
    if (off + 46 + nameLen + extraLen + entryCommentLen > eocd) throw new Error("central directory entry overruns directory");
    const name = buf.toString("utf8", off + 46, off + 46 + nameLen);
    if (!name || name.includes("\\") || name.startsWith("/") || /^[a-zA-Z]:/.test(name)
        || name.split("/").includes("..") || name.includes("\0")) {
      throw new Error(`unsafe zip entry name ${JSON.stringify(name)}`);
    }
    if (entries.has(name)) throw new Error(`duplicate zip entry ${name}`);
    if (seenLower.has(name.toLowerCase())) {
      throw new Error(`case-insensitive duplicate zip entry ${name}`);
    }
    seenLower.add(name.toLowerCase());
    if (flags & 0x1) throw new Error(`encrypted zip entry ${name}`);
    if (diskStart !== 0) throw new Error(`multi-disk zip entry ${name}`);
    if (compSize === 0xffffffff || rawSize === 0xffffffff || localOff === 0xffffffff) {
      throw new Error(`zip64 entry rejected ${name}`);
    }
    if (rawSize > MAX_ENTRY_BYTES) throw new Error(`zip entry too large ${name}: ${rawSize} > ${MAX_ENTRY_BYTES}`);
    total += rawSize;
    if (total > MAX_TOTAL_BYTES) throw new Error(`zip inflated total too large: > ${MAX_TOTAL_BYTES}`);
    // Unix symlink entries (file-type bits in external attrs): an
    // extractor may materialise a link instead of the compared bytes.
    if (((extAttrs >>> 16) & 0o170000) === 0o120000) throw new Error(`symlink zip entry ${name}`);
    if (localOff + 30 > buf.length || buf.readUInt32LE(localOff) !== 0x04034b50) {
      throw new Error(`bad local header ${name}`);
    }
    const lFlags = buf.readUInt16LE(localOff + 6);
    const lMethod = buf.readUInt16LE(localOff + 8);
    const lNameLen = buf.readUInt16LE(localOff + 26);
    const lExtraLen = buf.readUInt16LE(localOff + 28);
    if (localOff + 30 + lNameLen + lExtraLen > buf.length) throw new Error(`bad local header ${name}`);
    const localName = buf.toString("utf8", localOff + 30, localOff + 30 + lNameLen);
    if (localName !== name) throw new Error(`local/central name mismatch: ${localName} != ${name}`);
    if (lMethod !== method || (lFlags & 0x1)) throw new Error(`local/central header mismatch ${name}`);
    // VERIFY low (v18): without a data descriptor, local CRC/sizes must
    // agree with central; extractors that trust local must not diverge.
    if (!(lFlags & 0x8)) {
      const lCrc = buf.readUInt32LE(localOff + 14);
      const lComp = buf.readUInt32LE(localOff + 18);
      const lRaw = buf.readUInt32LE(localOff + 22);
      if (lCrc !== crc || lComp !== compSize || lRaw !== rawSize) {
        throw new Error(`local/central CRC/size mismatch ${name}`);
      }
    }
    // Data-descriptor flag (bit 3) zeroes local sizes; the central
    // sizes used here are authoritative either way.
    const dataStart = localOff + 30 + lNameLen + lExtraLen;
    if (dataStart + compSize > buf.length) throw new Error(`zip entry data overruns file ${name}`);
    const comp = buf.subarray(dataStart, dataStart + compSize);
    let data;
    if (method === 0) data = Buffer.from(comp);
    else if (method === 8) {
      try {
        data = zlib.inflateRawSync(comp, { maxOutputLength: MAX_ENTRY_BYTES });
      } catch (e) {
        throw new Error(`inflate failed/oversized ${name}: ${e.message}`);
      }
    } else throw new Error(`unsupported zip method ${method} for ${name}`);
    if (data.length !== rawSize) {
      throw new Error(`zip entry size mismatch ${name}: inflated ${data.length} != declared ${rawSize}`);
    }
    if (crc32(data) !== crc) throw new Error(`zip entry CRC mismatch ${name}`);
    entries.set(name, data);
    off += 46 + nameLen + extraLen + entryCommentLen;
  }
  if (off !== eocd) throw new Error("central directory size mismatch");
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
      .flatMap((e) => {
        // VERIFY low (v18): never follow source symlinks in drift compare.
        if (e.isSymbolicLink()) throw new Error(`symlink in compare source: ${rel}${e.name}`);
        return e.isDirectory() ? walk(path.join(dir, e.name), `${rel}${e.name}/`)
          : [`${rel}${e.name}`];
      });
    const sourceNames = new Set();
    for (const rel of walk(srcDir, "")) {
      const entryName = zipPrefix + rel;
      sourceNames.add(entryName);
      const inZip = entries.get(entryName);
      const same = inZip !== undefined && inZip.equals(fs.readFileSync(path.join(srcDir, rel)));
      console.log(`${same ? "PASS" : "FAIL"} drift ${entryName} ${inZip === undefined ? "missing from zip" : same ? "== source" : "!= source (stale zip?)"}`);
      if (!same) ok = false;
    }
    // 17C: entries under the compared prefix that are not in the source
    // tree are unreviewed bytes in the shipped package. Entries outside
    // the prefix (template scaffolding) are allowed but already passed
    // the structural checks in readZipEntries. Directory entries
    // (trailing slash, zero size) carry no bytes.
    for (const [name, data] of entries) {
      if (!name.startsWith(zipPrefix) || sourceNames.has(name)) continue;
      if (name.endsWith("/") && data.length === 0) continue;
      console.log(`FAIL drift extra zip entry ${name} not in source tree`);
      ok = false;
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

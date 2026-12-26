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
//        --folder veil-vault --zip dist/veil-vault.zip
// Network: token-contract checks may need the fleet proxy env already set
// by the caller (HTTPS_PROXY); this script sets no proxy itself.
import { pathToFileURL } from "node:url";
import path from "node:path";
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

process.exit(failed ? 1 : 0);

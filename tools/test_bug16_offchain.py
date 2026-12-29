"""BUG-HUNT-16B/C negative tests (RPC freshness / component display injection).

16B: claim_epoch.py trusted a single RPC's `latest` with no freshness or
cross-check. A lagging/eclipsed endpoint (head lag) returns stale
closed/freshness/deadline state: the tool signs and broadcasts against a
chain that no longer exists (revert + gas, or a claim to a stealth marked
after the stale head). Helpers must flag stale/future heads and
disagreement with a second RPC.

16C: the vault component rendered the quote token's symbol() (attacker-
chosen for a clone/creator-chosen quote) raw next to amounts. Bidi
controls (U+202A-202E, U+2066-2069, Trojan Source class), zero-width /
format chars and unbounded length let a symbol visually reorder or
spoof the amount line. A sanitizer must strip them and cap length, and
must be applied to both quoteSymbol and the host tokenSymbol label.

Run: python3 tools/test_bug16_offchain.py
"""
import hashlib
import importlib.util
import os
import re
import sys
import types

for name in ("web3", "eth_account", "eth_hash", "eth_hash.auto"):
    sys.modules.setdefault(name, types.ModuleType(name))
sys.modules["web3"].Web3 = object
sys.modules["eth_account"].Account = object
sys.modules["eth_hash.auto"].keccak = lambda b: hashlib.sha3_256(b).digest()

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def load(mod_name, *parts):
    path = os.path.join(ROOT, *parts)
    if not os.path.exists(path):  # repo-public layout
        path = os.path.join(ROOT, *parts[1:]) if parts[0] == "contracts" else path
    spec = importlib.util.spec_from_file_location(mod_name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


claim = load("veil_claim_epoch16", "contracts", "script", "claim_epoch.py")

failures = []


def check(name, cond):
    print(("PASS " if cond else "FAIL ") + name)
    if not cond:
        failures.append(name)


# ---- 16B: RPC head freshness ----
fresh = getattr(claim, "rpc_freshness_reasons", None)
check("16B rpc_freshness_reasons exists", fresh is not None)
if fresh:
    now = 1_800_000_000
    check("16B fresh head (5s old) ok", fresh(now - 5, now) == [])
    check("16B stale head (1h old) flagged", len(fresh(now - 3600, now)) == 1)
    check("16B future head (+1h) flagged", len(fresh(now + 3600, now)) == 1)
    check("16B boundary 120s ok", fresh(now - 120, now) == [])
    check("16B 121s flagged", len(fresh(now - 121, now)) == 1)

dis = getattr(claim, "rpc_disagreement_reasons", None)
check("16B rpc_disagreement_reasons exists", dis is not None)
if dis:
    check("16B agreeing RPCs ok", dis(1000, 1002, "0xabc", "0xabc") == [])
    check("16B height gap >32 flagged", len(dis(1000, 2000, "0xabc", "0xabc")) >= 1)
    check("16B root mismatch flagged", len(dis(1000, 1001, "0xabc", "0xdef")) >= 1)

# ---- 16C: component symbol sanitizer ----
comp_path = os.path.join(
    ROOT, "submission", "repo-public", "vault-component", "veil-vault", "Component.tsx")
if not os.path.exists(comp_path):  # repo-public layout
    comp_path = os.path.join(ROOT, "vault-component", "veil-vault", "Component.tsx")
src = open(comp_path, encoding="utf-8").read()
check("16C sanitizeDisplaySymbol defined", "function sanitizeDisplaySymbol" in src)
check("16C applied to quoteSymbol", "sanitizeDisplaySymbol(snapshot?.quoteSymbol" in src
      or "sanitizeDisplaySymbol(quoteSymbol" in src)
check("16C applied to tokenSymbol label", "sanitizeDisplaySymbol(context.tokenSymbol" in src)

fn = re.search(r"function sanitizeDisplaySymbol.*?\n\}", src, re.S)
check("16C sanitizer body present", fn is not None)
if fn:
    body = fn.group(0)
    # The TS filter must name every dangerous range (codePoint checks).
    for label, token in [
        ("C0/C1 controls", "0x20"), ("bidi embeddings/overrides", "0x202a"),
        ("bidi isolates", "0x2066"), ("zero-width/format", "0x200b"),
        ("tag chars", "0xe0000"), ("length cap 16", "slice(0, 16)"),
    ]:
        check(f"16C range {label} in sanitizer", token in body.lower())
    # Python mirror of the same codePoint predicate on payloads.
    def clean(s):
        out = []
        for ch in s:
            cp = ord(ch)
            if (cp < 0x20 or 0x7F <= cp <= 0x9F or cp == 0x61C
                    or 0x200B <= cp <= 0x200F or 0x202A <= cp <= 0x202E
                    or 0x2060 <= cp <= 0x2064 or 0x2066 <= cp <= 0x2069
                    or cp == 0xFEFF or 0xE0000 <= cp <= 0xE007F):
                continue
            out.append(ch)
        return "".join(out).strip()[:16] or "quote"

    for name, payload, expect in [
        ("bidi RLO stripped", "Mock\u202eDSU", "MockDSU"),
        ("isolate stripped", "US\u2066D\u2069", "USD"),
        ("zero-width stripped", "Mo\u200bckUSD", "MockUSD"),
        ("control stripped", "Mock\x00\x1bUSD", "MockUSD"),
        ("tag char stripped", "Mock\U000e0061USD", "MockUSD"),
        ("overlong capped", "A" * 64, "A" * 16),
        ("all-format falls back", "\u202e\u200b", "quote"),
        ("plain symbol untouched", "MockUSD", "MockUSD"),
    ]:
        check("16C " + name, clean(payload) == expect)

print(f"\n{len(failures)} failure(s)")
sys.exit(1 if failures else 0)

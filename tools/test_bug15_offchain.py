"""BUG-HUNT-15B/C negative tests (off-chain marking / leaf padding).

15B: claim_epoch.py freshness gate must see ERC20 dust marking, not only
native balance/nonce/code: a stealth marked with 1 wei of the quote (or
tax) token has nonce 0, native balance 0, no code, and previously passed
the gate, so the claim would land on a marked address and link it. The
ephemeral's own history (nonce/balances) must be gated too: an ephemeral
funded from the holder wallet names the funder in its history the moment
claim calldata reveals it.

15C: build_epoch.py must refuse unclaimable leaves: an ephemeral in the
precompile range (<0x100, no key can sign) or equal to a reserved role
address (operator/guardian/launcher/token/quote/factory -- claim()
reverts StealthNotFresh for role ephemerals) previously counted toward
leafCount and the anonymity set while being unable to ever claim,
padding the set and locking its share of the epoch budget.

Run: python3 tools/test_bug15_offchain.py
"""
import hashlib
import importlib.util
import os
import sys
import types

# Stub chain deps (helpers under test are pure logic). keccak stub is
# deterministic-only; leaf/root values are not asserted against chain.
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


claim = load("veil_claim_epoch", "contracts", "script", "claim_epoch.py")
build_epoch = load("veil_build_epoch", "tools", "build_epoch.py")

failures = []


def check(label, cond):
    print(("PASS " if cond else "FAIL ") + label)
    if not cond:
        failures.append(label)


# ---- 15B: freshness helper ----
fn = getattr(claim, "freshness_reasons", None)
check("15B freshness_reasons helper exists", fn is not None)
if fn is not None:
    check("15B fresh stealth passes", fn(0, 0, 0, [0, 0]) == [])
    check("15B ERC20 quote dust marked", fn(0, 0, 0, [1, 0]) != [])
    check("15B ERC20 tax dust marked", fn(0, 0, 0, [0, 1]) != [])
    check("15B native dust marked", fn(0, 0, 1, []) != [])
    check("15B nonce history marked", fn(0, 1, 0, []) != [])
    check("15B code marked", fn(23, 0, 0, []) != [])

# ---- 15C: builder refuses unclaimable leaves ----
VAULT = "0x" + "11" * 20
OPERATOR = "0x" + "22" * 20


def make_input(ephemeral_override=None, reserved=None):
    holders, ephemerals = [], []
    for i in range(16):
        holder = "0x%040x" % (0x1000 + i)
        eph = "0x%040x" % (0x2000 + i)
        holders.append({"address": holder, "twab": "100", "funder": "0x" + "00" * 20, "fresh": False})
        ephemerals.append({"holder": holder, "ephemeral": eph})
    if ephemeral_override is not None:
        ephemerals[0]["ephemeral"] = ephemeral_override
    inp = {
        "chainId": 97, "vault": VAULT, "epochId": 1, "snapshotBlock": 1,
        "threshold": "10", "ruleVersion": "veil-eligibility-v1",
        "holders": holders, "ephemerals": ephemerals,
    }
    if reserved is not None:
        inp["reservedAddresses"] = reserved
    return inp


def build_rejects(inp):
    try:
        build_epoch.build(inp)
        return False
    except ValueError:
        return True


check("15C baseline epoch builds", not build_rejects(make_input()))
check("15C precompile ephemeral rejected",
      build_rejects(make_input(ephemeral_override="0x" + "00" * 19 + "70")))
check("15C reserved-role ephemeral rejected",
      build_rejects(make_input(ephemeral_override=OPERATOR, reserved=[OPERATOR])))
out = build_epoch.build(make_input(reserved=[OPERATOR]))
check("15C reserved list published in output",
      out.get("reservedAddresses") == [OPERATOR])
out2 = build_epoch.build(make_input(reserved=["0x" + "33" * 20]))
check("15C reserved list pinned by inputHash", out["inputHash"] != out2["inputHash"])

print(f"{'FAIL' if failures else 'PASS'}: {len(failures)} failure(s)")
sys.exit(1 if failures else 0)

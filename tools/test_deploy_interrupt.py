"""BUG-HUNT-14B/C negative tests for contracts/script/deploy.py.

Interrupt/idempotency: a crash after broadcast but before receipt must
leave a pending checkpoint so a rerun is blocked instead of silently
double-deploying; previous deploy-output/epoch-leaves must be archived,
never clobbered. Time source: swap deadline must come from chain time,
not the local clock. Run: python3 tools/test_deploy_interrupt.py
"""
import importlib.util
import json
import os
import sys
import tempfile
import types

# deploy.py imports web3/eth_* at module top; stub them (helpers under
# test are pure file/time logic and must not need a chain).
for name in ("web3", "eth_account", "eth_keys", "eth_hash", "eth_hash.auto"):
    sys.modules.setdefault(name, types.ModuleType(name))
sys.modules["web3"].Web3 = object
sys.modules["eth_account"].Account = object
sys.modules["eth_keys"].keys = types.SimpleNamespace()
sys.modules["eth_hash.auto"].keccak = lambda b: b"\x00" * 32

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEPLOY = next(
    (c for c in (os.path.join(ROOT, "contracts", "script", "deploy.py"),
                 os.path.join(ROOT, "script", "deploy.py")) if os.path.exists(c)),
    os.path.join(ROOT, "contracts", "script", "deploy.py"))
spec = importlib.util.spec_from_file_location("veil_deploy", DEPLOY)
deploy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(deploy)

failures = []


def check(label, cond):
    print(("PASS " if cond else "FAIL ") + label)
    if not cond:
        failures.append(label)


with tempfile.TemporaryDirectory() as td:
    # archive_if_exists: moves, preserves content, second call is None.
    p = os.path.join(td, "epoch-leaves.json")
    with open(p, "w") as f:
        json.dump({"root": "0xabc"}, f)
    arch = deploy.archive_if_exists(p)
    check("archive returns path", bool(arch) and os.path.exists(arch))
    check("archive preserves content",
          arch and json.load(open(arch)) == {"root": "0xabc"})
    check("archive removes original", not os.path.exists(p))
    check("archive missing is None", deploy.archive_if_exists(p) is None)

    # checkpoint_pending: pending tx record is on disk before broadcast.
    out_path = os.path.join(td, "deploy-output.json")
    out = {}
    deploy.checkpoint_pending(out, "deploy_vault_factory", "0xdeadbeef", out_path)
    saved = json.load(open(out_path))
    check("pending checkpoint written",
          saved.get("deploy_vault_factory") == {"tx": "0xdeadbeef", "pending": True})
    check("pending blocks rerun", deploy.prev_deployment_blocking(saved) is True)
    check("empty output does not block", deploy.prev_deployment_blocking({}) is False)
    check("completed blocks rerun",
          deploy.prev_deployment_blocking({"vault": "0x1", "open_epoch": {"tx": "0x2", "status": 1}}) is True)

    # chain_deadline: chain timestamp + window, local clock irrelevant.
    class FakeEth:
        def get_block(self, tag):
            assert tag == "latest"
            return {"timestamp": 1_800_000_000}
    fake = types.SimpleNamespace(eth=FakeEth())
    check("deadline from chain time", deploy.chain_deadline(fake) == 1_800_000_000 + 3600)

# Source-order guards: pending checkpoint precedes broadcast in send();
# epoch-leaves archived before overwrite; no local-clock swap deadline.
src = open(DEPLOY, encoding="utf-8").read()
send_body = src[src.index("def send("):src.index("def deploy(")]
check("send checkpoints pending before broadcast",
      "checkpoint_pending" in send_body
      and send_body.index("checkpoint_pending") < send_body.index("send_raw_transaction"))
check("epoch-leaves archived before overwrite",
      "archive_if_exists" in src and src.index("archive_if_exists(os.path.join(BASE, \"epoch-leaves.json\")")
      < src.index("atomic_write_json(os.path.join(BASE, \"epoch-leaves.json\")"))
check("no local-clock swap deadline", "deadline = int(time.time())" not in src)
check("deploy argv guard before chain access (VERIFY S1)",
      "deploy.py takes no arguments" in src
      and src.index("sys.argv[1:]") < src.index("Web3(Web3.HTTPProvider"))
check("open_epoch pending checkpoint before broadcast",
      src.index("checkpoint_pending(OUT, \"open_epoch\"") < src.rindex("send_raw_transaction"))

# DEEP3 E1: estimateGas x1.2 root fix. Negative controls: the v19
# factory estimate (7,112,029) exceeded the old 7,000,000 literal and
# OOG'd; the margined limit must clear it. Absurd/over-cap estimates
# and a reverting estimate must fail closed, never fall back to a
# literal.
check("E1 margin clears v19 factory estimate",
      deploy.gas_with_margin(7_112_029) == 8_534_435
      and deploy.gas_with_margin(7_112_029) > 7_112_029 > 7_000_000)
check("E1 floor respected", deploy.gas_with_margin(100_000, floor=500_000) == 500_000)
for bad in (0, -1, True, 20_000_000):
    try:
        deploy.gas_with_margin(bad)
        check(f"E1 bad estimate {bad!r} rejected", False)
    except ValueError:
        check(f"E1 bad estimate {bad!r} rejected", True)


class _EstEth:
    def __init__(self, value=None, exc=None):
        self.value, self.exc, self.seen = value, exc, None

    def estimate_gas(self, tx):
        self.seen = tx
        if self.exc:
            raise self.exc
        return self.value


fake = types.SimpleNamespace(eth=_EstEth(7_112_029))
check("E1 estimate_gas_limit margins and strips hint",
      deploy.estimate_gas_limit(fake, {"from": "0x0", "gas": 7_800_000},
                                "deploy_vault_factory") == 8_534_435
      and "gas" not in fake.eth.seen)
fake = types.SimpleNamespace(eth=_EstEth(exc=RuntimeError("execution reverted")))
try:
    deploy.estimate_gas_limit(fake, {"from": "0x0", "gas": 7_800_000}, "x")
    check("E1 reverting estimate BLOCKED pre-broadcast", False)
except SystemExit as exc:
    check("E1 reverting estimate BLOCKED pre-broadcast",
          "BLOCKED" in str(exc) and "estimate_gas failed" in str(exc))
check("E1 send estimates before signing/checkpoint",
      send_body.index("estimate_gas_limit") < send_body.index("sign_transaction")
      < send_body.index("checkpoint_pending"))
check("E1 open_epoch estimates before signing",
      src.index('estimate_gas_limit(w3, tx, "open_epoch")')
      < src.index("operator_acct.sign_transaction"))

print(f"{'FAIL' if failures else 'PASS'}: {len(failures)} failure(s)")
sys.exit(1 if failures else 0)

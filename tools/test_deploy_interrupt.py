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

print(f"{'FAIL' if failures else 'PASS'}: {len(failures)} failure(s)")
sys.exit(1 if failures else 0)

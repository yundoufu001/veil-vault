"""VeilVault BNB Testnet (chain 97) end-to-end deployment.

Reads the testnet-only wallet key from
contracts/secrets/testnet-wallet.txt (never printed; keep it local),
deploys the factories, creates a Launcher through the real Portal,
launches with a MockUSD quote, trades to generate tax, dispatches it
into VeilVault and opens an epoch. It does not claim: the stealth claim
is a separate step after the 1-day challenge period.

Preflight requires >= 20M gas at current gas price (0.1 gwei floor)
+ the 0.005 tBNB salt-lock fee. GUARDIAN below is Flap's guardian
address: a reproduction deployment gives upgrade/veto power to that
address, not to the deployer — edit it first if that is not intended.
Direct connection only: proxy env vars are stripped below.
"""
import json
import os
import re
import sys
import tempfile
import time

for var in ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "all_proxy"):
    os.environ.pop(var, None)

from eth_account import Account
from eth_keys import keys as eth_keys
from eth_hash.auto import keccak
from web3 import Web3

RPC = os.environ.get("VEIL_RPC", "https://data-seed-prebsc-1-s1.binance.org:8545")
PORTAL = "0x000042108465206185A077Edc3F3fd2b49060000"
GUARDIAN = "0x00004d58290854c5E9880F4b5B1993c6Ad8b0000"
MOCK_USD = "0x190C989D5665a0e404B444b53CAE9AbCfb600157"
V2_ROUTER = "0xc9D63ddCB9549578057EAB6A83a543DdFEE2b8c3"
# Committed salt was consumed by an earlier deployment; a rerun must mine a
# fresh one (script/mine_salt.py) and pass it via VEIL_SALT (hex, no 0x).
_SALT_RAW = os.environ.get(
    "VEIL_SALT", "775e19aa64230e286b6dd4361c07c3dbcfc1c7d42668ef00377d1e473ca9332c")
try:
    # mine_salt.py prints salt=0x...; accept that form verbatim (BUG-HUNT-12B:
    # bytes.fromhex crashed on the 0x prefix at import time).
    SALT = bytes.fromhex(_SALT_RAW.strip().removeprefix("0x").removeprefix("0X"))
except ValueError:
    SALT = b""  # validated in main() before any paid tx
TARGET = 1600 * 10**18  # half pools (800 MockUSD clears $750 floor), half contributor buy
OPERATOR = os.environ.get("VEIL_OPERATOR", "")  # must differ from creator; set on PC
META_CID = os.environ.get("VEIL_META_CID", "").strip()  # required: real uploaded CID

BASE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = {}

# Unified dataHash (veil-datahash-v1, 2026-12-27): the demo epoch uses the
# SAME definition as tools/build_epoch.py -- there is no demo-only encoding
# any more (pre-v9 demo epochs such as v8 used keccak of the sorted
# leaf-hex JSON list without 0x; those are legacy, see
# tools/verify_datahash.py). Definition:
#   dataHash = keccak256(canonical JSON of
#     {"epochId": int, "leafCount": int,
#      "leaves": ["0x<64 lowercase hex>", ...] sorted ascending,
#      "ruleVersion": str})
# Canonical JSON = json.dumps(obj, sort_keys=True, separators=(",", ":"),
# ensure_ascii=False).encode("utf-8").
# The demo ruleVersion below is deliberately distinct from any eligibility
# rule version: demo leaves are deployer-generated, not snapshot-qualified
# holders, and the published epoch-leaves file says so (demo: true,
# inputHash: null -- there is no eligibility input to hash).
DATA_HASH_DEFINITION = (
    "veil-datahash-v1: keccak256(canonical JSON "
    "{epochId,leafCount,leaves(sorted,0x-lowercase),ruleVersion}; "
    "sort_keys, separators=(',',':'), utf-8)"
)
DEMO_RULE_VERSION = "veil-demo-deployer-generated-v1"



def _strict_object(pairs):
    """BUG-HUNT-17B: duplicate JSON keys are a parser differential
    (RFC 8259: behaviour unpredictable; Python last-wins, other parsers
    first-wins/reject). deploy-output/key files must not carry two
    meanings for vault/epoch/key. Checkpoint/deploy-output/key files
    are parsed strictly."""
    obj = {}
    for k, v in pairs:
        if k in obj:
            raise ValueError(f"duplicate JSON key {k!r}")
        obj[k] = v
    return obj


def _check_depth(obj, max_depth=100):
    """Iterative depth bound: deeply nested JSON must be a clean
    rejection, not a RecursionError traceback in a later walk."""
    stack = [(obj, 0)]
    while stack:
        cur, depth = stack.pop()
        if depth > max_depth:
            raise ValueError(f"JSON nesting deeper than {max_depth}")
        if isinstance(cur, dict):
            stack.extend((v, depth + 1) for v in cur.values())
        elif isinstance(cur, list):
            stack.extend((v, depth + 1) for v in cur)
    return obj


def load_json_strict(path, max_bytes=16 * 1024 * 1024):
    if os.path.getsize(path) > max_bytes:
        raise ValueError(f"file exceeds {max_bytes} bytes: {path}")
    with open(path, encoding="utf-8") as f:
        return _check_depth(json.load(
            f, object_pairs_hook=_strict_object,
            parse_constant=lambda name: (_ for _ in ()).throw(
                ValueError(f"non-JSON constant {name}"))))


def _compute_data_hash_fallback(epoch_id, leaves, rule_version):
    """Byte-identical copy of tools/build_epoch.py compute_data_hash, used
    only when that file is not present next to this deployment tree (the
    PC deploy layout may not carry tools/). tools/verify_datahash.py
    --self-test extracts this function and asserts it agrees with the
    shared implementation, so the copy cannot silently drift."""
    if isinstance(epoch_id, bool) or not isinstance(epoch_id, int) or epoch_id <= 0:
        raise ValueError("epochId must be a positive integer")
    if not isinstance(rule_version, str) or not rule_version or len(rule_version) > 128:
        raise ValueError("ruleVersion must be a non-empty string (<=128 chars)")

    def _normalise_leaf(x):
        if isinstance(x, (bytes, bytearray)):
            if len(x) != 32:
                raise ValueError(f"leaf must be 32 bytes, got {len(x)}")
            return "0x" + bytes(x).hex()
        if not isinstance(x, str):
            raise ValueError(f"leaf must be a hex string, got {type(x).__name__}")
        s = x.strip().lower().removeprefix("0x")
        if not re.fullmatch(r"[0-9a-f]{64}", s):
            raise ValueError("leaf hex must be exactly 64 hex chars")
        return "0x" + s

    normalised = sorted(_normalise_leaf(x) for x in leaves)
    if not normalised:
        raise ValueError("no leaves")
    if len(set(normalised)) != len(normalised):
        raise ValueError("duplicate leaves")
    payload = {
        "epochId": epoch_id,
        "leafCount": len(normalised),
        "leaves": normalised,
        "ruleVersion": rule_version,
    }
    canonical = json.dumps(
        payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False
    ).encode("utf-8")
    return keccak(canonical)


def _load_compute_data_hash():
    """Prefer the shared implementation in tools/build_epoch.py (same
    function object the eligibility builder uses); fall back to the
    identical copy above if tools/ is absent in this layout."""
    candidates = [os.path.join(os.path.dirname(BASE), "tools", "build_epoch.py"),
                  os.path.join(BASE, "tools", "build_epoch.py")]  # PC layout
    path = next((c for c in candidates if os.path.isfile(c)), candidates[0])
    if os.path.isfile(path):
        try:
            import importlib.util
            spec = importlib.util.spec_from_file_location("veil_build_epoch", path)
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            return module.compute_data_hash
        except Exception as exc:  # never fail a paid deployment over this
            print(f"shared build_epoch.py not loadable ({exc}); "
                  "using identical local dataHash implementation")
    return _compute_data_hash_fallback


compute_data_hash = _load_compute_data_hash()


def artifact(name):
    import glob
    hits = glob.glob(os.path.join(BASE, "out", "*", f"{name}.json"))
    if not hits:
        sys.exit(f"BLOCKED: artifact {name} not found under out/")
    # Prefer the grouped source file (VeilFactories.sol) over stale per-contract dirs.
    hits.sort(key=lambda h: (0 if "VeilFactories" in h or "VeilVault.sol" in h or "VeilLauncher.sol" in h else 1, h))
    # Stale-bytecode guard: deploying an artifact older than the sources
    # silently ships the previous version (forge build forgotten after a
    # source sync). Rebuild instead of guessing.
    src_dir = os.path.join(BASE, "src")
    if os.path.isdir(src_dir):
        newest_src = max((os.path.getmtime(os.path.join(src_dir, f))
                          for f in os.listdir(src_dir) if f.endswith(".sol")),
                         default=0)
        if newest_src > os.path.getmtime(hits[0]) + 2:
            sys.exit(f"BLOCKED: artifact {hits[0]} is older than contracts/src; "
                     "run forge build so the deployed bytecode matches the source")
    with open(hits[0]) as f:
        art = json.load(f, object_pairs_hook=_strict_object,
                        parse_constant=lambda name: (_ for _ in ()).throw(ValueError(f'non-JSON constant {name}')))
    bytecode = (art.get("bytecode") or {}).get("object") or ""
    if not isinstance(art.get("abi"), list) or not re.fullmatch(r"0x[0-9a-fA-F]+", bytecode):
        sys.exit(f"BLOCKED: artifact {hits[0]} lacks a usable abi/bytecode; run forge build")
    return art


def load_key():
    path = os.path.join(BASE, "secrets", "testnet-wallet.txt")
    text = open(path).read()
    m = re.search(r"Private key:\s*(0x[0-9a-fA-F]{64})", text)
    if not m:
        sys.exit("BLOCKED: testnet wallet key not found in secrets/testnet-wallet.txt")
    return m.group(1)


def atomic_write_json(path, obj, mode=0o644):
    """Tmp+fsync+replace (BUG-HUNT-12B: checkpoint files were truncated
    in place after every paid tx; a crash mid-write lost the addresses
    already paid for)."""
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".veil-tmp-")
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(obj, f, indent=2)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def archive_if_exists(path):
    """Move an existing checkpoint/leaf file aside (BUG-HUNT-14B):
    overwriting deploy-output.json / epoch-leaves.json destroys the
    only record of a deployment/epoch already paid for. Returns the
    archive path or None."""
    if not os.path.exists(path):
        return None
    # FINAL-A: second-resolution suffix collided on same-second reruns
    # and os.replace silently destroyed the previous archive.
    archive = path + f".bak-{time.time_ns()}"
    while os.path.exists(archive):
        archive += "-x"
    os.replace(path, archive)
    print(f"archived previous {os.path.basename(path)} to {archive}")
    return archive


def prev_deployment_blocking(prev):
    """True if a previous deploy-output records any broadcast tx
    (completed or merely pending): rerunning would double-deploy."""
    return isinstance(prev, dict) and any(
        isinstance(v, dict) and v.get("tx") for v in prev.values())


def checkpoint_pending(out, label, tx_hash, path):
    """Record a signed tx BEFORE broadcast (BUG-HUNT-14B): a crash or
    receipt-wait timeout after send_raw_transaction previously left no
    record of the paid tx, the rerun guard saw no deployment, and a
    rerun redeployed everything (orphaning the first run, reusing the
    consumed salt). Pending record makes the rerun guard block."""
    out[label] = {"tx": tx_hash, "pending": True}
    atomic_write_json(path, out)


def chain_deadline(w3, seconds=3600):
    """Swap deadline from chain time (BUG-HUNT-14C), not the local
    clock: a PC clock behind chain time by >1h made every trade swap
    revert after the launch was already paid for."""
    return int(w3.eth.get_block("latest")["timestamp"]) + seconds


def select_denomination(revenue):
    """Largest standard denomination whose 16-leaf budget fits the 25%
    epoch cap (budget <= revenue/4  <=>  denomination*64 <= revenue),
    down to the contract floor of 0.001 quote units (18-decimal quote).
    FINAL-A: tiers previously stopped at 0.1, blocking small-revenue
    demo epochs the contract would accept."""
    for d in (5*10**18, 2*10**18, 10**18, 5*10**17, 2*10**17, 10**17,
              5*10**16, 2*10**16, 10**16, 5*10**15, 2*10**15, 10**15):
        if d * 64 <= revenue:
            return d
    return None


def capped_gas_price(w3):
    # BUG-HUNT-12B: RPC-quoted gasPrice was unbounded in deploy (claim
    # already capped at 50 gwei); a lying RPC could burn the balance.
    return min(max(w3.eth.gas_price, 100_000_000), 50_000_000_000)


# DEEP3 E1 root fix (deployed in v20, 2026-12-30): factory
# gas limits were literals (7.0M, then blindly raised to 7.8M after the
# v19 first attempt OOG'd at exactly the cap; estimate was 7,112,029).
# Bytecode grows every fix round, so any literal is a future OOG.
# Every paid tx now estimates first and sends estimate x 1.2, floored
# at the caller's hint and capped so a lying RPC cannot inflate the
# limit without bound. An estimate that reverts fails closed BEFORE
# broadcast/checkpoint (the tx would revert anyway; no gas burned).
GAS_MARGIN_NUM, GAS_MARGIN_DEN = 6, 5  # x1.2
GAS_LIMIT_CAP = 15_000_000


def gas_with_margin(estimate, floor=0):
    """Pure: limit = max(floor, ceil(estimate * 1.2)), capped.

    Raises ValueError on a non-positive/absurd estimate or when the
    margined limit would exceed GAS_LIMIT_CAP (fail closed rather
    than send a limit known to be under the estimate)."""
    if isinstance(estimate, bool) or not isinstance(estimate, int) or estimate <= 0:
        raise ValueError(f"gas estimate must be a positive int, got {estimate!r}")
    limit = max(floor, -(-estimate * GAS_MARGIN_NUM // GAS_MARGIN_DEN))
    if limit > GAS_LIMIT_CAP:
        raise ValueError(
            f"gas estimate {estimate} x1.2 = {limit} exceeds cap "
            f"{GAS_LIMIT_CAP}; refusing to broadcast")
    return limit


def estimate_gas_limit(w3, tx, label):
    """estimateGas x margin for a fully-built tx dict (floor = any
    gas hint already in tx). SystemExit BLOCKED on estimate failure."""
    floor = tx.get("gas") or 0
    probe = {k: v for k, v in tx.items() if k != "gas"}
    try:
        estimate = w3.eth.estimate_gas(probe)
    except Exception as exc:
        sys.exit(f"BLOCKED: {label} estimate_gas failed before broadcast "
                 f"({exc}); the tx would revert or the RPC is lying")
    try:
        limit = gas_with_margin(estimate, floor)
    except ValueError as exc:
        sys.exit(f"BLOCKED: {label}: {exc}")
    print(f"{label}: estimateGas={estimate} limit={limit}")
    return limit


def main():
    # BUG-HUNT-VERIFY S1: deploy takes no arguments. A stray flag
    # (--dry-run/--help typo) must never fall through to a paid
    # deployment, same guard claim_epoch.py got in FINAL-A.
    if sys.argv[1:]:
        sys.exit(f"BLOCKED: deploy.py takes no arguments, got {sys.argv[1:]!r}; "
                 "there is no --dry-run mode")
    w3 = Web3(Web3.HTTPProvider(RPC, request_kwargs={"timeout": 30}))
    try:
        from web3.middleware import ExtraDataToPOAMiddleware
        w3.middleware_onion.inject(ExtraDataToPOAMiddleware, layer=0)
    except ImportError:
        from web3.middleware import geth_poa_middleware
        w3.middleware_onion.inject(geth_poa_middleware, layer=0)
    if w3.eth.chain_id != 97:  # explicit, not assert: python -O strips asserts
        sys.exit(f"BLOCKED: RPC chain_id {w3.eth.chain_id} != 97; refusing to deploy")
    if len(META_CID) > 512:  # on-chain meta cap (17A); fail before paid txs
        sys.exit("BLOCKED: VEIL_META_CID exceeds the 512-byte on-chain meta cap")
    if not META_CID or META_CID == "bafkrei-veil-demo" or not re.fullmatch(
            r"(bafkrei[a-z2-7]{52}|bafy[a-z2-7]{50,}|Qm[1-9A-HJ-NP-Za-km-z]{44})", META_CID):
        sys.exit("BLOCKED: set VEIL_META_CID to a real uploaded metadata CID "
                 "(the old default was a placeholder, not a CID)")
    if not os.environ.get("VEIL_SALT"):
        sys.exit("BLOCKED: set VEIL_SALT to a freshly mined salt "
                 "(the committed salt was already consumed by an earlier deployment)")
    if SALT == bytes(32):
        sys.exit("BLOCKED: VEIL_SALT is zero; the launcher rejects a zero salt")
    if len(SALT) != 32:
        sys.exit(f"BLOCKED: VEIL_SALT must be 32 bytes of hex (mine_salt.py output), "
                 f"got {len(SALT)} bytes")
    # Rerun guard (BUG-HUNT-12B): a second deploy.py run used to redeploy
    # everything from scratch, burning tBNB and orphaning the previous
    # deployment's checkpoint. Resume scripts handle partial runs.
    prev_output = os.path.join(BASE, "deploy-output.json")
    if os.path.exists(prev_output):
        try:
            prev = load_json_strict(prev_output)
        except (ValueError, OSError) as exc:
            # FINAL-A: an unparseable checkpoint used to read as "no
            # deployment" and the first checkpoint overwrote it --
            # double-deploy + destroyed record. Fail closed; forcing
            # archives the corrupt file for inspection.
            if os.environ.get("VEIL_FORCE_NEW_DEPLOY") != "1":
                sys.exit(f"BLOCKED: deploy-output.json exists but is unreadable "
                         f"({exc}); it may record a paid deployment. Inspect/"
                         "archive it, or set VEIL_FORCE_NEW_DEPLOY=1 to archive "
                         "and deploy fresh")
            archive_if_exists(prev_output)
            prev = {}
        if prev_deployment_blocking(prev):
            if os.environ.get("VEIL_FORCE_NEW_DEPLOY") != "1":
                pending = [k for k, v in prev.items()
                           if isinstance(v, dict) and v.get("pending")]
                sys.exit("BLOCKED: deploy-output.json already records a deployment "
                         f"(vault={prev.get('vault')}"
                         + (f", PENDING txs {pending}: a previous run crashed after "
                            "broadcast; check those receipts on-chain and resume, "
                            "do not redeploy" if pending else "")
                         + "); archive it (and epoch-leaves.json) explicitly, or set "
                         "VEIL_FORCE_NEW_DEPLOY=1, before deploying again")
            # Forced new deploy: archive, never clobber, the old record
            # (the first checkpoint of this run used to overwrite it
            # before any tx of this run had landed).
            archive_if_exists(prev_output)
    acct = Account.from_key(load_key())
    me = acct.address
    balance = w3.eth.get_balance(me)
    print(f"deployer={me} balance={balance / 1e18:.6f} tBNB")
    # Preflight before the first paid tx: secrets dir must exist (key writes
    # used to crash after paid txs), artifacts must exist, and the balance
    # must cover the observed ~18M gas + salt fee at current gas price.
    os.makedirs(os.path.join(BASE, "secrets"), mode=0o700, exist_ok=True)
    for name in ("VeilVaultFactory", "VeilLauncherFactory", "VeilLauncher", "VeilVault"):
        artifact(name)
    need = 20_000_000 * capped_gas_price(w3) + 5 * 10**15
    if balance < need:
        sys.exit(f"BLOCKED: need >= {need / 1e18:.4f} tBNB at current gas price "
                 f"(~20M gas + 0.005 salt-lock fee), have {balance / 1e18:.4f}")

    # Resolve + validate the operator BEFORE any paid tx (BUG-HUNT-12B:
    # operator==creator / operator==guardian used to surface only after
    # the factories were deployed and MockUSD minted). The operator key
    # file is written atomically at 0600 -- it previously used a plain
    # open("w") at umask permissions, i.e. a world-readable private key.
    op_path = os.path.join(BASE, "secrets", "operator-key.json")
    if os.path.exists(op_path):
        try:
            os.chmod(op_path, 0o600)
        except OSError:
            pass
        try:
            operator_acct = Account.from_key(load_json_strict(op_path)["key"])
        except Exception as exc:
            sys.exit(f"BLOCKED: secrets/operator-key.json unreadable ({exc}); "
                     "fix or archive it before deploying")
    else:
        operator_acct = Account.create()
        atomic_write_json(op_path, {"address": operator_acct.address,
                                    "key": operator_acct.key.hex()}, mode=0o600)
    operator_addr = OPERATOR or operator_acct.address
    if operator_addr.lower() != operator_acct.address.lower():
        sys.exit("BLOCKED: VEIL_OPERATOR does not match secrets/operator-key.json; "
                 "openEpoch is signed with that file and would fail after launch")
    for role, addr in (("creator/deployer", me), ("guardian", GUARDIAN),
                       ("portal", PORTAL), ("quote token", MOCK_USD),
                       ("router", V2_ROUTER)):
        if operator_addr.lower() == addr.lower():
            sys.exit(f"BLOCKED: operator must differ from {role} ({addr})")

    nonce = w3.eth.get_transaction_count(me)

    def send(tx, label):
        nonlocal nonce
        tx["nonce"] = nonce
        tx["chainId"] = 97
        tx.pop("maxFeePerGas", None)
        tx.pop("maxPriorityFeePerGas", None)
        tx.setdefault("gasPrice", capped_gas_price(w3))
        # DEEP3 E1: estimate x1.2 (tx["gas"] hint is only a floor).
        tx["gas"] = estimate_gas_limit(w3, tx, label)
        signed = acct.sign_transaction(tx)
        checkpoint_pending(OUT, label, signed.hash.hex(),
                           os.path.join(BASE, "deploy-output.json"))
        h = w3.eth.send_raw_transaction(signed.raw_transaction)
        receipt = w3.eth.wait_for_transaction_receipt(h, timeout=180)
        nonce += 1
        OUT[label] = {"tx": h.hex(), "gasUsed": receipt.gasUsed, "status": receipt.status}
        # Checkpoint after every tx: a mid-run failure must not lose the
        # addresses/txs already paid for (OUT used to be written only at end).
        atomic_write_json(os.path.join(BASE, "deploy-output.json"), OUT)
        print(f"{label}: tx={h.hex()} gas={receipt.gasUsed} status={receipt.status}")
        if receipt.status != 1:
            sys.exit(f"FAILED: {label} reverted")
        return receipt

    def deploy(name, args, label):
        art = artifact(name)
        contract = w3.eth.contract(abi=art["abi"], bytecode=art["bytecode"]["object"])
        tx = contract.constructor(*args).build_transaction({"from": me, "gas": 7_800_000})
        receipt = send(tx, label)
        if not receipt.contractAddress:
            sys.exit(f"FAILED: {label} receipt has no contractAddress")
        OUT[label]["address"] = receipt.contractAddress
        # Checkpoint the address now: send()'s checkpoint predates it,
        # so a crash before the next tx lost the factory address record.
        atomic_write_json(os.path.join(BASE, "deploy-output.json"), OUT)
        return w3.eth.contract(address=receipt.contractAddress, abi=art["abi"])

    def call(contract, fn, args, label, value=0, gas=3_000_000):
        tx = getattr(contract.functions, fn)(*args).build_transaction(
            {"from": me, "gas": gas, "value": value}
        )
        return send(tx, label)

    # Circular factory pairing by CREATE prediction.
    def create_address(sender, n):
        # RLP([sender, nonce]) for any nonce; the old single-byte encoding
        # was wrong once nonce+1 >= 128 and crashed above 255.
        addr = bytes.fromhex(sender[2:])
        if n == 0:
            nonce_enc = b"\x80"
        elif n < 128:
            nonce_enc = bytes([n])
        else:
            nb = n.to_bytes((n.bit_length() + 7) // 8, "big")
            nonce_enc = bytes([0x80 + len(nb)]) + nb
        payload = b"\x94" + addr + nonce_enc
        return Web3.to_checksum_address(keccak(bytes([0xC0 + len(payload)]) + payload)[-20:])

    predicted_launcher_factory = create_address(me, nonce + 1)
    vault_factory = deploy(
        "VeilVaultFactory", [PORTAL, GUARDIAN, predicted_launcher_factory], "deploy_vault_factory"
    )
    launcher_factory = deploy(
        "VeilLauncherFactory", [PORTAL, GUARDIAN, vault_factory.address], "deploy_launcher_factory"
    )
    if launcher_factory.address != predicted_launcher_factory:
        sys.exit("FAILED: launcher factory address != CREATE prediction; "
                 "factory pairing is broken, do not continue")

    portal_abi = [
        {"name": "SALT_LOCK_FEE", "type": "function", "stateMutability": "view",
         "inputs": [], "outputs": [{"type": "uint256"}]},
        {"name": "newLauncher", "type": "function", "stateMutability": "payable",
         "inputs": [{"type": "address"}, {"type": "bytes"}], "outputs": [{"type": "address"}]},
        {"name": "getLaunchVault", "type": "function", "stateMutability": "view",
         "inputs": [{"type": "address"}],
         "outputs": [{"type": "address"}, {"type": "address"}]},
        {"name": "getLauncher", "type": "function", "stateMutability": "view",
         "inputs": [{"type": "address"}],
         "outputs": [{"type": "tuple", "components": [{"type": "address", "name": "launcherFactory"}]}]},
    ]
    portal = w3.eth.contract(address=PORTAL, abi=portal_abi)
    erc20_abi = [
        {"name": "mint", "type": "function", "stateMutability": "nonpayable",
         "inputs": [{"type": "address"}, {"type": "uint256"}], "outputs": []},
        {"name": "approve", "type": "function", "stateMutability": "nonpayable",
         "inputs": [{"type": "address"}, {"type": "uint256"}], "outputs": [{"type": "bool"}]},
        {"name": "balanceOf", "type": "function", "stateMutability": "view",
         "inputs": [{"type": "address"}], "outputs": [{"type": "uint256"}]},
        {"name": "allowance", "type": "function", "stateMutability": "view",
         "inputs": [{"type": "address"}, {"type": "address"}],
         "outputs": [{"type": "uint256"}]},
    ]
    usd = w3.eth.contract(address=MOCK_USD, abi=erc20_abi)
    call(usd, "mint", [me, 100_000 * 10**18], "mint_mockusd", gas=200_000)

    # operator_acct/operator_addr resolved in preflight above
    config = (
        "VeilVault Demo", "VEIL", META_CID, "0x" + SALT.hex(),
        TARGET, 1, 7, MOCK_USD, operator_addr,
    )
    config_types = ["string", "string", "string", "string", "uint256", "uint16", "uint16", "address", "address"]
    from eth_abi import encode as abi_encode
    data = abi_encode([f"({','.join(config_types)})"], [config])
    fee = portal.functions.SALT_LOCK_FEE().call()
    receipt = call(portal, "newLauncher", [launcher_factory.address, data],
                   "portal_new_launcher", value=fee, gas=3_000_000)
    # Launcher address from VeilLauncherCreated event (topic0, launcher indexed).
    topic = keccak(b"VeilLauncherCreated(address,address,bytes32)").hex()
    launcher_addr = None
    for log in receipt.logs:
        # Emitter must be our launcher factory: a same-topic log from any
        # other contract (or a lying RPC) must not name the launcher.
        if log.address.lower() != launcher_factory.address.lower():
            continue
        if log.topics and log.topics[0].hex().removeprefix("0x") == topic:
            launcher_addr = Web3.to_checksum_address("0x" + log.topics[1].hex()[-40:])
    if not launcher_addr:
        sys.exit("FAILED: VeilLauncherCreated log from launcher factory not found in receipt")
    OUT["launcher"] = launcher_addr
    print(f"launcher={launcher_addr}")

    launcher = w3.eth.contract(address=launcher_addr, abi=artifact("VeilLauncher")["abi"])
    call(usd, "approve", [launcher_addr, TARGET], "approve_launcher", gas=200_000)
    call(launcher, "contributeQuote", [TARGET], "contribute_and_launch", gas=6_800_000)
    token = launcher.functions.token().call()
    pool = launcher.functions.pool().call()
    vault_addr, vault_factory_addr = portal.functions.getLaunchVault(token).call()
    OUT.update({"token": token, "pool": pool, "vault": vault_addr})
    print(f"token={token} pool={pool} vault={vault_addr}")
    if vault_factory_addr.lower() != vault_factory.address.lower():
        sys.exit("FAILED: portal getLaunchVault factory != deployed vault factory")
    if not token.lower().endswith("7777"):
        sys.exit(f"FAILED: token {token} does not end in 7777; VEIL_SALT was not "
                 "mined for this Portal/token-impl pair (launch already paid; "
                 "do not present this deployment as a 7777 launch)")
    if int(token, 16) == 0 or int(pool, 16) == 0 or int(vault_addr, 16) == 0:
        sys.exit(f"FAILED: zero token/pool/vault after launch: {token} {pool} {vault_addr}")
    bought = launcher.functions.boughtTokens().call()
    OUT["bought_tokens_wei"] = str(bought)
    print(f"creator-buy custodied in launcher: {bought / 1e18:.6f} VEIL")
    if bought <= 0:
        sys.exit("FAILED: creator buy did not land in launcher")
    call(launcher, "claimContributor", [], "contributor_claim", gas=500_000)

    # Trade to generate tax, then dispatch into the vault.
    router_abi = [
        {"name": "swapExactTokensForTokensSupportingFeeOnTransferTokens",
         "type": "function", "stateMutability": "nonpayable",
         "inputs": [{"type": "uint256"}, {"type": "uint256"}, {"type": "address[]"},
                    {"type": "address"}, {"type": "uint256"}], "outputs": []},
    ]
    router = w3.eth.contract(address=V2_ROUTER, abi=router_abi)
    token_abi = erc20_abi + [
        {"name": "taxProcessor", "type": "function", "stateMutability": "view",
         "inputs": [], "outputs": [{"type": "address"}]},
    ]
    tax_token = w3.eth.contract(address=token, abi=token_abi)
    # Exact approvals, never unlimited: a compromised router must not drain
    # the wallet later. Token allowance must be re-approved per sell: buys
    # grow the balance past `bought`, so a single bought-sized approval is
    # exhausted by the first sells and a later sell reverts (v6 deploy hit
    # this at trade_sell_2).
    call(usd, "approve", [V2_ROUTER, 800 * 10**18], "approve_router_usd", gas=200_000)
    deadline = chain_deadline(w3)
    for i in range(4):
        call(router, "swapExactTokensForTokensSupportingFeeOnTransferTokens",
             [200 * 10**18, 0, [MOCK_USD, token], me, deadline], f"trade_buy_{i}", gas=1_000_000)
        bal = tax_token.functions.balanceOf(me).call()
        if bal > 0:
            call(tax_token, "approve", [V2_ROUTER, bal // 2],
                 f"approve_router_token_{i}", gas=200_000)
            call(router, "swapExactTokensForTokensSupportingFeeOnTransferTokens",
                 [bal // 2, 0, [token, MOCK_USD], me, deadline], f"trade_sell_{i}", gas=1_000_000)

    # Leave no live router allowance behind (exact approvals should be
    # consumed, but a partial fill must not strand a spendable remainder).
    for tok_contract, label in ((usd, "clear_router_usd_allowance"),
                                (tax_token, "clear_router_token_allowance")):
        if tok_contract.functions.allowance(me, V2_ROUTER).call() > 0:
            call(tok_contract, "approve", [V2_ROUTER, 0], label, gas=200_000)
    proc = tax_token.functions.taxProcessor().call()
    OUT["tax_processor"] = proc
    proc_contract = w3.eth.contract(address=proc, abi=[
        {"name": "dispatch", "type": "function", "stateMutability": "nonpayable",
         "inputs": [], "outputs": []},
    ])
    try:
        call(proc_contract, "dispatch", [], "tax_dispatch", gas=2_000_000)
    except SystemExit:
        print("dispatch reverted (tax may auto-dispatch); continuing to sync check")

    vault = w3.eth.contract(address=vault_addr, abi=artifact("VeilVault")["abi"])
    call(vault, "sync", [], "vault_sync", gas=300_000)
    revenue = vault.functions.unallocated().call()
    OUT["vault_revenue_wei"] = str(revenue)
    print(f"vault unallocated revenue={revenue / 1e18:.6f} MockUSD")
    if revenue <= 0:
        sys.exit("FAILED: no tax revenue in vault")

    # Epoch over 16 ephemeral keys (demo: deployer-generated, labelled as such).
    # Operator key must be available on PC to open; claim after 1-day challenge
    # is a separate step (script/claim_epoch.py), not faked here.
    ephemerals = [Account.create() for _ in range(16)]
    eph_path = os.path.join(BASE, "secrets", "ephemeral-keys.json")
    if os.path.exists(eph_path):
        # Overwriting destroys the only keys for a previous epoch's
        # unclaimed leaves. Archive, never clobber.
        archive = eph_path + f".bak-{time.time_ns()}"
        os.replace(eph_path, archive)
        print(f"archived previous ephemeral keys to {archive}")
    # FINAL-A: tmp+fsync+replace at 0600 (previous plain write had no
    # fsync; an OS crash after openEpoch could lose the only keys).
    atomic_write_json(eph_path,
                      [{"address": a.address, "key": a.key.hex()} for a in ephemerals],
                      mode=0o600)
    epoch_id = vault.functions.epochCount().call() + 1
    def leaf(addr):
        enc = (97).to_bytes(32, "big") + bytes(12) + bytes.fromhex(vault_addr[2:]) + epoch_id.to_bytes(32, "big") + bytes(12) + bytes.fromhex(addr[2:])
        return keccak(enc)
    def pair(a, b):
        return keccak(a + b) if a < b else keccak(b + a)
    leaves = sorted(leaf(a.address) for a in ephemerals)
    level = leaves[:]
    while len(level) > 1:
        level = [pair(level[i], level[i + 1]) for i in range(0, len(level), 2)]
    root = level[0]
    # Unified veil-datahash-v1, same function/definition as
    # tools/build_epoch.py (see compute_data_hash above). The demo
    # ruleVersion marks these leaves as deployer-generated, not
    # snapshot-qualified; there is no eligibility input, so inputHash
    # is explicitly null rather than a fabricated hash.
    data_hash = compute_data_hash(epoch_id, leaves, DEMO_RULE_VERSION)
    # Publishable leaf list (hashes only) with every field a third party
    # needs to recompute root and dataHash (tools/verify_datahash.py).
    # Legacy snake_case keys are kept for older local tooling; the
    # camelCase keys are the v1 format.
    archive_if_exists(os.path.join(BASE, "epoch-leaves.json"))
    atomic_write_json(os.path.join(BASE, "epoch-leaves.json"), {"chainId": 97, "vault": vault_addr,
                   "epochId": epoch_id, "epoch_id": epoch_id,
                   "leafCount": len(leaves),
                   "leaves": ["0x" + x.hex() for x in leaves],
                   "root": "0x" + root.hex(),
                   "ruleVersion": DEMO_RULE_VERSION,
                   "demo": True, "inputHash": None,
                   "dataHash": "0x" + data_hash.hex(),
                   "data_hash": "0x" + data_hash.hex(),
                   "dataHashDefinition": DATA_HASH_DEFINITION,
                   "note": "demo leaves are deployer-generated testnet activity, "
                           "not snapshot-qualified holders; dataHash uses the "
                           "unified veil-datahash-v1 definition (same as "
                           "tools/build_epoch.py), recompute with "
                           "tools/verify_datahash.py"})
    denomination = select_denomination(revenue)
    if denomination is None:
        sys.exit(f"BLOCKED: revenue {revenue / 1e18:.6f} MockUSD too small for a "
                 "16-leaf epoch under the 25% cap; trade more or wait for tax")
    OUT.update({"epoch_id": epoch_id, "denomination_wei": str(denomination),
                "epoch_root": "0x" + root.hex(), "epoch_data_hash": "0x" + data_hash.hex(),
                "deployer": me, "chain_id": 97, "meta_cid": META_CID, "operator": operator_addr})
    print(f"epoch prepared id={epoch_id} denomination={denomination/1e18} MockUSD x16 leaves")
    # Persist epoch fields BEFORE the operator-signed openEpoch: that tx
    # does not pass through send(), so without this checkpoint a crash
    # after broadcast left deploy-output.json with no epoch_id/root.
    atomic_write_json(os.path.join(BASE, "deploy-output.json"), OUT)
    # Fund operator gas + open epoch as operator (separate key, on PC only).
    if w3.eth.get_balance(operator_addr) < 2 * 10**15:
        send({"to": operator_addr, "value": 2 * 10**15, "gas": 21000}, "fund_operator")
    op_nonce = w3.eth.get_transaction_count(operator_addr)
    tx = vault.functions.openEpoch(root, data_hash, denomination, 16).build_transaction(
        {"from": operator_addr, "gas": 500_000, "nonce": op_nonce, "chainId": 97,
         "gasPrice": capped_gas_price(w3)})
    tx["gas"] = estimate_gas_limit(w3, tx, "open_epoch")  # DEEP3 E1
    signed = operator_acct.sign_transaction(tx)
    checkpoint_pending(OUT, "open_epoch", signed.hash.hex(),
                       os.path.join(BASE, "deploy-output.json"))
    h = w3.eth.send_raw_transaction(signed.raw_transaction)
    receipt = w3.eth.wait_for_transaction_receipt(h, timeout=180)
    OUT["open_epoch"] = {"tx": h.hex(), "gasUsed": receipt.gasUsed, "status": receipt.status}
    print(f"open_epoch tx={h.hex()} status={receipt.status}; claim after 1-day challenge")
    atomic_write_json(os.path.join(BASE, "deploy-output.json"), OUT)
    if receipt.status != 1:
        sys.exit("FAILED: open_epoch reverted")
    print("DONE deploy-output.json written")


if __name__ == "__main__":
    main()

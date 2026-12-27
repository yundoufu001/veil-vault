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
SALT = bytes.fromhex(os.environ.get(
    "VEIL_SALT", "775e19aa64230e286b6dd4361c07c3dbcfc1c7d42668ef00377d1e473ca9332c"))
TARGET = 1600 * 10**18  # half pools (800 MockUSD clears $750 floor), half contributor buy
OPERATOR = os.environ.get("VEIL_OPERATOR", "")  # must differ from creator; set on PC
META_CID = os.environ.get("VEIL_META_CID", "")  # required: real uploaded CID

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


def _compute_data_hash_fallback(epoch_id, leaves, rule_version):
    """Byte-identical copy of tools/build_epoch.py compute_data_hash, used
    only when that file is not present next to this deployment tree (the
    PC deploy layout may not carry tools/). tools/verify_datahash.py
    --self-test extracts this function and asserts it agrees with the
    shared implementation, so the copy cannot silently drift."""
    if isinstance(epoch_id, bool) or int(epoch_id) <= 0:
        raise ValueError("epochId must be a positive integer")
    if not isinstance(rule_version, str) or not rule_version:
        raise ValueError("ruleVersion must be a non-empty string")

    def _normalise_leaf(x):
        if isinstance(x, (bytes, bytearray)):
            if len(x) != 32:
                raise ValueError(f"leaf must be 32 bytes, got {len(x)}")
            return "0x" + bytes(x).hex()
        s = str(x).lower()
        if s.startswith("0x"):
            s = s[2:]
        if len(s) != 64:
            raise ValueError(f"leaf hex must be 64 chars, got {len(s)}")
        bytes.fromhex(s)
        return "0x" + s

    normalised = sorted(_normalise_leaf(x) for x in leaves)
    if not normalised:
        raise ValueError("no leaves")
    if len(set(normalised)) != len(normalised):
        raise ValueError("duplicate leaves")
    payload = {
        "epochId": int(epoch_id),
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
    path = os.path.join(os.path.dirname(BASE), "tools", "build_epoch.py")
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
    with open(hits[0]) as f:
        return json.load(f)


def load_key():
    path = os.path.join(BASE, "secrets", "testnet-wallet.txt")
    text = open(path).read()
    m = re.search(r"Private key:\s*(0x[0-9a-fA-F]{64})", text)
    if not m:
        sys.exit("BLOCKED: testnet wallet key not found in secrets/testnet-wallet.txt")
    return m.group(1)


def main():
    w3 = Web3(Web3.HTTPProvider(RPC, request_kwargs={"timeout": 30}))
    try:
        from web3.middleware import ExtraDataToPOAMiddleware
        w3.middleware_onion.inject(ExtraDataToPOAMiddleware, layer=0)
    except ImportError:
        from web3.middleware import geth_poa_middleware
        w3.middleware_onion.inject(geth_poa_middleware, layer=0)
    assert w3.eth.chain_id == 97, "not chain 97"
    if not META_CID or META_CID == "bafkrei-veil-demo":
        sys.exit("BLOCKED: set VEIL_META_CID to a real uploaded metadata CID "
                 "(the old default was a placeholder, not a CID)")
    if not os.environ.get("VEIL_SALT"):
        sys.exit("BLOCKED: set VEIL_SALT to a freshly mined salt "
                 "(the committed salt was already consumed by an earlier deployment)")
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
    need = 20_000_000 * max(w3.eth.gas_price, 100_000_000) + 5 * 10**15
    if balance < need:
        sys.exit(f"BLOCKED: need >= {need / 1e18:.4f} tBNB at current gas price "
                 f"(~20M gas + 0.005 salt-lock fee), have {balance / 1e18:.4f}")

    # Operator-key mismatch must fail before any paid tx, not after launch.
    if OPERATOR:
        op_path_early = os.path.join(BASE, "secrets", "operator-key.json")
        if not os.path.exists(op_path_early) or \
                Account.from_key(json.load(open(op_path_early))["key"]).address.lower() != OPERATOR.lower():
            sys.exit("BLOCKED: VEIL_OPERATOR does not match secrets/operator-key.json")

    nonce = w3.eth.get_transaction_count(me)

    def send(tx, label):
        nonlocal nonce
        tx["nonce"] = nonce
        tx["chainId"] = 97
        tx.pop("maxFeePerGas", None)
        tx.pop("maxPriorityFeePerGas", None)
        tx.setdefault("gasPrice", max(w3.eth.gas_price, 100_000_000))
        signed = acct.sign_transaction(tx)
        h = w3.eth.send_raw_transaction(signed.raw_transaction)
        receipt = w3.eth.wait_for_transaction_receipt(h, timeout=180)
        nonce += 1
        OUT[label] = {"tx": h.hex(), "gasUsed": receipt.gasUsed, "status": receipt.status}
        # Checkpoint after every tx: a mid-run failure must not lose the
        # addresses/txs already paid for (OUT used to be written only at end).
        with open(os.path.join(BASE, "deploy-output.json"), "w") as f:
            json.dump(OUT, f, indent=2)
        print(f"{label}: tx={h.hex()} gas={receipt.gasUsed} status={receipt.status}")
        if receipt.status != 1:
            sys.exit(f"FAILED: {label} reverted")
        return receipt

    def deploy(name, args, label):
        art = artifact(name)
        contract = w3.eth.contract(abi=art["abi"], bytecode=art["bytecode"]["object"])
        tx = contract.constructor(*args).build_transaction({"from": me, "gas": 7_000_000})
        receipt = send(tx, label)
        OUT[label]["address"] = receipt.contractAddress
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
    assert launcher_factory.address == predicted_launcher_factory, "factory prediction"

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
    ]
    usd = w3.eth.contract(address=MOCK_USD, abi=erc20_abi)
    call(usd, "mint", [me, 100_000 * 10**18], "mint_mockusd", gas=200_000)

    operator_acct = None
    op_path = os.path.join(BASE, "secrets", "operator-key.json")
    if os.path.exists(op_path):
        operator_acct = Account.from_key(json.load(open(op_path))["key"])
    else:
        operator_acct = Account.create()
        with open(op_path, "w") as f:
            json.dump({"address": operator_acct.address, "key": operator_acct.key.hex()}, f)
    operator_addr = OPERATOR or operator_acct.address
    if operator_addr.lower() == me.lower():
        sys.exit("BLOCKED: operator must differ from creator")
    if operator_addr.lower() != operator_acct.address.lower():
        sys.exit("BLOCKED: VEIL_OPERATOR does not match secrets/operator-key.json; "
                 "openEpoch is signed with that file and would fail after launch")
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
        if log.topics and log.topics[0].hex().removeprefix("0x") == topic:
            launcher_addr = Web3.to_checksum_address("0x" + log.topics[1].hex()[-40:])
    assert launcher_addr, "launcher not found in logs"
    OUT["launcher"] = launcher_addr
    print(f"launcher={launcher_addr}")

    launcher = w3.eth.contract(address=launcher_addr, abi=artifact("VeilLauncher")["abi"])
    call(usd, "approve", [launcher_addr, TARGET], "approve_launcher", gas=200_000)
    call(launcher, "contributeQuote", [TARGET], "contribute_and_launch", gas=6_000_000)
    token = launcher.functions.token().call()
    pool = launcher.functions.pool().call()
    vault_addr, vault_factory_addr = portal.functions.getLaunchVault(token).call()
    OUT.update({"token": token, "pool": pool, "vault": vault_addr})
    print(f"token={token} pool={pool} vault={vault_addr}")
    assert vault_factory_addr == vault_factory.address
    bought = launcher.functions.boughtTokens().call()
    OUT["bought_tokens_wei"] = str(bought)
    print(f"creator-buy custodied in launcher: {bought / 1e18:.6f} VEIL")
    assert bought > 0, "creator buy did not land in launcher"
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
    deadline = int(time.time()) + 3600
    for i in range(4):
        call(router, "swapExactTokensForTokensSupportingFeeOnTransferTokens",
             [200 * 10**18, 0, [MOCK_USD, token], me, deadline], f"trade_buy_{i}", gas=1_000_000)
        bal = tax_token.functions.balanceOf(me).call()
        if bal > 0:
            call(tax_token, "approve", [V2_ROUTER, bal // 2],
                 f"approve_router_token_{i}", gas=200_000)
            call(router, "swapExactTokensForTokensSupportingFeeOnTransferTokens",
                 [bal // 2, 0, [token, MOCK_USD], me, deadline], f"trade_sell_{i}", gas=1_000_000)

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
    assert revenue > 0, "no tax revenue in vault"

    # Epoch over 16 ephemeral keys (demo: deployer-generated, labelled as such).
    # Operator key must be available on PC to open; claim after 1-day challenge
    # is a separate step (script/claim_epoch.py), not faked here.
    ephemerals = [Account.create() for _ in range(16)]
    eph_path = os.path.join(BASE, "secrets", "ephemeral-keys.json")
    if os.path.exists(eph_path):
        # Overwriting destroys the only keys for a previous epoch's
        # unclaimed leaves. Archive, never clobber.
        archive = eph_path + f".bak-{int(time.time())}"
        os.replace(eph_path, archive)
        print(f"archived previous ephemeral keys to {archive}")
    fd = os.open(eph_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump([{"address": a.address, "key": a.key.hex()} for a in ephemerals], f)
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
    with open(os.path.join(BASE, "epoch-leaves.json"), "w") as f:
        json.dump({"chainId": 97, "vault": vault_addr,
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
                           "tools/verify_datahash.py"}, f, indent=2)
    denomination = next((d for d in [5*10**18, 2*10**18, 10**18, 5*10**17, 2*10**17, 10**17]
                         if d * 64 <= revenue), None)
    if denomination is None:
        sys.exit(f"BLOCKED: revenue {revenue / 1e18:.6f} MockUSD too small for a "
                 "16-leaf epoch under the 25% cap; trade more or wait for tax")
    OUT.update({"epoch_id": epoch_id, "denomination_wei": str(denomination),
                "epoch_root": "0x" + root.hex(), "epoch_data_hash": "0x" + data_hash.hex(),
                "deployer": me, "chain_id": 97, "meta_cid": META_CID, "operator": operator_addr})
    print(f"epoch prepared id={epoch_id} denomination={denomination/1e18} MockUSD x16 leaves")
    # Fund operator gas + open epoch as operator (separate key, on PC only).
    if w3.eth.get_balance(operator_addr) < 2 * 10**15:
        send({"to": operator_addr, "value": 2 * 10**15, "gas": 21000}, "fund_operator")
    op_nonce = w3.eth.get_transaction_count(operator_addr)
    tx = vault.functions.openEpoch(root, data_hash, denomination, 16).build_transaction(
        {"from": operator_addr, "gas": 500_000, "nonce": op_nonce, "chainId": 97,
         "gasPrice": max(w3.eth.gas_price, 100_000_000)})
    signed = operator_acct.sign_transaction(tx)
    h = w3.eth.send_raw_transaction(signed.raw_transaction)
    receipt = w3.eth.wait_for_transaction_receipt(h, timeout=180)
    OUT["open_epoch"] = {"tx": h.hex(), "gasUsed": receipt.gasUsed, "status": receipt.status}
    print(f"open_epoch tx={h.hex()} status={receipt.status}; claim after 1-day challenge")
    assert receipt.status == 1

    with open(os.path.join(BASE, "deploy-output.json"), "w") as f:
        json.dump(OUT, f, indent=2)
    print("DONE deploy-output.json written")


if __name__ == "__main__":
    main()

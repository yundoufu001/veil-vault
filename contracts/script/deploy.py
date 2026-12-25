"""VeilVault BNB Testnet (chain 97) end-to-end deployment.

Reads a testnet-only wallet key from a local, git-ignored
secrets/testnet-wallet.txt (never printed, never committed),
deploys the factories, creates a Launcher through the real Portal,
launches with a MockUSD quote, trades to generate tax, dispatches it
into VeilVault, opens an epoch and claims to a stealth address.

Requires >= 0.01 tBNB for gas + the 0.005 salt-lock fee.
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

RPC = "https://data-seed-prebsc-1-s1.binance.org:8545"
PORTAL = "0x000042108465206185A077Edc3F3fd2b49060000"
GUARDIAN = "0x00004d58290854c5E9880F4b5B1993c6Ad8b0000"
MOCK_USD = "0x190C989D5665a0e404B444b53CAE9AbCfb600157"
V2_ROUTER = "0xc9D63ddCB9549578057EAB6A83a543DdFEE2b8c3"
SALT = bytes.fromhex("20d1138d61efc39124b1c91457e8785ed13184a5e302ec0d7ed2d522cfa8dc4a")
TARGET = 800 * 10**18  # MockUSD; $1 quote price clears the $750 creation floor

BASE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = {}


def artifact(name):
    with open(os.path.join(BASE, "out", f"{name}.sol", f"{name}.json")) as f:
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
    acct = Account.from_key(load_key())
    me = acct.address
    balance = w3.eth.get_balance(me)
    print(f"deployer={me} balance={balance / 1e18:.6f} tBNB")
    if balance < 10**16:
        sys.exit("BLOCKED: need >= 0.01 tBNB (gas + 0.005 salt-lock fee)")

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
        print(f"{label}: tx={h.hex()} gas={receipt.gasUsed} status={receipt.status}")
        if receipt.status != 1:
            sys.exit(f"FAILED: {label} reverted")
        return receipt

    def deploy(name, args, label):
        art = artifact(name)
        contract = w3.eth.contract(abi=art["abi"], bytecode=art["bytecode"]["object"])
        tx = contract.constructor(*args).build_transaction({"from": me, "gas": 4_000_000})
        receipt = send(tx, label)
        OUT[label]["address"] = receipt.contractAddress
        return w3.eth.contract(address=receipt.contractAddress, abi=art["abi"])

    def call(contract, fn, args, label, value=0, gas=3_000_000):
        tx = getattr(contract.functions, fn)(*args).build_transaction(
            {"from": me, "gas": gas, "value": value}
        )
        return send(tx, label)

    # Circular factory pairing by CREATE prediction.
    predicted_launcher_factory = Web3.to_checksum_address(
        keccak(b"\xd6\x94" + bytes.fromhex(me[2:]) + bytes([nonce + 1]))[-20:]
    )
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

    config = (
        "VeilVault Demo", "VEIL", "bafkrei-veil-demo", SALT,
        TARGET, 86400, 604800, MOCK_USD,
    )
    config_types = ["string", "string", "string", "bytes32", "uint256", "uint256", "uint256", "address"]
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
    call(usd, "approve", [V2_ROUTER, 2**256 - 1], "approve_router_usd", gas=200_000)
    call(tax_token, "approve", [V2_ROUTER, 2**256 - 1], "approve_router_token", gas=200_000)
    deadline = int(time.time()) + 3600
    for i in range(8):
        call(router, "swapExactTokensForTokensSupportingFeeOnTransferTokens",
             [200 * 10**18, 0, [MOCK_USD, token], me, deadline], f"trade_buy_{i}", gas=1_000_000)
        bal = tax_token.functions.balanceOf(me).call()
        if bal > 0:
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

    # Epoch over 4 ephemeral keys (keys stored only on PC).
    ephemerals = [Account.create() for _ in range(4)]
    with open(os.path.join(BASE, "secrets", "ephemeral-keys.json"), "w") as f:
        json.dump([{"address": a.address, "key": a.key.hex()} for a in ephemerals], f)

    def leaf(addr):
        return keccak(bytes(12) + bytes.fromhex(addr[2:]))

    def pair(a, b):
        return keccak(a + b) if a < b else keccak(b + a)

    leaves = [leaf(a.address) for a in ephemerals]
    root = pair(pair(leaves[0], leaves[1]), pair(leaves[2], leaves[3]))
    denomination = revenue // 8
    call(vault, "openEpoch", [root, denomination, 4], "open_epoch", gas=500_000)
    epoch_id = vault.functions.epochCount().call()

    stealth = Account.create()
    with open(os.path.join(BASE, "secrets", "stealth-key.json"), "w") as f:
        json.dump({"address": stealth.address, "key": stealth.key.hex()}, f)
    digest = vault.functions.claimDigest(epoch_id, stealth.address).call()
    sig = eth_keys.PrivateKey(ephemerals[0].key).sign_msg_hash(digest).to_bytes()
    proof = [leaves[1], pair(leaves[2], leaves[3])]
    call(vault, "claim", [epoch_id, ephemerals[0].address, stealth.address, proof, bytes(sig)],
         "epoch_claim", gas=500_000)
    claimed = usd.functions.balanceOf(stealth.address).call()
    OUT.update({
        "epoch_id": epoch_id,
        "denomination_wei": str(denomination),
        "stealth_recipient": stealth.address,
        "stealth_balance_wei": str(claimed),
        "deployer": me,
        "chain_id": 97,
    })
    assert claimed == denomination, "claim amount mismatch"
    print(f"claimed {claimed / 1e18:.6f} MockUSD to stealth {stealth.address}")

    with open(os.path.join(BASE, "deploy-output.json"), "w") as f:
        json.dump(OUT, f, indent=2)
    print("DONE deploy-output.json written")


if __name__ == "__main__":
    main()

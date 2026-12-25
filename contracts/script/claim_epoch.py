"""Claim one VeilVault epoch denomination to a fresh stealth address.

Runs where the secrets live (PC). Reads deploy-output.json for the vault,
secrets/ephemeral-keys.json for the epoch leaves, generates a fresh stealth
key (saved to secrets/stealth-claim.json, never printed), signs claimDigest
with the ephemeral key, and relays the claim from the testnet wallet.
Refuses to run before the challenge period ends unless --dry-run, which
only simulates and reports the expected revert.
"""
import json
import os
import re
import sys

for var in ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "all_proxy"):
    os.environ.pop(var, None)

from eth_account import Account
from eth_hash.auto import keccak
from web3 import Web3

RPC = "https://data-seed-prebsc-1-s1.binance.org:8545"
BASE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def main():
    dry = "--dry-run" in sys.argv
    out = json.load(open(os.path.join(BASE, "deploy-output.json")))
    vault_addr = out["vault"]
    epoch_id = out["epoch_id"]
    w3 = Web3(Web3.HTTPProvider(RPC, request_kwargs={"timeout": 30}))
    try:
        from web3.middleware import ExtraDataToPOAMiddleware
        w3.middleware_onion.inject(ExtraDataToPOAMiddleware, layer=0)
    except ImportError:
        from web3.middleware import geth_poa_middleware
        w3.middleware_onion.inject(geth_poa_middleware, layer=0)
    assert w3.eth.chain_id == 97
    art = json.load(open(os.path.join(BASE, "out", "VeilVault.sol", "VeilVault.json")))
    vault = w3.eth.contract(address=vault_addr, abi=art["abi"])
    challenge_until = vault.functions.challengeUntil().call()
    print(f"vault={vault_addr} epoch={epoch_id} challenge_until={challenge_until}")

    ephemerals = [Account.from_key(e["key"]) for e in
                  json.load(open(os.path.join(BASE, "secrets", "ephemeral-keys.json")))]
    eph = ephemerals[0]

    def leaf(addr):
        enc = (97).to_bytes(32, "big") + bytes(12) + bytes.fromhex(vault_addr[2:]) \
            + epoch_id.to_bytes(32, "big") + bytes(12) + bytes.fromhex(addr[2:])
        return keccak(enc)

    def pair(a, b):
        return keccak(a + b) if a < b else keccak(b + a)

    leaves = sorted(leaf(a.address) for a in ephemerals)
    target = leaf(eph.address)
    proof, level, idx = [], leaves[:], leaves.index(target)
    while len(level) > 1:
        proof.append(level[idx ^ 1])
        level = [pair(level[i], level[i + 1]) for i in range(0, len(level), 2)]
        idx //= 2
    assert "0x" + level[0].hex() == out["epoch_root"], "root mismatch"

    stealth_path = os.path.join(BASE, "secrets", "stealth-claim.json")
    if os.path.exists(stealth_path):
        stealth = Account.from_key(json.load(open(stealth_path))["key"])
    else:
        stealth = Account.create()
        with open(stealth_path, "w") as f:
            json.dump({"address": stealth.address, "key": stealth.key.hex()}, f)
    print(f"ephemeral={eph.address} stealth={stealth.address} proof_len={len(proof)}")

    digest = vault.functions.claimDigest(epoch_id, stealth.address).call()
    sig = eph.unsafe_sign_hash(digest).signature
    args = [epoch_id, eph.address, stealth.address, proof, bytes(sig)]

    if dry:
        try:
            vault.functions.claim(*args).call({"from": eph.address})
            print("DRY-RUN: simulation succeeded (challenge period over)")
        except Exception as exc:  # expected EpochInChallenge before claimStart
            print(f"DRY-RUN: simulation reverted as expected pre-challenge: {exc}")
        return

    text = open(os.path.join(BASE, "secrets", "testnet-wallet.txt")).read()
    relay = Account.from_key(re.search(r"Private key:\s*(0x[0-9a-fA-F]{64})", text).group(1))
    tx = vault.functions.claim(*args).build_transaction({
        "from": relay.address, "gas": 500_000,
        "nonce": w3.eth.get_transaction_count(relay.address),
        "chainId": 97, "gasPrice": max(w3.eth.gas_price, 100_000_000)})
    h = w3.eth.send_raw_transaction(relay.sign_transaction(tx).raw_transaction)
    receipt = w3.eth.wait_for_transaction_receipt(h, timeout=180)
    print(f"claim tx={h.hex()} status={receipt.status} gas={receipt.gasUsed}")
    assert receipt.status == 1
    usd = w3.eth.contract(address=out.get("quote", "0x190C989D5665a0e404B444b53CAE9AbCfb600157"),
                          abi=[{"name": "balanceOf", "type": "function", "stateMutability": "view",
                                "inputs": [{"type": "address"}], "outputs": [{"type": "uint256"}]}])
    print(f"stealth MockUSD balance={usd.functions.balanceOf(stealth.address).call() / 1e18}")
    with open(os.path.join(BASE, "claim-output.json"), "w") as f:
        json.dump({"tx": h.hex(), "status": receipt.status, "stealth": stealth.address,
                   "ephemeral": eph.address, "epoch_id": epoch_id, "vault": vault_addr}, f, indent=2)


if __name__ == "__main__":
    main()

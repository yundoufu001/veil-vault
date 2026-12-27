"""Claim one VeilVault epoch denomination to a fresh stealth address.

Runs where the secrets live (PC). Reads deploy-output.json for the vault,
secrets/ephemeral-keys.json for the epoch leaves, generates a fresh stealth
key per (vault, epoch) (secrets/stealth-claim-<vault>-<epoch>.json, mode
0600, never printed; reusing one stealth across epochs reverts on-chain and
links claims), picks the first ephemeral not yet claimed on-chain, signs
with the ephemeral key, and relays the claim from the testnet wallet.
Refuses to run before the challenge period ends unless --dry-run, which
only simulates and reports the expected revert.
"""
import json
import os
import re
import sys
import tempfile

for var in ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "all_proxy"):
    os.environ.pop(var, None)

from eth_account import Account
from eth_hash.auto import keccak
from web3 import Web3

RPC = os.environ.get("VEIL_RPC", "https://data-seed-prebsc-1-s1.binance.org:8545")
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
    if w3.eth.chain_id != 97:  # BUG-HUNT-10: assert is stripped by python -O
        sys.exit('BLOCKED: RPC chain_id != 97')
    art = json.load(open(os.path.join(BASE, "out", "VeilVault.sol", "VeilVault.json")))
    vault = w3.eth.contract(address=vault_addr, abi=art["abi"])
    challenge_until = vault.functions.challengeUntil().call()
    epoch = vault.functions.epochs(epoch_id).call()
    root_onchain, claim_start, deadline, closed = epoch[0], epoch[5], epoch[6], epoch[7]
    now = w3.eth.get_block("latest")["timestamp"]
    print(f"vault={vault_addr} epoch={epoch_id} challenge_until={challenge_until} "
          f"claim_start={claim_start} deadline={deadline} now={now} closed={closed}")
    if "epoch_root" in out and root_onchain.hex().removeprefix("0x") != out["epoch_root"].removeprefix("0x"):
        sys.exit("BLOCKED: deploy-output epoch_root does not match on-chain root (wrong vault/file?)")
    if closed:
        sys.exit("BLOCKED: epoch already closed")
    if not dry and now < claim_start:
        sys.exit(f"BLOCKED: challenge period running until {claim_start}; refusing to burn gas")
    if now > deadline:
        sys.exit("BLOCKED: epoch deadline passed")
    # BUG-HUNT-11B: simulation success near the deadline does not guarantee
    # inclusion before it; a claim landing after deadline reverts and burns
    # gas. Require a margin unless explicitly forced.
    if not dry and deadline - now < 180 and "--force-near-deadline" not in sys.argv:
        sys.exit(f"BLOCKED: only {deadline - now}s to deadline; inclusion may "
                 "land after it (revert + gas burn). Pass --force-near-deadline "
                 "to accept that risk.")

    ephemerals = [Account.from_key(e["key"]) for e in
                  json.load(open(os.path.join(BASE, "secrets", "ephemeral-keys.json")))]
    # First unused ephemeral: always taking [0] makes every rerun / second
    # claim revert EphemeralReused after paying gas.
    eph = next((a for a in ephemerals
                if not vault.functions.ephemeralClaimed(a.address).call()), None)
    if eph is None:
        sys.exit("BLOCKED: every ephemeral in secrets/ephemeral-keys.json is already claimed")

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
        if len(level) % 2:  # builder duplicates the last leaf on odd levels
            level = level + [level[-1]]
        proof.append(level[idx ^ 1])
        level = [pair(level[i], level[i + 1]) for i in range(0, len(level), 2)]
        idx //= 2
    if "0x" + level[0].hex() != out["epoch_root"]:
        sys.exit("BLOCKED: locally rebuilt root != deploy-output epoch_root")

    stealth_path = os.path.join(
        BASE, "secrets", f"stealth-claim-{vault_addr.lower()}-{epoch_id}.json")
    if os.path.exists(stealth_path):
        stealth = Account.from_key(json.load(open(stealth_path))["key"])
    else:
        stealth = Account.create()
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(stealth_path))
        try:
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump({"address": stealth.address, "key": stealth.key.hex()}, f)
                f.flush(); os.fsync(f.fileno())
            os.replace(tmp, stealth_path)
        except BaseException:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise
    if vault.functions.stealthClaimed(stealth.address).call():
        # BUG-HUNT-10: NEVER tell the operator to delete this file -- if a
        # prior run broadcast and then crashed, this stealth already holds
        # the claimed funds and this file is its only key.
        sys.exit("BLOCKED: stealth already claimed on-chain. Do NOT delete "
                 f"{stealth_path}: it may hold claimed funds. Check its balance; "
                 "for a further claim use a new epoch/vault stealth file.")
    print(f"ephemeral={eph.address} stealth={stealth.address} proof_len={len(proof)}")

    # BUG-HUNT-10 (Critical): never blind-sign an RPC-supplied digest. A
    # hijacked/fake RPC can return claimDigest(epoch, attackerStealth) and
    # the ephemeral would sign a valid theft. Recompute locally and only
    # sign our own digest; RPC value is a cross-check, not the source.
    inner = keccak(bytes(12) + bytes.fromhex(vault_addr[2:])
                   + (97).to_bytes(32, "big") + epoch_id.to_bytes(32, "big")
                   + bytes(12) + bytes.fromhex(stealth.address[2:]))
    digest = keccak(b"\x19Ethereum Signed Message:\n32" + inner)
    rpc_digest = vault.functions.claimDigest(epoch_id, stealth.address).call()
    if bytes(rpc_digest) != digest:
        sys.exit("BLOCKED: RPC claimDigest != locally computed digest (fake/hijacked RPC?)")
    sig = eph.unsafe_sign_hash(digest).signature
    args = [epoch_id, eph.address, stealth.address, proof, bytes(sig)]

    # Simulate first in both modes; classify the revert instead of calling
    # every failure "expected pre-challenge".
    try:
        vault.functions.claim(*args).call({"from": eph.address})
        print("simulation: claim would succeed")
    except Exception as exc:
        msg = str(exc)
        # Public RPC returns the raw custom-error selector, not the name:
        # EpochInChallenge(uint256,uint256) = 0x92c4a23c (seen live on v6).
        if now < claim_start and ("EpochInChallenge" in msg or "92c4a23c" in msg):
            print(f"simulation reverted as expected pre-challenge: {exc}")
            if dry:
                return
        sys.exit(f"BLOCKED: claim simulation reverted: {exc}")
    if dry:
        return

    text = open(os.path.join(BASE, "secrets", "testnet-wallet.txt")).read()
    relay = Account.from_key(re.search(r"Private key:\s*(0x[0-9a-fA-F]{64})", text).group(1))
    # BUG-HUNT-11B: estimate instead of a fixed 500k (proof depth / quote
    # token cost vary); cap the estimate so a lying RPC cannot inflate it.
    est = vault.functions.claim(*args).estimate_gas({"from": relay.address})
    gas = min(max(int(est * 1.2), 100_000), 2_000_000)
    tx = vault.functions.claim(*args).build_transaction({
        "from": relay.address, "gas": gas,
        "nonce": w3.eth.get_transaction_count(relay.address),
        "chainId": 97, "gasPrice": min(max(w3.eth.gas_price, 100_000_000), 50_000_000_000)})  # BUG-HUNT-10: cap RPC-quoted gasPrice
    h = w3.eth.send_raw_transaction(relay.sign_transaction(tx).raw_transaction)
    receipt = w3.eth.wait_for_transaction_receipt(h, timeout=180)
    print(f"claim tx={h.hex()} status={receipt.status} gas={receipt.gasUsed}")
    if receipt.status != 1:
        sys.exit(f'BLOCKED: claim tx reverted status={receipt.status}')
    usd = w3.eth.contract(address=out.get("quote", "0x190C989D5665a0e404B444b53CAE9AbCfb600157"),
                          abi=[{"name": "balanceOf", "type": "function", "stateMutability": "view",
                                "inputs": [{"type": "address"}], "outputs": [{"type": "uint256"}]}])
    print(f"stealth MockUSD balance={usd.functions.balanceOf(stealth.address).call() / 1e18}")
    fd = os.open(os.path.join(BASE, "claim-output.json"),
                 os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump({"tx": h.hex(), "status": receipt.status, "stealth": stealth.address,
                   "ephemeral": eph.address, "epoch_id": epoch_id, "vault": vault_addr}, f, indent=2)


if __name__ == "__main__":
    main()

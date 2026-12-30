"""Claim one VeilVault epoch denomination to a fresh stealth address.

Runs where the secrets live (PC). Reads deploy-output.json for the vault,
secrets/ephemeral-keys.json for the epoch leaves, generates a fresh stealth
key per (vault, epoch) (secrets/stealth-claim-<vault>-<epoch>.json, mode
0600, never printed; reusing one stealth across epochs reverts on-chain and
links claims), picks the first ephemeral not yet claimed on-chain, signs
with the ephemeral key, and relays the claim from the testnet wallet.
Refuses to run before the challenge period ends unless --dry-run, which
only simulates and reports the expected revert. Pin the intended vault
with --expect-vault 0x... (or VEIL_EXPECT_VAULT) so a stale
deploy-output.json for a previous deployment cannot silently redirect
the claim (BUG-HUNT-12B).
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
from eth_hash.auto import keccak
from web3 import Web3

RPC = os.environ.get("VEIL_RPC", "https://data-seed-prebsc-1-s1.binance.org:8545")
BASE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def _strict_object(pairs):
    """BUG-HUNT-17B: duplicate JSON keys are a parser differential
    (RFC 8259: behaviour unpredictable; Python last-wins, other parsers
    first-wins/reject). deploy-output/key files must not carry two
    meanings for vault/epoch/key. NOTE: this file is deliberately NOT
    synced to the PC before the 2026-12-30 v15 claim, which runs the
    previous version; the strict loader rides the next full cycle."""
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


def atomic_write_json(path, obj, mode=0o600):
    """Tmp+fsync+replace at `mode`; a pre-existing loose-permission file
    never stays loose and a crash never truncates the previous file."""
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


def freshness_reasons(code_len, nonce, native_balance, token_balances):
    """BUG-HUNT-15B: marking/history reasons for a stealth or ephemeral.

    Native balance/nonce/code alone miss ERC20 dust marking: 1 wei of the
    quote (or tax) token sent to a leaked stealth address leaves nonce 0,
    native balance 0 and no code, yet the claim landing there links it to
    whoever marked it. Token balances are therefore part of freshness.
    Empty list = fresh."""
    reasons = []
    if code_len:
        reasons.append(f"code_len={code_len}")
    if nonce:
        reasons.append(f"nonce={nonce}")
    if native_balance:
        reasons.append(f"native_balance={native_balance}")
    for bal in token_balances:
        if bal:
            reasons.append(f"token_balance={bal}")
    return reasons


def rpc_freshness_reasons(block_timestamp, wall_now, max_age=120, max_future=60):
    """BUG-HUNT-16B: head-lag check. A lagging/eclipsed RPC answers
    quickly with stale state (epoch still open, stealth still fresh,
    deadline not passed) and every downstream gate then validates a
    chain that no longer exists. BSC blocks land sub-second, so a head
    older than max_age (or implausibly in the future, i.e. a lying
    endpoint or a badly skewed local clock) is refused fail-closed;
    --allow-stale-rpc is the explicit operator override."""
    age = wall_now - block_timestamp
    if age > max_age:
        return [f"rpc head is {age}s old (max {max_age}s)"]
    if age < -max_future:
        return [f"rpc head is {-age}s in the future (max {max_future}s)"]
    return []


def rpc_disagreement_reasons(height_a, height_b, root_a, root_b, max_gap=32):
    """BUG-HUNT-16B: optional second-endpoint cross-check (VEIL_RPC2).
    Two independent endpoints disagreeing on height (beyond normal
    propagation) or on the epoch root means at least one is lagging,
    eclipsed or lying; signing against either is refused."""
    reasons = []
    if abs(height_a - height_b) > max_gap:
        reasons.append(f"rpc heights disagree: {height_a} vs {height_b} (max gap {max_gap})")
    if str(root_a).lower() != str(root_b).lower():
        reasons.append(f"rpc epoch roots disagree: {root_a} vs {root_b}")
    return reasons


def norm_addr(a, what):
    if not isinstance(a, str) or not re.fullmatch(r"0x[0-9a-fA-F]{40}", a.strip()):
        sys.exit(f"BLOCKED: {what} is not a 0x address: {a!r}")
    # Checksum form: web3.py rejects plain-lowercase contract addresses
    # (caught by PC dry-run, BUG-HUNT-12B).
    return Web3.to_checksum_address("0x" + a.strip()[2:].lower())


KNOWN_FLAGS = {"--dry-run", "--expect-vault", "--allow-stale-rpc",
               "--allow-marked-ephemeral", "--allow-marked-stealth",
               "--force-near-deadline", "--ignore-pending"}


def main():
    # FINAL-A: unknown arguments were ignored, so a typo like
    # --dryrun silently became a real broadcast. Reject anything
    # unrecognised before touching keys or chain.
    argv = sys.argv[1:]
    i = 0
    while i < len(argv):
        if argv[i] not in KNOWN_FLAGS:
            sys.exit(f"BLOCKED: unknown argument {argv[i]!r}; known flags: "
                     + " ".join(sorted(KNOWN_FLAGS)))
        i += 2 if argv[i] == "--expect-vault" else 1
    dry = "--dry-run" in sys.argv
    expect_vault = os.environ.get("VEIL_EXPECT_VAULT", "")
    if "--expect-vault" in sys.argv:
        i = sys.argv.index("--expect-vault")
        if i + 1 >= len(sys.argv):
            sys.exit("BLOCKED: --expect-vault needs an address")
        expect_vault = sys.argv[i + 1]
    out = load_json_strict(os.path.join(BASE, "deploy-output.json"))
    vault_addr = norm_addr(out.get("vault"), "deploy-output vault")
    if vault_addr == "0x" + "00" * 20:
        sys.exit("BLOCKED: deploy-output vault is the zero address")
    if expect_vault and norm_addr(expect_vault, "--expect-vault").lower() != vault_addr.lower():
        sys.exit(f"BLOCKED: deploy-output vault {vault_addr} != expected "
                 f"{expect_vault} (stale deploy-output.json for another deployment?)")
    epoch_id = out.get("epoch_id")
    if isinstance(epoch_id, bool) or not isinstance(epoch_id, int) or epoch_id <= 0:
        sys.exit(f"BLOCKED: deploy-output epoch_id must be a positive integer, got {epoch_id!r}")
    epoch_root_file = out.get("epoch_root")
    if not isinstance(epoch_root_file, str) or not re.fullmatch(
            r"0x[0-9a-fA-F]{64}", epoch_root_file.strip()):
        sys.exit("BLOCKED: deploy-output epoch_root missing/malformed; "
                 "refusing to claim without a root to cross-check")
    epoch_root_file = epoch_root_file.strip().lower()
    w3 = Web3(Web3.HTTPProvider(RPC, request_kwargs={"timeout": 30}))
    try:
        from web3.middleware import ExtraDataToPOAMiddleware
        w3.middleware_onion.inject(ExtraDataToPOAMiddleware, layer=0)
    except ImportError:
        from web3.middleware import geth_poa_middleware
        w3.middleware_onion.inject(geth_poa_middleware, layer=0)
    if w3.eth.chain_id != 97:  # BUG-HUNT-10: assert is stripped by python -O
        sys.exit('BLOCKED: RPC chain_id != 97')

    def check_rpc_fresh(when):
        # BUG-HUNT-16B: refuse to sign/broadcast against a lagging head.
        head = w3.eth.get_block("latest")
        reasons = rpc_freshness_reasons(head["timestamp"], int(time.time()))
        if reasons and "--allow-stale-rpc" not in sys.argv:
            sys.exit(f"BLOCKED: {when}: {'; '.join(reasons)}; the endpoint is "
                     "lagging/eclipsed or the local clock is skewed. Fix the "
                     "RPC/clock, or pass --allow-stale-rpc to accept stale state")
        return head

    check_rpc_fresh("before reading epoch state")
    art = load_json_strict(os.path.join(BASE, "out", "VeilVault.sol", "VeilVault.json"), 64 * 1024 * 1024)
    vault = w3.eth.contract(address=vault_addr, abi=art["abi"])
    challenge_until = vault.functions.challengeUntil().call()
    epoch = vault.functions.epochs(epoch_id).call()
    root_onchain, claim_start, deadline, closed = epoch[0], epoch[5], epoch[6], epoch[7]
    now = w3.eth.get_block("latest")["timestamp"]
    print(f"vault={vault_addr} epoch={epoch_id} challenge_until={challenge_until} "
          f"claim_start={claim_start} deadline={deadline} now={now} closed={closed}")
    if "0x" + root_onchain.hex().removeprefix("0x").lower() != epoch_root_file:
        sys.exit("BLOCKED: deploy-output epoch_root does not match on-chain root (wrong vault/file?)")
    rpc2 = os.environ.get("VEIL_RPC2", "")
    if rpc2:
        # BUG-HUNT-16B: second independent endpoint must agree on height
        # and epoch root before any signature is produced.
        w3b = Web3(Web3.HTTPProvider(rpc2, request_kwargs={"timeout": 30}))
        try:
            if w3b.eth.chain_id != 97:
                sys.exit("BLOCKED: VEIL_RPC2 chain_id != 97")
            head_b = w3b.eth.get_block("latest")
            stale_b = rpc_freshness_reasons(head_b["timestamp"], int(time.time()))
            if stale_b and "--allow-stale-rpc" not in sys.argv:
                sys.exit(f"BLOCKED: VEIL_RPC2 head stale: {'; '.join(stale_b)}")
            vault_b = w3b.eth.contract(address=vault_addr, abi=art["abi"])
            root_b = "0x" + vault_b.functions.epochs(epoch_id).call()[0].hex().removeprefix("0x").lower()
            reasons = rpc_disagreement_reasons(
                w3.eth.block_number, w3b.eth.block_number, epoch_root_file, root_b)
        except SystemExit:
            raise
        except Exception as exc:
            sys.exit(f"BLOCKED: VEIL_RPC2 cross-check failed: {exc}")
        if reasons:
            sys.exit(f"BLOCKED: RPC disagreement: {'; '.join(reasons)}")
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

    raw_ephemerals = load_json_strict(os.path.join(BASE, "secrets", "ephemeral-keys.json"))
    if not isinstance(raw_ephemerals, list) or not raw_ephemerals:
        sys.exit("BLOCKED: secrets/ephemeral-keys.json must be a non-empty array")
    try:
        ephemerals = [Account.from_key(e["key"]) for e in raw_ephemerals]
    except Exception as exc:
        sys.exit(f"BLOCKED: secrets/ephemeral-keys.json malformed ({exc})")
    if len({a.address.lower() for a in ephemerals}) != len(ephemerals):
        sys.exit("BLOCKED: duplicate ephemeral keys in secrets/ephemeral-keys.json")
    if len(ephemerals) != epoch[3]:
        sys.exit(f"BLOCKED: {len(ephemerals)} ephemeral keys != on-chain "
                 f"leafCount {epoch[3]} (wrong epoch/vault file?)")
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
    if "0x" + level[0].hex() != epoch_root_file:
        sys.exit("BLOCKED: locally rebuilt root != deploy-output epoch_root")

    stealth_path = os.path.join(
        BASE, "secrets", f"stealth-claim-{vault_addr.lower()}-{epoch_id}.json")
    if not os.path.exists(stealth_path):
        # FINAL-A: tmp+os.link is atomic no-overwrite. The previous
        # mkstemp+os.replace let two concurrent runs each generate a
        # stealth, the loser's replace clobbering the winner's key
        # file after the winner had read its address -- claimed funds
        # to an address whose only key file was overwritten.
        candidate = Account.create()
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(stealth_path))
        try:
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump({"address": candidate.address, "key": candidate.key.hex()}, f)
                f.flush(); os.fsync(f.fileno())
            try:
                os.link(tmp, stealth_path)
            except FileExistsError:
                pass  # concurrent run won; load its complete file below
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
    try:
        os.chmod(stealth_path, 0o600)  # never leave a claim key loose
    except OSError:
        pass
    try:
        stealth = Account.from_key(load_json_strict(stealth_path)["key"])
    except Exception as exc:
        sys.exit(f"BLOCKED: stealth key file {stealth_path} unreadable ({exc}); "
                 "do not delete it -- it may hold claimed funds")
    if vault.functions.stealthClaimed(stealth.address).call():
        # BUG-HUNT-10: NEVER tell the operator to delete this file -- if a
        # prior run broadcast and then crashed, this stealth already holds
        # the claimed funds and this file is its only key.
        sys.exit("BLOCKED: stealth already claimed on-chain. Do NOT delete "
                 f"{stealth_path}: it may hold claimed funds. Check its balance; "
                 "for a further claim use a new epoch/vault stealth file.")
    # BUG-HUNT-13B/15B: stealth/ephemeral freshness gate before signing.
    # On-chain, code-bearing stealth/ephemeral reverts (sweeper delegate),
    # but dust-marking cannot be rejected on-chain without turning marking
    # into claim DoS, so history is checked here. 15B: the check covers
    # ERC20 quote/tax-token dust (native-only checks missed it: 1 wei of
    # quote token marks a leaked stealth with nonce/native/code all
    # clean) and the ephemeral's own history (an ephemeral funded from
    # the holder wallet names its funder once claim calldata reveals it).
    erc20_abi = [{"name": "balanceOf", "type": "function", "stateMutability": "view",
                  "inputs": [{"type": "address"}], "outputs": [{"type": "uint256"}]}]

    def token_balances(addr):
        bals = []
        for getter in ("quoteToken", "taxToken"):
            try:
                token = getattr(vault.functions, getter)().call()
            except Exception as exc:
                sys.exit(f"BLOCKED: cannot read vault {getter} for freshness check: {exc}")
            if int(token, 16) == 0:
                continue
            try:
                bals.append(w3.eth.contract(address=token, abi=erc20_abi)
                            .functions.balanceOf(addr).call())
            except Exception as exc:
                sys.exit(f"BLOCKED: cannot read {getter} balanceOf({addr}) "
                         f"for freshness check: {exc}")
        return bals

    eph_reasons = freshness_reasons(
        len(w3.eth.get_code(eph.address)),
        w3.eth.get_transaction_count(eph.address),
        w3.eth.get_balance(eph.address),
        token_balances(eph.address))
    if eph_reasons and "--allow-marked-ephemeral" not in sys.argv:
        sys.exit(f"BLOCKED: ephemeral address is not fresh ({', '.join(eph_reasons)}): "
                 "code-bearing ephemerals revert on-chain, and a funded/used "
                 "ephemeral links the claim to its funding history. Use a "
                 "fresh ephemeral, or pass --allow-marked-ephemeral to "
                 "accept the link")
    stealth_reasons = freshness_reasons(
        len(w3.eth.get_code(stealth.address)),
        w3.eth.get_transaction_count(stealth.address),
        w3.eth.get_balance(stealth.address),
        token_balances(stealth.address))
    if stealth_reasons and "--allow-marked-stealth" not in sys.argv:
        sys.exit(f"BLOCKED: stealth address is not fresh ({', '.join(stealth_reasons)}): "
                 "it may be dust-marked (native or ERC20) / previously used "
                 "and claiming to it links the claim. Rename "
                 f"{stealth_path} aside (do not delete; it may hold "
                 "funds) and re-run for a fresh stealth, or pass "
                 "--allow-marked-stealth to accept the link")
    print(f"ephemeral={eph.address} stealth={stealth.address} proof_len={len(proof)}")

    # BUG-HUNT-10 (Critical): never blind-sign an RPC-supplied digest. A
    # hijacked/fake RPC can return claimDigest(epoch, attackerStealth) and
    # the ephemeral would sign a valid theft. Recompute locally and only
    # sign our own digest; RPC value is a cross-check, not the source.
    # BUG-HUNT-13C: EIP-712 typed-data digest (domain VeilVault/1).
    # Wallet signers use eth_signTypedData_v4 over the same fields and
    # see them rendered; this script holds the ephemeral key and signs
    # the locally recomputed digest directly. Legacy personal_sign
    # digests (v11 and earlier) do not verify against this version.
    def word_addr(a):
        return bytes(12) + bytes.fromhex(a[2:])
    domain_separator = keccak(
        keccak(b"EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)")
        + keccak(b"VeilVault") + keccak(b"1")
        + (97).to_bytes(32, "big") + word_addr(vault_addr))
    struct_hash = keccak(
        keccak(b"Claim(uint256 epochId,address stealthRecipient)")
        + epoch_id.to_bytes(32, "big") + word_addr(stealth.address))
    digest = keccak(b"\x19\x01" + domain_separator + struct_hash)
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

    # BUG-HUNT-12B: one broadcaster at a time. Two concurrent runs pick
    # the same ephemeral/stealth/nonce; one reverts and burns gas. Stale
    # locks (>15 min, longer than the 180s receipt wait) are broken.
    lock_path = os.path.join(BASE, "secrets", f"claim-{vault_addr}-{epoch_id}.lock")
    try:
        lock_fd = os.open(lock_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        age = time.time() - os.path.getmtime(lock_path)
        if age < 900:
            sys.exit(f"BLOCKED: another claim run holds {lock_path} "
                     f"({age:.0f}s old); wait for it or remove the lock if "
                     "you are sure no claim process is running")
        os.unlink(lock_path)
        lock_fd = os.open(lock_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.write(lock_fd, str(os.getpid()).encode())
    os.close(lock_fd)
    try:
        # FINAL-A pending gate: a previous run that crashed after
        # broadcast left claim-pending.json; if that tx is still
        # pending/unknown, broadcasting again double-claims (one
        # reverts, gas burned) and overwriting the pending record
        # loses the first tx hash. Only a known-reverted pending tx
        # (archived) or --ignore-pending lets this run proceed.
        pending_path = os.path.join(BASE, "claim-pending.json")
        if os.path.exists(pending_path) and "--ignore-pending" not in sys.argv:
            try:
                pending = load_json_strict(pending_path)
            except Exception as exc:
                sys.exit(f"BLOCKED: claim-pending.json unreadable ({exc}); "
                         "inspect it before claiming again")
            # VERIFY low (v18): the gate applies to ANY pending record,
            # not only same vault/epoch -- otherwise a cross-epoch run
            # silently overwrote the previous record at checkpoint time.
            if isinstance(pending, dict) and pending.get("tx"):
                same_claim = (str(pending.get("vault", "")).lower() == vault_addr.lower()
                              and pending.get("epoch_id") == epoch_id)
                ptx = pending.get("tx", "")
                try:
                    preceipt = w3.eth.get_transaction_receipt(ptx)
                    pstatus = preceipt.status
                except Exception:
                    pstatus = None
                if pstatus == 1 and same_claim:
                    sys.exit(f"BLOCKED: pending claim tx {ptx} already landed "
                             "successfully; do not claim again with this stealth")
                if pstatus is None:
                    sys.exit(f"BLOCKED: previous claim tx {ptx} is still pending/"
                             "unknown on-chain; wait for it or pass "
                             "--ignore-pending if you have verified it will "
                             "never land")
                archive = pending_path + f".bak-{time.time_ns()}"
                os.replace(pending_path, archive)
                print(f"previous pending claim {'landed (other vault/epoch)' if pstatus == 1 else 'reverted'}; archived record to {archive}")
        text = open(os.path.join(BASE, "secrets", "testnet-wallet.txt")).read()
        m = re.search(r"Private key:\s*(0x[0-9a-fA-F]{64})", text)
        if not m:
            sys.exit("BLOCKED: relay key not found in secrets/testnet-wallet.txt")
        relay = Account.from_key(m.group(1))
        check_rpc_fresh("before broadcast")  # BUG-HUNT-16B recheck
        # BUG-HUNT-11B: estimate instead of a fixed 500k (proof depth / quote
        # token cost vary); cap the estimate so a lying RPC cannot inflate it.
        try:
            est = vault.functions.claim(*args).estimate_gas({"from": relay.address})
        except Exception as exc:
            sys.exit(f"BLOCKED: claim estimate_gas reverted (state changed?): {exc}")
        gas = min(max(int(est * 1.2), 100_000), 2_000_000)
        tx = vault.functions.claim(*args).build_transaction({
            "from": relay.address, "gas": gas,
            "nonce": w3.eth.get_transaction_count(relay.address, "pending"),
            "chainId": 97, "gasPrice": min(max(w3.eth.gas_price, 100_000_000), 50_000_000_000)})  # BUG-HUNT-10: cap RPC-quoted gasPrice
        signed = relay.sign_transaction(tx)
        tx_hash = "0x" + keccak(signed.raw_transaction).hex()
        # Checkpoint BEFORE broadcast: a crash after send must not lose the
        # tx hash / stealth pairing (the stealth file alone does not say
        # which tx paid it).
        atomic_write_json(os.path.join(BASE, "claim-pending.json"), {
            "tx": tx_hash, "stealth": stealth.address, "ephemeral": eph.address,
            "epoch_id": epoch_id, "vault": vault_addr, "broadcast_at": int(time.time())})
        h = w3.eth.send_raw_transaction(signed.raw_transaction)
        print(f"claim broadcast tx={h.hex()}")
        receipt = w3.eth.wait_for_transaction_receipt(h, timeout=180)
        print(f"claim tx={h.hex()} status={receipt.status} gas={receipt.gasUsed}")
        if receipt.status != 1:
            sys.exit(f'BLOCKED: claim tx reverted status={receipt.status}')
        # FINAL-A: quote token from chain, not deploy-output (which
        # never wrote a "quote" key, so a hardcoded MockUSD default
        # silently reported the wrong balance; native-quote vaults
        # crashed here after a successful claim).
        quote_token = vault.functions.quoteToken().call()
        if int(quote_token, 16) == 0:
            bal = w3.eth.get_balance(stealth.address)
            decimals = 18
        else:
            usd = w3.eth.contract(address=quote_token,
                                  abi=[{"name": "balanceOf", "type": "function", "stateMutability": "view",
                                        "inputs": [{"type": "address"}], "outputs": [{"type": "uint256"}]},
                                       {"name": "decimals", "type": "function", "stateMutability": "view",
                                        "inputs": [], "outputs": [{"type": "uint8"}]}])
            bal = usd.functions.balanceOf(stealth.address).call()
            try:
                decimals = min(int(usd.functions.decimals().call()), 36)
            except Exception:
                decimals = 18
        whole, frac = divmod(bal, 10 ** decimals)
        print(f"stealth quote balance={whole}.{frac:0{decimals}d} (raw {bal}, decimals {decimals})")
        claim_output_path = os.path.join(BASE, "claim-output.json")
        if os.path.exists(claim_output_path):
            os.replace(claim_output_path,
                       claim_output_path + f".bak-{time.time_ns()}")
        atomic_write_json(claim_output_path, {
            "tx": h.hex(), "status": receipt.status, "stealth": stealth.address,
            "ephemeral": eph.address, "epoch_id": epoch_id, "vault": vault_addr})
        # VERIFY low (v18): retire the pending record on success so the
        # next epoch does not inherit (or overwrite) a landed claim.
        try:
            os.replace(os.path.join(BASE, "claim-pending.json"),
                       os.path.join(BASE, f"claim-pending.json.done-{time.time_ns()}"))
        except OSError:
            pass
    finally:
        # Only remove our own lock: if it went stale and another run
        # broke/recreated it, unlinking theirs admits a third runner.
        try:
            with open(lock_path) as f:
                if f.read().strip() == str(os.getpid()):
                    os.unlink(lock_path)
        except OSError:
            pass


if __name__ == "__main__":
    main()

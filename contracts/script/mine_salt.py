"""Mine a Flap launch salt whose predicted tax-token address ends in 0x7777.

Token = EIP-1167 clone of TOKEN_IMPL, CREATE2-deployed by the Portal.
Usage: python mine_salt.py [seed-prefix]
"""
import secrets
import sys

from eth_hash.auto import keccak

TOKEN_IMPL = bytes.fromhex("7777c57ff7dc441c1715b2e36fa581c48B782222")
PORTAL = bytes.fromhex("000042108465206185A077Edc3F3fd2b49060000")
INIT_HASH = keccak(
    bytes.fromhex("3d602d80600a3d3981f3363d3d373d3d3d363d73")
    + TOKEN_IMPL
    + bytes.fromhex("5af43d82803e903d91602b57fd5bf3")
)


def main() -> None:
    # BUG-HUNT-10: default seed must be secret entropy, not the published
    # deterministic "veil-demo-" (anyone could precompute/lock the same
    # salt and squat the predicted token). Explicit argv prefix remains
    # for reproducibility tests only; it is visible in the process list.
    if len(sys.argv) > 2:
        sys.exit("usage: mine_salt.py [seed-prefix]  (no prefix = secret entropy)")
    prefix = sys.argv[1] if len(sys.argv) > 1 else secrets.token_hex(16)
    if not prefix:
        sys.exit("BLOCKED: empty seed prefix would mine a publicly predictable salt")
    if prefix.startswith("-") or not prefix.strip():
        sys.exit("BLOCKED: seed prefix looks like a flag/blank; omit it for secret entropy")
    i = 0
    while True:
        i += 1
        salt = keccak(f"{prefix}{i}".encode())
        addr = keccak(b"\xff" + PORTAL + salt + INIT_HASH)[-20:]
        if addr[-2:] == bytes.fromhex("7777"):
            print(f"iterations={i}")
            print(f"salt=0x{salt.hex()}")
            print(f"predicted_token=0x{addr.hex()}")
            return


if __name__ == "__main__":
    main()

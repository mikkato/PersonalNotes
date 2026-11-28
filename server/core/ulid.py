import os, time
ENC = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"  # Crockford base32

def ulid() -> str:
    t = int(time.time() * 1000)
    b = t.to_bytes(6, "big") + os.urandom(10)
    n = int.from_bytes(b, "big")
    out = []
    for _ in range(26):
        out.append(ENC[n & 31]); n >>= 5
    return "".join(reversed(out))

def valid_ulid(s: str) -> bool:
    if len(s) != 26: return False
    try:
        for ch in s: ENC.index(ch.upper())
        return True
    except ValueError:
        return False

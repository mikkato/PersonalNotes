"""Cross-check argon2-cffi Type.ID against phc-winner-argon2 reference vectors
(src/test.c, Argon2id v=19). Note: the Argon2 RFC is 9106, not 9126."""
import pytest
from argon2.low_level import Type, hash_secret_raw

# (password, salt, t, m_kib, p, out_len, expected_hex)
REF_VECTORS = [
    ("password", "somesalt", 2, 65536, 1, 32,
     "09316115d5cf24ed5a15a31a3ba326e5cf32edc24702987c02b6566f61913cf7"),
    ("password", "somesalt", 2, 262144, 1, 32,
     "78fe1ec91fb3aa5657d72e710854e4c3d9b9198c742f9616c2f085bed95b2e8c"),
    ("password", "somesalt", 2, 256, 1, 32,
     "9dfeb910e80bad0311fee20f9c0e2b12c17987b4cac90c2ef54d5b3021c68bfe"),
    ("password", "somesalt", 2, 256, 2, 32,
     "6d093c501fd5999645e0ea3bf620d7b8be7fd2db59c20d9fff9539da2bf57037"),
    ("password", "somesalt", 1, 65536, 1, 32,
     "f6a5adc1ba723dddef9b5ac1d464e180fcd9dffc9d1cbf76cca2fed795d9ca98"),
    ("password", "somesalt", 4, 65536, 1, 32,
     "9025d48e68ef7395cca9079da4c4ec3affb3c8911fe4f86d1a2520856f63172c"),
    ("differentpassword", "somesalt", 2, 65536, 1, 32,
     "0b84d652cf6b0c4beaef0dfe278ba6a80df6696281d7e0d2891b817d8c458fde"),
    ("password", "diffsalt", 2, 65536, 1, 32,
     "bdf32b05ccc42eb15d58fd19b1f856b113da1e9a5874fdcc544308565aa8141c"),
]


@pytest.mark.parametrize("pw,salt,t,m,p,l,exp", REF_VECTORS,
                         ids=[f"t{v[2]}-m{v[3]}-p{v[4]}" for v in REF_VECTORS])
def test_argon2id_reference(pw, salt, t, m, p, l, exp):
    got = hash_secret_raw(pw.encode(), salt.encode(), time_cost=t,
                          memory_cost=m, parallelism=p, hash_len=l,
                          type=Type.ID)
    assert got.hex() == exp

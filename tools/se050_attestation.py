#!/usr/bin/env python3
"""Verify an NXP SE050 key attestation before a meter key is registered (aver-meter-readings/1, B2; TechUpgrade #9).

A live meter key is generated inside the SE050, sign-only, never exported; the chip attests it (NXP AN12413,
ReadObject with attestation). Before registering a meter key, Averato checks, independently of TechUpgrade's tools:

  1. the response parses as TLVs 0x41..0x46, each exactly once, in order, nothing left over (read by tag, not by
     offset);
  2. the attestation certificate's chain verifies up to a TRUSTED ROOT: NXP's real roots (tools/nxp-roots/*.pem);
     a test root only with --allow-test-root (the test city), never on live;
  3. the chip id (0x45) equals the attestation certificate's serialNumber;
  4. the signature (0x46, ECDSA P-256/SHA-256, DER) verifies over the bytes of 0x41..0x45 exactly as sent;
  5. the freshness (0x44) is OUR challenge (no replayed attestation);
  6. the attributes (0x42): the object id expected, policy sign-only (0x01), origin generated inside (0x01);
  7. the attested key (0x41, Ed25519) is the key being registered.

    python3 se050_attestation.py attestation.json --challenge <hex> --key <ak_… | hex> --object 0x20000001 [--allow-test-root]

Exit 0 and the key's ak_ form when every check passes; exit 1 otherwise. Needs python3-cryptography.
"""
import argparse, datetime, glob, hashlib, json, os, sys
from cryptography import x509
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID

TAGS = (0x41, 0x42, 0x43, 0x44, 0x45, 0x46)
B58 = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"


def ak(raw: bytes) -> str:
    """The æternity account form of a 32-byte Ed25519 public key (base58check, 4-byte double-SHA-256 checksum)."""
    data = raw + hashlib.sha256(hashlib.sha256(raw).digest()).digest()[:4]
    n, out = int.from_bytes(data, "big"), ""
    while n:
        n, r = divmod(n, 58)
        out = B58[r] + out
    return "ak_" + "1" * (len(data) - len(data.lstrip(b"\0"))) + out


def from_ak(s: str) -> bytes:
    n = 0
    for c in s[3:]:
        n = n * 58 + B58.index(c)
    data = n.to_bytes(36, "big")
    raw, check = data[:32], data[32:]
    if hashlib.sha256(hashlib.sha256(raw).digest()).digest()[:4] != check:
        raise ValueError("bad ak_ checksum")
    return raw


def tlvs(b: bytes):
    """[(tag, value, start, end)] with BER lengths; refuses anything malformed or left over."""
    out, i = [], 0
    while i < len(b):
        tag, start = b[i], i
        i += 1
        if i >= len(b):
            raise ValueError("truncated")
        ln = b[i]; i += 1
        if ln & 0x80:
            k = ln & 0x7F
            if k == 0 or k > 2 or i + k > len(b):
                raise ValueError("bad length")
            ln = int.from_bytes(b[i:i + k], "big"); i += k
        if i + ln > len(b):
            raise ValueError("truncated value")
        out.append((tag, b[i:i + ln], start, i + ln))
        i += ln
    return out


def verify_issued_by(cert, issuer):
    issuer.public_key().verify(cert.signature, cert.tbs_certificate_bytes, ec.ECDSA(cert.signature_hash_algorithm))
    if cert.issuer != issuer.subject:
        raise ValueError("issuer name differs")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("attestation"); ap.add_argument("--challenge", required=True); ap.add_argument("--key", required=True)
    ap.add_argument("--object", default=None, help="the expected object id, e.g. 0x20000001")
    ap.add_argument("--allow-test-root", action="store_true", help="the test city only: trust the root sent with the attestation")
    ap.add_argument("--roots", default=os.path.join(os.path.dirname(__file__), "nxp-roots"))
    a = ap.parse_args()
    d = json.load(open(a.attestation))
    checks, ok = [], True

    def check(name, cond, detail=""):
        nonlocal ok
        checks.append((name, bool(cond), detail)); ok = ok and bool(cond)

    # 1. the response, read by tag
    resp = bytes.fromhex(d["response_hex"])
    try:
        t = tlvs(resp)
        tags = [x[0] for x in t]
        check("1 response: TLVs 0x41..0x46, each once, in order", tags == list(TAGS), " ".join(f"{x:#04x}" for x in tags))
    except ValueError as e:
        check("1 response parses", False, str(e)); t = []
    v = {x[0]: x for x in t}
    if not all(k in v for k in TAGS):
        report(checks, False); return
    signed = resp[v[0x41][2]:v[0x45][3]]

    # 2. the chain to a trusted root
    pem = d["chain_pem"]
    leaf = x509.load_pem_x509_certificate(pem["attestation_certificate"].encode())
    inter = x509.load_pem_x509_certificate(pem["intermediate"].encode())
    sent_root = x509.load_pem_x509_certificate((pem.get("root") or pem.get("TEST_ROOT")).encode())
    trusted = [x509.load_pem_x509_certificate(open(f, "rb").read()) for f in sorted(glob.glob(os.path.join(a.roots, "*.pem")))]
    if a.allow_test_root:
        trusted.append(sent_root)
    root = next((r for r in trusted if r.subject == inter.issuer), None)
    now = datetime.datetime.now(datetime.timezone.utc)
    try:
        if root is None:
            raise ValueError("the chain's root is not trusted (NXP's roots only" + ("" if a.allow_test_root else "; a test root needs --allow-test-root") + ")")
        verify_issued_by(leaf, inter); verify_issued_by(inter, root); verify_issued_by(root, root)
        for c in (leaf, inter, root):
            nb = getattr(c, "not_valid_before_utc", None) or c.not_valid_before.replace(tzinfo=datetime.timezone.utc)
            na = getattr(c, "not_valid_after_utc", None) or c.not_valid_after.replace(tzinfo=datetime.timezone.utc)
            if not (nb <= now <= na):
                raise ValueError(f"not valid now: {c.subject.rfc4514_string()}")
        for c in (inter, root):
            bc = c.extensions.get_extension_for_class(x509.BasicConstraints).value
            if not bc.ca:
                raise ValueError(f"not a CA: {c.subject.rfc4514_string()}")
        check("2 chain verifies to a trusted root", True, root.subject.rfc4514_string())
    except Exception as e:
        check("2 chain verifies to a trusted root", False, str(e))

    # 3. the chip id is the certificate's
    serial = leaf.subject.get_attributes_for_oid(NameOID.SERIAL_NUMBER)
    check("3 chip id = the certificate's serialNumber", serial and serial[0].value.lower() == v[0x45][1].hex(), v[0x45][1].hex())

    # 4. the signature over 0x41..0x45 as sent
    try:
        leaf.public_key().verify(v[0x46][1], signed, ec.ECDSA(hashes.SHA256()))
        check("4 signature over 0x41..0x45 verifies", True)
    except Exception as e:
        check("4 signature over 0x41..0x45 verifies", False, type(e).__name__)

    # 5. our own challenge
    check("5 freshness is our challenge", v[0x44][1] == bytes.fromhex(a.challenge), v[0x44][1].hex())

    # 6. object, policy sign-only, generated inside
    attrs = v[0x42][1]
    good = len(attrs) == 7
    obj = attrs[:4].hex() if good else ""
    want_obj = (a.object or "").lower().removeprefix("0x")
    check("6 attributes: object, sign-only, generated inside",
          good and attrs[5] == 0x01 and attrs[6] == 0x01 and (not want_obj or obj == want_obj),
          f"object 0x{obj} type {attrs[4]:#04x} policy {attrs[5]:#04x} origin {attrs[6]:#04x}" if good else "bad length")

    # 7. the key being registered
    key = v[0x41][1]
    want = from_ak(a.key) if a.key.startswith("ak_") else bytes.fromhex(a.key)
    check("7 attested key = the key being registered", len(key) == 32 and key == want, ak(key) if len(key) == 32 else "")

    if a.allow_test_root:
        checks.append(("  TEST ROOT ALLOWED: valid on the test city only, never on live", True, ""))
    report(checks, ok, ak(key) if ok else None)


def report(checks, ok, key=None):
    for name, c, detail in checks:
        print(f"{'PASS' if c else 'FAIL'}  {name}" + (f"  ({detail})" if detail else ""))
    print(("OK: register " + key) if ok else "REFUSED: do not register this key")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()

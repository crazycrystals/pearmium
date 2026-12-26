#!/usr/bin/env python3
"""Generate the self-signed RSA-3072 Windows signing key + cert on the build box.

Used by 21-package-win.py for PE Authenticode signing (osslsigncode) and
for signing the Windows update manifest envelope verified by windows/pear-updater.ps1.
Refuses to overwrite an existing key.
"""

import datetime
import hashlib
import os
import sys

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

PEAR_ROOT = os.environ.get("PEAR_ROOT") or os.path.dirname(os.path.abspath(__file__))
PEAR_DIR = os.environ.get("PEAR_WIN_SIGNING_DIR") or os.path.join(PEAR_ROOT, "signing", "win")
KEY = os.path.join(PEAR_DIR, "pearmium-win.key")
CRT = os.path.join(PEAR_DIR, "pearmium-win.crt")


def main():
    if os.path.exists(KEY) or os.path.exists(CRT):
        sys.exit("refusing: %s already exists (re-keying orphans every installed updater)" % PEAR_DIR)
    os.makedirs(PEAR_DIR, mode=0o700, exist_ok=True)
    os.chmod(PEAR_DIR, 0o700)

    key = rsa.generate_private_key(public_exponent=65537, key_size=3072)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Pearmium Windows Signing")])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (x509.CertificateBuilder()
            .subject_name(name).issuer_name(name)
            .public_key(key.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(now - datetime.timedelta(days=1))
            # Long on purpose: no timestamping authority, so Authenticode
            # signatures stop validating when the certificate expires.
            .not_valid_after(now + datetime.timedelta(days=3650))
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
            .add_extension(x509.KeyUsage(digital_signature=True, content_commitment=False,
                                         key_encipherment=False, data_encipherment=False,
                                         key_agreement=False, key_cert_sign=False, crl_sign=False,
                                         encipher_only=False, decipher_only=False), critical=True)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.CODE_SIGNING]), critical=True)
            .sign(key, hashes.SHA256()))

    fd = os.open(KEY, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(key.private_bytes(serialization.Encoding.PEM,
                                  serialization.PrivateFormat.PKCS8,
                                  serialization.NoEncryption()))
    with open(CRT, "wb") as f:
        f.write(cert.public_bytes(serialization.Encoding.PEM))

    der = cert.public_bytes(serialization.Encoding.DER)
    print("key  : %s (0600)" % KEY)
    print("cert : %s (copy public cert to signing/pearmium-win.crt if used by tests)" % CRT)
    print("thumbprint (sha1, as Windows shows it): %s" % hashlib.sha1(der).hexdigest().upper())
    print("sha256: %s" % hashlib.sha256(der).hexdigest())


if __name__ == "__main__":
    main()

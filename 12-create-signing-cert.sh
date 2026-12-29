#!/usr/bin/env bash
# Create a local self-signed code-signing identity in login.keychain-db for macOS.
# A stable cert identity preserves the Chromium Safe Storage Keychain ACL across updates.
set -euo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

PEAR_CN="${PEAR_CN:-Pear Chromium Signing}"
PEAR_DIR="$HOME/Library/Application Support/PearChromium/signing"
PEAR_KEY="$PEAR_DIR/pearsign.key"
PEAR_CRT="$PEAR_DIR/pearsign.crt"
PEAR_P12="$PEAR_DIR/pearsign.p12"
PEAR_CONF="$PEAR_DIR/pearsign.cnf"
PEAR_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
# 10 years - we do not want this silently expiring mid-update one day.
PEAR_DAYS=3650

# Create identity only when missing.

mkdir -p "$PEAR_DIR"
chmod 700 "$PEAR_DIR"

if security find-identity -v -p codesigning 2>/dev/null | grep -Fq -- "$PEAR_CN"; then
  say "identity '$PEAR_CN' already exists - nothing to do"
  security find-identity -v -p codesigning | grep -F -- "$PEAR_CN"
  exit 0
fi

say "[1/5] writing openssl config (codeSigning EKU is required)"
cat > "$PEAR_CONF" <<PEAREOF
[ req ]
default_md         = sha256
prompt             = no
distinguished_name = dn
x509_extensions    = v3_codesign

[ dn ]
CN = $PEAR_CN

[ v3_codesign ]
basicConstraints       = critical,CA:false
# codesign REQUIRES the Code Signing EKU; without it the identity is ignored.
extendedKeyUsage       = critical,codeSigning
keyUsage               = critical,digitalSignature
subjectKeyIdentifier   = hash
PEAREOF

umask 077
say "[2/5] generating key + self-signed certificate (valid ${PEAR_DAYS}d)"
/usr/bin/openssl req -x509 -newkey rsa:3072 -sha256 \
  -days "$PEAR_DAYS" -nodes \
  -keyout "$PEAR_KEY" -out "$PEAR_CRT" \
  -config "$PEAR_CONF" 2>/dev/null
chmod 600 "$PEAR_KEY"
# NOTE: macOS ships LibreSSL, which has no `x509 -ext`. Use -text and grep.
/usr/bin/openssl x509 -in "$PEAR_CRT" -noout -subject -dates | sed 's/^/    /'
/usr/bin/openssl x509 -in "$PEAR_CRT" -noout -text \
  | grep -A1 "Extended Key Usage" | sed 's/^/    /'

say "[3/5] bundling into PKCS#12 for keychain import"
PEAR_P12_PASS=$(/usr/bin/openssl rand -hex 24)
export PEAR_P12_PASS
/usr/bin/openssl pkcs12 -export \
  -inkey "$PEAR_KEY" -in "$PEAR_CRT" \
  -name "$PEAR_CN" -passout env:PEAR_P12_PASS \
  -out "$PEAR_P12" 2>/dev/null \
  || /usr/bin/openssl pkcs12 -export -legacy \
       -inkey "$PEAR_KEY" -in "$PEAR_CRT" \
       -name "$PEAR_CN" -passout env:PEAR_P12_PASS \
       -out "$PEAR_P12"
chmod 600 "$PEAR_P12"

say "[4/5] importing into login keychain"
# -T /usr/bin/codesign pre-authorises codesign to use the private key so signing
# does not prompt on every single nested binary.
security import "$PEAR_P12" \
  -k "$PEAR_KEYCHAIN" \
  -P "$PEAR_P12_PASS" \
  -T /usr/bin/codesign \
  -T /usr/bin/security \
  2>&1 | sed 's/^/    /'
unset PEAR_P12_PASS
rm -f "$PEAR_P12"

say "[5/5] trusting it for code signing"
warn "macOS will ask for your login password to modify the trust settings"
# trustRoot for a self-signed leaf; scoped to code signing only, user domain.
security add-trusted-cert -d -r trustRoot \
  -p codeSign \
  -k "$PEAR_KEYCHAIN" \
  "$PEAR_CRT" 2>&1 | sed 's/^/    /' \
  || warn "add-trusted-cert failed; codesign may still work since the key is present"

echo
say "available code-signing identities now:"
security find-identity -v -p codesigning 2>&1 | sed 's/^/    /'

echo
if security find-identity -v -p codesigning 2>/dev/null | grep -Fq -- "$PEAR_CN"; then
  say "SUCCESS - use identity: $PEAR_CN"
  echo "    pass to updater/codesign as PEAR_IDENTITY='$PEAR_CN'"
else
  die "identity did not become valid for codesigning - check the trust step above"
fi

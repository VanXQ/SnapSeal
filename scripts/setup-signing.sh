#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="${SNAPSEAL_SIGN_IDENTITY:-SnapSeal Local CodeSign}"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "$KEYCHAIN" | grep -Fq "\"${CERT_NAME}\""; then
    echo "Code signing identity '${CERT_NAME}' already exists in ${KEYCHAIN}."
    exit 0
fi

OPENSSL_BIN="$(command -v openssl)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "${TMP_DIR}/codesign.cnf" <<EOF
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_codesign
prompt = no

[req_distinguished_name]
CN = ${CERT_NAME}

[v3_codesign]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

"$OPENSSL_BIN" req -x509 -newkey rsa:2048 -nodes \
    -keyout "${TMP_DIR}/key.pem" \
    -out "${TMP_DIR}/cert.pem" \
    -days 3650 \
    -config "${TMP_DIR}/codesign.cnf"

P12_PASS="snapseal-local-import"
if "$OPENSSL_BIN" pkcs12 -help 2>&1 | grep -q -- "-legacy"; then
    "$OPENSSL_BIN" pkcs12 -export -legacy \
        -inkey "${TMP_DIR}/key.pem" \
        -in "${TMP_DIR}/cert.pem" \
        -out "${TMP_DIR}/cert.p12" \
        -passout "pass:${P12_PASS}"
else
    "$OPENSSL_BIN" pkcs12 -export \
        -inkey "${TMP_DIR}/key.pem" \
        -in "${TMP_DIR}/cert.pem" \
        -out "${TMP_DIR}/cert.p12" \
        -passout "pass:${P12_PASS}"
fi

security import "${TMP_DIR}/cert.p12" \
    -k "$KEYCHAIN" \
    -P "$P12_PASS" \
    -T /usr/bin/codesign \
    -T /usr/bin/security

echo "Marking '${CERT_NAME}' as trusted for code signing (macOS may prompt for your login password / Touch ID)..."
security add-trusted-cert -p codeSign -k "$KEYCHAIN" "${TMP_DIR}/cert.pem"

security find-identity -v -p codesigning "$KEYCHAIN" | grep -F "\"${CERT_NAME}\""
echo "Done: '${CERT_NAME}' is ready for stable TCC-preserving local builds."

#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="${SNAPSEAL_SIGN_IDENTITY:-SnapSeal Local CodeSign}"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

if [[ -z "$CERT_NAME" || "$CERT_NAME" == *'"'* || "$CERT_NAME" == *$'\n'* || "$CERT_NAME" == *$'\r'* ]]; then
    echo "Error: SNAPSEAL_SIGN_IDENTITY must be non-empty and must not contain double quotes or newlines." >&2
    exit 1
fi

umask 077

VALID_IDENTITIES="$(security find-identity -v -p codesigning "$KEYCHAIN")"
VALID_MATCHES=0
while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]{40})[[:space:]]+\"([^\"]+)\"([[:space:]]|$) ]]; then
        if [[ "${BASH_REMATCH[2]}" == "$CERT_NAME" ]]; then
            VALID_MATCHES=$((VALID_MATCHES + 1))
        fi
    fi
done <<< "$VALID_IDENTITIES"

if (( VALID_MATCHES == 1 )); then
    echo "Code signing identity '${CERT_NAME}' already exists in ${KEYCHAIN}."
    exit 0
elif (( VALID_MATCHES > 1 )); then
    echo "Error: Multiple valid code signing identities named '${CERT_NAME}' exist in ${KEYCHAIN}." >&2
    echo "Remove duplicate '${CERT_NAME}' entries in Keychain Access and retry." >&2
    exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Check for an existing untrusted identity (certificate + private key) before generating a new keypair.
ALL_IDENTITIES="$(security find-identity -p codesigning "$KEYCHAIN")"
UNTRUSTED_MATCHES=0
IN_VALID_SECTION=false
while IFS= read -r line; do
    if [[ "$line" == *"Valid identities only"* ]]; then
        IN_VALID_SECTION=true
    fi
    if [[ "$IN_VALID_SECTION" == true ]]; then
        continue
    fi
    if [[ "$line" =~ ^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]{40})[[:space:]]+\"([^\"]+)\"([[:space:]]|$) ]]; then
        if [[ "${BASH_REMATCH[2]}" == "$CERT_NAME" ]]; then
            UNTRUSTED_MATCHES=$((UNTRUSTED_MATCHES + 1))
        fi
    fi
done <<< "$ALL_IDENTITIES"

if (( UNTRUSTED_MATCHES > 1 )); then
    echo "Error: Multiple untrusted '${CERT_NAME}' identities already exist in ${KEYCHAIN}." >&2
    echo "Remove duplicate '${CERT_NAME}' entries in Keychain Access and re-run this script." >&2
    exit 1
elif (( UNTRUSTED_MATCHES == 1 )); then
    EXISTING_PEM="${TMP_DIR}/existing.pem"
    security find-certificate -a -c "$CERT_NAME" -p "$KEYCHAIN" > "$EXISTING_PEM"
    CERT_COUNT="$(grep -c "BEGIN CERTIFICATE" "$EXISTING_PEM" || true)"
    if [[ "$CERT_COUNT" -ne 1 ]]; then
        echo "Error: Expected 1 certificate matching '${CERT_NAME}' in ${KEYCHAIN}, found ${CERT_COUNT}." >&2
        echo "Remove duplicate '${CERT_NAME}' certificates in Keychain Access and re-run this script." >&2
        exit 1
    fi
    echo "Found existing untrusted identity '${CERT_NAME}' in ${KEYCHAIN}; marking it trusted for code signing (macOS may prompt for your login password / Touch ID)..."
    security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$EXISTING_PEM"
else
    if security find-certificate -c "$CERT_NAME" "$KEYCHAIN" >/dev/null 2>&1; then
        echo "Error: Found existing certificate '${CERT_NAME}' in ${KEYCHAIN} without a matching code-signing private key." >&2
        echo "Delete the orphaned '${CERT_NAME}' certificate in Keychain Access and re-run this script." >&2
        exit 1
    fi

    OPENSSL_BIN="$(command -v openssl)"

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

    P12_PASS="$("$OPENSSL_BIN" rand -hex 16)"
    PKCS12_HELP="$("$OPENSSL_BIN" pkcs12 -help 2>&1 || true)"
    if [[ "$PKCS12_HELP" == *"-legacy"* ]]; then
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
        -f pkcs12 \
        -k "$KEYCHAIN" \
        -P "$P12_PASS" \
        -T /usr/bin/codesign \
        -T /usr/bin/security

    echo "Marking '${CERT_NAME}' as trusted for code signing (macOS may prompt for your login password / Touch ID)..."
    security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "${TMP_DIR}/cert.pem"
fi

FINAL_IDENTITIES="$(security find-identity -v -p codesigning "$KEYCHAIN")"
grep -F -- "\"${CERT_NAME}\"" <<< "$FINAL_IDENTITIES"
echo "Done: '${CERT_NAME}' is ready for stable TCC-preserving local builds."

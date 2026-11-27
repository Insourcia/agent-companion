#!/bin/zsh
# Crée une seule fois le certificat de signature auto-signé « Agent Companion Local Signing »
# dans le trousseau de session (spec §12). Une identité stable évite que macOS redemande les
# autorisations (Automatisation, Keychain, notifications) à chaque recompilation.
set -eu
NAME="Agent Companion Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
OPENSSL=/usr/bin/openssl   # LibreSSL : PKCS#12 lisible par `security import`

if security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
  echo "Certificat « $NAME » déjà présent : rien à faire."
  exit 0
fi

WORK=$(mktemp -d)
# La clé privée ne doit pas rester lisible dans la corbeille : ses fichiers sont effacés, le reste part à la corbeille.
trap 'rm -f "$WORK/key.pem" "$WORK/id.p12"; trash "$WORK" 2>/dev/null || true' EXIT
cat > "$WORK/cert.cnf" <<CNF
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no
[ dn ]
CN = $NAME
[ ext ]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF

$OPENSSL req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$WORK/cert.cnf" \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null
PASS=$(uuidgen)
$OPENSSL pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -name "$NAME" \
  -out "$WORK/id.p12" -passout pass:"$PASS"
security import "$WORK/id.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign -T /usr/bin/security
echo "Certificat « $NAME » créé dans le trousseau de session."
security find-identity -p codesigning "$KEYCHAIN" | grep "$NAME" || true

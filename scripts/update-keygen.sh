#!/usr/bin/env bash
# Genera una coppia di chiavi Ed25519 per firmare manifest.json (#90).
#
# Uso: scripts/update-keygen.sh <cartella>
#
# Crea <cartella>/updater-private.pem (permessi 0600, da caricare come segreto
# UPDATER_SIGNING_KEY nell'environment GitHub `release-signing`) e
# <cartella>/updater-public.hex (permessi 0600, 64 caratteri esadecimali).
# Stampa su stdout SOLO la chiave pubblica in esadecimale.
set -euo pipefail

if [[ $# -ne 1 || -z "$1" ]]; then
    echo "Uso: $0 <cartella>" >&2
    exit 2
fi

command -v openssl >/dev/null 2>&1 || { echo "update-keygen: openssl non trovato" >&2; exit 1; }

DIR="$1"
PRIV="$DIR/updater-private.pem"
PUB="$DIR/updater-public.hex"

umask 077
mkdir -p "$DIR"
chmod 700 "$DIR" 2>/dev/null || true

if [[ -e "$PRIV" || -e "$PUB" ]]; then
    echo "update-keygen: file chiave già presenti in '$DIR' (non sovrascrivo)" >&2
    exit 1
fi

openssl genpkey -algorithm ED25519 -out "$PRIV" 2>/dev/null
chmod 0600 "$PRIV"

# SubjectPublicKeyInfo DER per Ed25519 è sempre 44 byte: 12 byte di prefisso
# ASN.1 (302a300506032b6570032100) + 32 byte grezzi della chiave pubblica.
PUB_HEX="$(openssl pkey -in "$PRIV" -pubout -outform DER 2>/dev/null | tail -c 32 | od -An -tx1 | tr -d ' \n')"
if [[ ! "$PUB_HEX" =~ ^[0-9a-f]{64}$ ]]; then
    rm -f "$PRIV"
    echo "update-keygen: estrazione della chiave pubblica fallita" >&2
    exit 1
fi

printf '%s\n' "$PUB_HEX" > "$PUB"
chmod 0600 "$PUB"

printf '%s\n' "$PUB_HEX"

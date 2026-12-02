#!/bin/bash
# Writes the Homebrew cask for one RoomyDisk release, filled from packaging/homebrew/roomydisk.rb.template.
#
#   ./scripts/update-homebrew-cask.sh 1.2.3 <sha256> OUT_FILE
#   ./scripts/update-homebrew-cask.sh 1.2.3 --from-zip build/RoomyDisk-1.2.3.zip OUT_FILE
#
# deploy-prod.yml runs it to update the tap; the check in build.yml runs it with dummy values.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMPLATE="$ROOT/packaging/homebrew/roomydisk.rb.template"

usage() {
    echo "Usage: $0 X.Y.Z SHA256 OUT_FILE" >&2
    echo "       $0 X.Y.Z --from-zip ZIP OUT_FILE" >&2
    exit 1
}

[[ $# -ge 3 ]] || usage
VERSION="$1"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "The version must look like X.Y.Z, got: $VERSION" >&2
    exit 1
fi

if [[ "$2" == "--from-zip" ]]; then
    [[ $# -eq 4 ]] || usage
    ZIP="$3"
    OUT="$4"
    if [[ ! -f "$ZIP" ]]; then
        echo "No such file: $ZIP" >&2
        exit 1
    fi
    SHA256="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
else
    [[ $# -eq 3 ]] || usage
    SHA256="$2"
    OUT="$3"
fi

if [[ ! "$SHA256" =~ ^[0-9A-Fa-f]{64}$ ]]; then
    echo "The sha256 must be 64 hex characters, got: $SHA256" >&2
    exit 1
fi
SHA256="$(printf '%s' "$SHA256" | tr '[:upper:]' '[:lower:]')"

mkdir -p "$(dirname "$OUT")"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@SHA256@/$SHA256/g" "$TEMPLATE" > "$OUT"
if grep -q '@[A-Z0-9_]*@' "$OUT"; then
    echo "The cask still has a placeholder, check $TEMPLATE" >&2
    exit 1
fi
echo "Wrote $OUT for RoomyDisk $VERSION"

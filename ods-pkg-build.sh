#!/usr/bin/env bash
# ods-pkg-build: pack a staging directory into an ODS package (tar.zst + manifest.json)
#
# Usage:
#   ods-pkg-build.sh <staging_dir> <output.tar.zst> \
#       --name NAME --version VERSION --arch ARCH [--libc musl] \
#       [--desc "..."] [--depends "a,b,c"] [--maintainer "..."]
#
# staging_dir layout: files placed exactly as they should land on the
# target rootfs, e.g. staging_dir/usr/bin/obrowser

set -euo pipefail

STAGING_DIR="${1:?staging dir required}"
OUT_FILE="${2:?output .tar.zst path required}"
shift 2

NAME=""
VERSION=""
ARCH=""
LIBC="musl"
DESC=""
DEPENDS=""
MAINTAINER=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) NAME="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --libc) LIBC="$2"; shift 2 ;;
    --desc) DESC="$2"; shift 2 ;;
    --depends) DEPENDS="$2"; shift 2 ;;
    --maintainer) MAINTAINER="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

for req in NAME VERSION ARCH; do
  if [[ -z "${!req}" ]]; then
    echo "Error: --${req,,} is required" >&2
    exit 1
  fi
done

if [[ ! -d "$STAGING_DIR" ]]; then
  echo "Error: staging dir '$STAGING_DIR' does not exist" >&2
  exit 1
fi

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

echo "==> Scanning staging dir: $STAGING_DIR"

# Build file list with mode + sha256, and compute total installed size
FILES_JSON="[]"
TOTAL_SIZE=0

# Use a temp file to accumulate JSON entries (avoids subshell var loss)
ENTRIES_FILE="$WORKDIR/entries.jsonl"
: > "$ENTRIES_FILE"

while IFS= read -r -d '' f; do
  rel="${f#"$STAGING_DIR"/}"
  mode=$(stat -c '%a' "$f")
  size=$(stat -c '%s' "$f")
  sha=$(sha256sum "$f" | cut -d' ' -f1)
  TOTAL_SIZE=$((TOTAL_SIZE + size))
  printf '{"path":"%s","mode":"0%s","sha256":"%s"}\n' "$rel" "$mode" "$sha" >> "$ENTRIES_FILE"
done < <(find "$STAGING_DIR" -type f -print0)

FILES_JSON=$(jq -s '.' "$ENTRIES_FILE" 2>/dev/null || python3 -c "
import json,sys
entries = []
with open('$ENTRIES_FILE') as fh:
    for line in fh:
        line = line.strip()
        if line:
            entries.append(json.loads(line))
print(json.dumps(entries, indent=2))
")

DEPENDS_JSON=$(python3 -c "
import json
deps = '$DEPENDS'.strip()
print(json.dumps([d.strip() for d in deps.split(',') if d.strip()]))
")

BUILD_DATE=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

MANIFEST_DIR="$WORKDIR/pkgroot"
mkdir -p "$MANIFEST_DIR"

python3 -c "
import json
manifest = {
    'name': '$NAME',
    'version': '$VERSION',
    'arch': '$ARCH',
    'libc': '$LIBC',
    'description': '''$DESC''',
    'maintainer': '''$MAINTAINER''',
    'depends': $DEPENDS_JSON,
    'provides': ['$NAME'],
    'conflicts': [],
    'build_date': '$BUILD_DATE',
    'installed_size_bytes': $TOTAL_SIZE,
    'files': $FILES_JSON,
    'hooks': {'post_install': None, 'pre_remove': None}
}
with open('$MANIFEST_DIR/manifest.json', 'w') as fh:
    json.dump(manifest, fh, indent=2)
"

echo "==> Generated manifest.json ($TOTAL_SIZE bytes total across $(wc -l < "$ENTRIES_FILE") files)"

# Assemble: manifest.json at root, actual files under data/
mkdir -p "$MANIFEST_DIR/data"
cp -a "$STAGING_DIR"/. "$MANIFEST_DIR/data/"

echo "==> Packing to $OUT_FILE"
mkdir -p "$(dirname "$OUT_FILE")"
tar -C "$MANIFEST_DIR" -cf - manifest.json data | zstd -19 -q -o "$OUT_FILE"

echo "==> Done: $OUT_FILE ($(du -h "$OUT_FILE" | cut -f1))"

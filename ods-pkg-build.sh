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
#
# NOTE: this version writes the file list and manifest via temp FILES
# (not command-line arguments) so it works correctly even for staging
# dirs with thousands of files (e.g. a full Zig toolchain), where the
# previous version hit the OS's ARG_MAX limit passing JSON as a -c arg.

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

ENTRIES_FILE="$WORKDIR/entries.jsonl"
: > "$ENTRIES_FILE"

TOTAL_SIZE=0
FILE_COUNT=0

while IFS= read -r -d '' f; do
  rel="${f#"$STAGING_DIR"/}"
  mode=$(stat -c '%a' "$f")
  size=$(stat -c '%s' "$f")
  sha=$(sha256sum "$f" | cut -d' ' -f1)
  TOTAL_SIZE=$((TOTAL_SIZE + size))
  FILE_COUNT=$((FILE_COUNT + 1))
  printf '{"path":"%s","mode":"0%s","sha256":"%s"}\n' "$rel" "$mode" "$sha" >> "$ENTRIES_FILE"
done < <(find "$STAGING_DIR" -type f -print0)

echo "==> Found $FILE_COUNT files, $TOTAL_SIZE bytes total"

# Write small scalar metadata to a temp file that the python script reads,
# instead of passing potentially-huge JSON as a -c command-line argument
# (which breaks on large trees like a full Zig/LLVM toolchain due to ARG_MAX).
META_FILE="$WORKDIR/meta.txt"
BUILD_DATE=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
{
  printf '%s\n' "$NAME"
  printf '%s\n' "$VERSION"
  printf '%s\n' "$ARCH"
  printf '%s\n' "$LIBC"
  printf '%s\n' "$DESC"
  printf '%s\n' "$MAINTAINER"
  printf '%s\n' "$DEPENDS"
  printf '%s\n' "$BUILD_DATE"
  printf '%s\n' "$TOTAL_SIZE"
} > "$META_FILE"

MANIFEST_DIR="$WORKDIR/pkgroot"
mkdir -p "$MANIFEST_DIR"

python3 - "$META_FILE" "$ENTRIES_FILE" "$MANIFEST_DIR/manifest.json" << 'PYEOF'
import json
import sys

meta_path, entries_path, out_path = sys.argv[1], sys.argv[2], sys.argv[3]

with open(meta_path) as fh:
    lines = fh.read().split('\n')
    # first 9 lines correspond to the fields written above, in order
    name, version, arch, libc, desc, maintainer, depends, build_date, total_size = lines[:9]

files = []
with open(entries_path) as fh:
    for line in fh:
        line = line.strip()
        if line:
            files.append(json.loads(line))

depends_list = [d.strip() for d in depends.split(',') if d.strip()]

manifest = {
    'name': name,
    'version': version,
    'arch': arch,
    'libc': libc,
    'description': desc,
    'maintainer': maintainer,
    'depends': depends_list,
    'provides': [name],
    'conflicts': [],
    'build_date': build_date,
    'installed_size_bytes': int(total_size),
    'files': files,
    'hooks': {'post_install': None, 'pre_remove': None}
}

with open(out_path, 'w') as fh:
    json.dump(manifest, fh, indent=2)
PYEOF

echo "==> Generated manifest.json ($TOTAL_SIZE bytes total across $FILE_COUNT files)"

# Assemble: manifest.json at root, actual files under data/
mkdir -p "$MANIFEST_DIR/data"
cp -a "$STAGING_DIR"/. "$MANIFEST_DIR/data/"

echo "==> Packing to $OUT_FILE"
mkdir -p "$(dirname "$OUT_FILE")"
tar -C "$MANIFEST_DIR" -cf - manifest.json data | zstd -19 -q -T0 -o "$OUT_FILE"

echo "==> Done: $OUT_FILE ($(du -h "$OUT_FILE" | cut -f1))"

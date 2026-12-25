#!/bin/bash
# Unpack the app that the build job uploaded into dist/.
#
# That job ran downloaded code, so its archive is not trusted: every entry must
# be inside the app, without ".." and without links.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/App/app.conf"
ARCHIVE="${1:?Usage: ci-unpack.sh ARCHIVE}"
[ ! -e "$ROOT/dist" ] || { echo "dist/ already exists." >&2; exit 1; }
python3 -I - "$ARCHIVE" "$APP_NAME.app" "$ROOT/dist" <<'EOF'
import os, stat, sys, zipfile
archive, app, target = sys.argv[1:]
bundle = zipfile.ZipFile(archive)
for entry in bundle.infolist():
    parts = entry.filename.rstrip("/").split("/")
    kind = stat.S_IFMT(entry.external_attr >> 16)
    if parts[0] != app or not entry.filename.isprintable() or any(part in ("", ".", "..") for part in parts):
        sys.exit(f"Unexpected archive entry: {entry.filename!r}")
    if kind not in (stat.S_IFREG, stat.S_IFDIR):
        sys.exit(f"Not a plain file or folder: {entry.filename!r}")
# Unpack exactly the entries that were checked.
os.mkdir(target)
for entry in bundle.infolist():
    path = bundle.extract(entry, target)
    os.chmod(path, 0o755 if entry.is_dir() or entry.external_attr >> 16 & 0o100 else 0o644)
EOF
if [ -n "$(find "$ROOT/dist" ! -type f ! -type d)" ]; then
  echo "The unpacked app contains something other than files and folders." >&2
  exit 1
fi

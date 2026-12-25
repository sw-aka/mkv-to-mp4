#!/bin/bash
# Refuse a release version that is not MAJOR.MINOR.PATCH and higher than every earlier one.
set -euo pipefail
VERSION="${1:?Usage: ci-check-version.sh VERSION}"
NUMBER='(0|[1-9][0-9]*)'
[[ "$VERSION" =~ ^$NUMBER\.$NUMBER\.$NUMBER$ ]] || { echo "::error::The version must look like 1.0.0." >&2; exit 1; }
LATEST="$(gh api "repos/$GITHUB_REPOSITORY/tags" --paginate --jq '.[].name' |
  sed -nE "s/^v($NUMBER\.$NUMBER\.$NUMBER)\$/\1/p" | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)"
[ -n "$LATEST" ] || exit 0
HIGHEST="$(printf '%s\n' "$LATEST" "$VERSION" | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)"
if [ "$VERSION" = "$LATEST" ] || [ "$HIGHEST" != "$VERSION" ]; then
  echo "::error::$VERSION is not higher than the last release, $LATEST." >&2
  exit 1
fi

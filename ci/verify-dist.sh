#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
#
# Check a folder of release assets against its SHA256SUMS: every file is listed, every listed
# file is there, and every hash matches. Nothing outside SHA256SUMS gets published.
#
#   ci/verify-dist.sh <dir>
set -euo pipefail

die() {
  echo "verify-dist.sh: $*" >&2
  exit 1
}

[[ $# -eq 1 ]] || die "usage: verify-dist.sh <dir>"
dir="$1"
sums="$dir/SHA256SUMS"
[[ -f "$sums" ]] || die "$sums not found"

listed="$(sed -E 's/^[0-9a-f]{64} [ *]//' "$sums" | LC_ALL=C sort)"
present="$(cd "$dir" && find . -type f ! -name SHA256SUMS | sed 's#^\./##' | LC_ALL=C sort)"
if [[ "$listed" != "$present" ]]; then
  diff <(echo "$listed") <(echo "$present") >&2 || true
  die "the files in $dir differ from SHA256SUMS (< listed only, > present only)"
fi
if grep -vqE '^[0-9a-f]{64} [ *][^/]+$' "$sums"; then
  die "SHA256SUMS has a line that is not '<sha256>  <file name>'"
fi

if command -v sha256sum >/dev/null 2>&1; then
  (cd "$dir" && sha256sum --quiet -c SHA256SUMS)
else
  (cd "$dir" && shasum -a 256 --quiet -c SHA256SUMS)
fi
echo "verify-dist.sh: $(wc -l <"$sums" | tr -d ' ') files match SHA256SUMS"

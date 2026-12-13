#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
#
# Write THIRD-PARTY-NOTICES.txt to stdout: the license files of every component listed in
# <components.tsv>, taken from the component's source archive.
#
#   third-party-notices.sh <components.tsv> <upstream_tag>
#
# mirror.sh runs this inside FFmpeg-Builds' base image (GNU tar, find, iconv, sed) so that the
# output depends only on its inputs. Each line of <components.tsv> is
#   stage   <stage>  <archive path>  <archive name>  <upstream>
#   crates  <stage>  <archive path>  <archive name>  <upstream>
# A stage's license files are the matching regular files at the top level of its archive, or
# one level down when the top level has none. A stage with no such file gets the distinct
# license comments at the top of its C sources instead (see print_header_notices).
# A crates archive holds vendor/<crate>/ folders; each crate is one component, with the
# matching files at the top of its folder. A crate with no such file gets the standard text of
# the license its Cargo.toml declares (MIT, else BSD-2-Clause, from licenses/ next to this
# script), with the authors its Cargo.toml lists.
# Output: UTF-8 with LF line endings, components in byte order of their names.
set -euo pipefail
export LC_ALL=C

[[ $# -eq 2 ]] || {
  echo "usage: third-party-notices.sh <components.tsv> <upstream_tag>" >&2
  exit 1
}
components="$1"
tag="$2"

readonly NAMES=(LICENSE LICENCE COPYING COPYRIGHT NOTICE PATENTS UNLICENSE)
readonly RULE="================================================================================"
readonly SUBRULE="--------------------------------------------------------------------------------"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
missing="$tmp/missing.txt"
: >"$missing"

# Extract the members matching NAMES under each of the given folder patterns (for example
# "." and "./*"). Directories are created but not descended into.
extract_matching() {
  local archive="$1" dest="$2" pattern prefix
  shift 2
  local patterns=()
  for prefix in "$@"; do
    for pattern in "${NAMES[@]}"; do
      patterns+=("$prefix/$pattern*")
    done
  done
  # tar exits non-zero when a pattern matches nothing; the archives were already verified by
  # their SHA-256, so the result is judged by what was extracted.
  tar -xJf "$archive" -C "$dest" --wildcards --no-wildcards-match-slash --ignore-case \
    --no-recursion "${patterns[@]}" 2>/dev/null || true
}

# Print one file as UTF-8 with LF line endings and a final newline.
print_text() {
  if iconv -f UTF-8 -t UTF-8 "$1" >/dev/null 2>&1; then
    cat "$1"
  else
    iconv -f ISO-8859-1 -t UTF-8 "$1"
  fi | sed -e '1s/^\xEF\xBB\xBF//' -e 's/\r$//' | tr '\r' '\n' | awk '{ print }'
}

# Print one license file found in <base>, the extracted part of <archive path>. A symbolic
# link is followed once, to a file inside the same source, which is extracted for it.
print_file() {
  local file="$1" base="$2" path="$3" rel target resolved member
  rel="${file#"$base"/}"
  if [[ -L "$file" ]]; then
    target="$(readlink "$file")"
    resolved="$(realpath -m -s --relative-to="$base" "$(dirname "$file")/$target")"
    echo "$SUBRULE"
    echo "File: $rel (symbolic link to $target)"
    echo "$SUBRULE"
    echo
    if [[ "$target" == /* || "$resolved" == ../* || "$resolved" == .. ]]; then
      echo "(the link points outside the source; not reproduced here)"
      echo
      return
    fi
    # The member path in the archive, relative to the extraction root.
    member="$(realpath -m -s --relative-to="$tmp/x" "$base/$resolved")"
    rm -rf "$tmp/link"
    mkdir -p "$tmp/link"
    tar -xJf "$path" -C "$tmp/link" "./$member" 2>/dev/null || true
    file="$tmp/link/$member"
    if [[ ! -f "$file" || -L "$file" ]]; then
      echo "(the link target is not a regular file in the source; not reproduced here)"
      echo
      return
    fi
  else
    echo "$SUBRULE"
    echo "File: $rel"
    echo "$SUBRULE"
    echo
  fi
  if [[ "$(tr -d '\000' <"$file" | wc -c)" -ne "$(wc -c <"$file")" ]]; then
    echo "(binary file, not reproduced here; see the source archive)"
  else
    print_text "$file"
  fi
  echo
}

# Print the notices for one component:
#   <name> <archive name> <upstream> <folder> <archive path> <files...>
print_component() {
  local name="$1" archive="$2" upstream="$3" base="$4" path="$5" file
  shift 5
  echo "$RULE"
  echo "Component: $name"
  echo "Source:    $archive"
  echo "Upstream:  $upstream"
  echo "$RULE"
  echo
  for file in "$@"; do
    print_file "$file" "$base" "$path"
  done
}

# List the regular files and symbolic links in <dir> at the given depth whose names match
# NAMES, case-insensitively.
matching_files() {
  local dir="$1" mindepth="$2" maxdepth="$3" args=() pattern
  for pattern in "${NAMES[@]}"; do
    [[ ${#args[@]} -eq 0 ]] || args+=(-o)
    args+=(-iname "$pattern*")
  done
  find "$dir" -mindepth "$mindepth" -maxdepth "$maxdepth" \( -type f -o -type l \) \( "${args[@]}" \) |
    sort
}

here="$(cd "$(dirname "$0")" && pwd)"

# Print the first comment block of a C source file (/* ... */ or leading // lines), with the
# comment markers removed, when it reads like a license: it names a copyright and grants or
# limits permission.
license_comment() {
  awk '
    NR == 1 && /^\/\// { slashes = 1 }
    slashes { if ($0 !~ /^\/\//) exit; sub(/^\/\/ ?/, ""); print; next }
    !started && /\/\*/ { started = 1; sub(/.*\/\*+ ?/, "") }
    started {
      done = sub(/ *\*+\/.*/, "")
      sub(/^[ \t]*\*+ ?/, "")
      print
      if (done) exit
    }
    !started && NR > 5 { exit }
  ' "$1" | sed 's/[[:space:]]*$//' |
    awk 'NF { started = 1; blank = 0 } !started { next } !NF { if (blank++) next } { print }' |
    awk '{ lines[NR] = $0 } NF { last = NR } END { for (i = 1; i <= last; i++) print lines[i] }' \
      >"$tmp/comment"
  if grep -qi 'copyright' "$tmp/comment" &&
    grep -qiE 'permission|redistribution|licen[cs]e' "$tmp/comment"; then
    cat "$tmp/comment"
  fi
}

# For a source without a license file: print each distinct license comment found at the top
# of its .c and .h files, with the files it heads. The shallowest folder depth that has any is
# used (the library's own sources rather than tests or tools further down).
print_header_notices() {
  local name="$1" archive="$2" upstream="$3" path="$4" depth f rel sum found=0
  rm -rf "$tmp/src" "$tmp/blocks"
  mkdir -p "$tmp/src" "$tmp/blocks"
  tar -xJf "$path" -C "$tmp/src" --wildcards '*.c' '*.h' 2>/dev/null || true
  for depth in 1 2 3 4 5; do
    while IFS= read -r f; do
      license_comment "$f" >"$tmp/block"
      [[ -s "$tmp/block" ]] || continue
      sum="$(sha256sum "$tmp/block" | cut -c1-16)"
      [[ -f "$tmp/blocks/$sum.txt" ]] || cp "$tmp/block" "$tmp/blocks/$sum.txt"
      rel="${f#"$tmp/src/"}"
      echo "${rel#./}" >>"$tmp/blocks/$sum.files"
      found=1
    done < <(find "$tmp/src" -mindepth "$depth" -maxdepth "$depth" -type f \
      \( -name '*.c' -o -name '*.h' \) | sort)
    [[ "$found" -eq 0 ]] || break
  done
  [[ "$found" -eq 1 ]] || return 1
  echo "$RULE"
  echo "Component: $name"
  echo "Source:    $archive"
  echo "Upstream:  $upstream"
  echo "$RULE"
  echo
  echo "This source has no license file. These are the distinct license comments at the top"
  echo "of its C sources, each with the files it heads."
  echo
  # Order the blocks by the first file they head.
  for sum in $(for f in "$tmp"/blocks/*.files; do
    printf '%s\t%s\n' "$(head -n 1 "$f")" "$(basename "$f" .files)"
  done | sort | cut -f2); do
    echo "$SUBRULE"
    echo "Files: $(paste -sd ' ' "$tmp/blocks/$sum.files" | fold -s -w 73 | sed '2,$s/^/       /')"
    echo "$SUBRULE"
    echo
    cat "$tmp/blocks/$sum.txt"
    echo
  done
  # Comments that only name an SPDX license get that license's standard text, once.
  local id
  sed -nE 's/.*SPDX-License-Identifier:[[:space:]]*([A-Za-z0-9.-]+).*/\1/p' "$tmp"/blocks/*.txt |
    sort -u | while IFS= read -r id; do
    [[ -f "$here/licenses/$id.txt" ]] || continue
    echo "$SUBRULE"
    echo "License: $id (standard text, for the files above marked SPDX-License-Identifier: $id)"
    echo "$SUBRULE"
    echo
    sed -e '/^Copyright (c) </d' -e '/^MIT License$/d' -e 's/[[:space:]]*$//' \
      "$here/licenses/$id.txt" | awk 'NF { started = 1 } started'
    echo
  done
}

# For a crate without a license file: print the standard text of a license its Cargo.toml
# declares, with its authors. Returns 1 when neither MIT nor BSD-2-Clause is offered.
print_crate_license() {
  local name="$1" archive="$2" upstream="$3" toml="$4" declared chosen authors
  declared="$(sed -nE 's/^license[[:space:]]*=[[:space:]]*"(.*)"[[:space:]]*$/\1/p' "$toml" |
    head -n 1)"
  # Old manifests write "MIT/Apache-2.0" for "MIT OR Apache-2.0".
  if grep -qE '(^|[ /(])MIT($|[ /)])' <<<"$declared"; then
    chosen=MIT
  elif grep -qE '(^|[ /(])BSD-2-Clause($|[ /)])' <<<"$declared"; then
    chosen=BSD-2-Clause
  else
    return 1
  fi
  authors="$(awk '
      /^authors[[:space:]]*=/ { on = 1 }
      on { print; if (/\]/) exit }
    ' "$toml" | grep -oE '"[^"]*"' | tr -d '"' | sed -E 's/ *<[^>]*>//' | paste -sd ',' - |
    sed 's/,/, /g')"
  echo "$RULE"
  echo "Component: $name"
  echo "Source:    $archive"
  echo "Upstream:  $upstream"
  echo "$RULE"
  echo
  echo "This crate has no license file. Its Cargo.toml declares \"$declared\"; it is used"
  echo "here under $chosen, whose standard text follows with the authors its Cargo.toml lists."
  echo
  echo "$SUBRULE"
  echo "License: $chosen"
  echo "$SUBRULE"
  echo
  echo "Copyright (c) ${authors:-the authors of ${name##* }}"
  echo
  sed -e '/^Copyright (c) </d' -e '/^MIT License$/d' -e 's/[[:space:]]*$//' \
    "$here/licenses/$chosen.txt" | awk 'NF { started = 1 } started'
  echo
}

echo "Third-party notices for the FFmpeg-Builds $tag LGPL builds"
echo
echo "These are the license files of the components that the mirrored win64 and linux64"
echo "LGPL builds include, other than FFmpeg itself (see LICENSE.txt and COPYING.GPLv3)."
echo "Each component's full source is in the archive named in its header. Files are"
echo "reproduced as found, converted to UTF-8 with LF line endings."
echo

sort -t$'\t' -k2,2 -k1,1 "$components" | while IFS=$'\t' read -r kind stage path archive upstream; do
  dir="$tmp/x"
  rm -rf "$dir"
  mkdir -p "$dir"
  case "$kind" in
  stage)
    extract_matching "$path" "$dir" . "./*"
    files=()
    while IFS= read -r f; do files+=("$f"); done < <(matching_files "$dir" 1 1)
    if [[ ${#files[@]} -eq 0 ]]; then
      while IFS= read -r f; do files+=("$f"); done < <(matching_files "$dir" 2 2)
    fi
    if [[ ${#files[@]} -eq 0 ]]; then
      print_header_notices "$stage" "$archive" "$upstream" "$path" ||
        printf '%s\t%s\n' "$stage" "$archive" >>"$missing"
    else
      print_component "$stage" "$archive" "$upstream" "$dir" "$path" "${files[@]}"
    fi
    ;;
  crates)
    extract_matching "$path" "$dir" "./vendor/*"
    # Every crate folder, including those without a license file.
    while IFS= read -r crate; do
      files=()
      if [[ -d "$dir/vendor/$crate" ]]; then
        while IFS= read -r f; do files+=("$f"); done < <(matching_files "$dir/vendor/$crate" 1 1)
      fi
      if [[ ${#files[@]} -eq 0 ]]; then
        tar -xJOf "$path" "./vendor/$crate/Cargo.toml" >"$tmp/Cargo.toml"
        if ! print_crate_license "$stage crate $crate" "$archive" "$upstream" "$tmp/Cargo.toml"; then
          declared="$(sed -nE 's/^license[[:space:]]*=[[:space:]]*"(.*)"[[:space:]]*$/\1/p' \
            "$tmp/Cargo.toml" | head -n 1)"
          printf '%s\t%s\n' "$stage crate $crate" \
            "$archive; Cargo.toml declares license \"${declared:-none}\"" >>"$missing"
        fi
      else
        print_component "$stage crate $crate" "$archive" "$upstream" "$dir/vendor/$crate" \
          "$path" "${files[@]}"
      fi
    done < <(tar -tJf "$path" | sed -nE 's#^\./vendor/([^/]+)/$#\1#p' | sort -u)
    ;;
  *)
    echo "third-party-notices.sh: unknown kind: $kind" >&2
    exit 1
    ;;
  esac
done

echo "$RULE"
echo "Components with no license file found"
echo "$RULE"
echo
if [[ -s "$missing" ]]; then
  echo "Neither a license file nor a license comment in their C sources was found for"
  echo "these, and their declared license is not one whose standard text is included here."
  echo "Their license terms are stated elsewhere in the source archive named here."
  echo
  sort "$missing" | while IFS=$'\t' read -r name archive; do
    echo "- $name ($archive)"
  done
else
  echo "None."
fi

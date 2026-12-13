#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
#
# Checks a macOS arm64 LGPL ffmpeg archive made by macos/build.sh.
#
# Usage: macos/check.sh <path-to-archive.tar.xz>
#   e.g. macos/check.sh dist/ffmpeg-9.1-r1-macos-arm64-lgpl.tar.xz
#
# ffmpeg and ffprobe are extracted from the archive member by member
# (tar -xOf <archive> -- <member>) into a fresh temporary folder, and every
# check runs against those copies, never against anything on PATH.
#
# Checks:
#   1. License: no --enable-gpl / --enable-nonfree / --enable-version3, and
#      `ffmpeg -L` reports the LGPL version 2.1.
#   2. Components: the encoders, decoders, filters, muxers, demuxers and
#      devices that must be present.
#   3. Shape: only OS libraries are linked, arm64 only, minimum macOS equal to
#      MACOSX_DEPLOYMENT_TARGET in macos/sources.sh, and the signature is valid.
#   4. Smoke run: encode, probe and export a tiny synthetic clip.
#   5. Prints the SHA-256 of the archive and of the extracted ffmpeg/ffprobe.
#
# Every failure of checks 1-4 is reported; the script exits non-zero if any
# check failed.

# shellcheck source-path=SCRIPTDIR
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=sources.sh
. "$script_dir/sources.sh"

readonly REQUIRED_MINOS="$MACOSX_DEPLOYMENT_TARGET"
readonly REQUIRED_ARCHS="arm64"
readonly FORBIDDEN_FLAGS="--enable-gpl --enable-nonfree --enable-version3"

# "<kind> <name>" per line; names never contain spaces.
readonly COMPONENTS="encoders flac
encoders mjpeg
encoders libopus
encoders libvpx-vp9
encoders mpeg4
encoders aac
decoders libdav1d
decoders vp9
decoders vp8
decoders h264
decoders opus
decoders aac
decoders mp3float
decoders vorbis
decoders mpeg4
decoders flac
decoders mjpeg
filters testsrc
filters sine
filters color
filters geq
filters format
filters scale
filters aresample
muxers s16le
muxers flac
muxers image2
muxers mp4
muxers webm
muxers rawvideo
demuxers mov,mp4,m4a,3gp,3g2,mj2
demuxers matroska,webm
devices lavfi"

die() {
  echo "check.sh: $*" >&2
  exit 1
}

failures=0
fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

pass() {
  echo "ok: $*"
}

# --- Arguments and extraction -------------------------------------------------

[ "$#" -eq 1 ] || die "usage: $0 <path-to-archive.tar.xz>"
archive="$1"
[ -f "$archive" ] || die "archive not found: $archive"
case "$archive" in
  *.tar.xz) ;;
  *) die "archive name must end in .tar.xz: $archive" ;;
esac
top="$(basename "$archive" .tar.xz)"

work="$(mktemp -d "${TMPDIR:-/tmp}/ffmpeg-check.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/out"

extract() {
  local member="$1" dest="$2"
  if ! tar -xOf "$archive" -- "$member" >"$dest" 2>"$work/tar.err"; then
    cat "$work/tar.err" >&2
    die "cannot extract $member from $archive"
  fi
  [ -s "$dest" ] || die "$member in $archive is empty"
  chmod +x "$dest"
}

extract "$top/bin/ffmpeg" "$work/bin/ffmpeg"
extract "$top/bin/ffprobe" "$work/bin/ffprobe"
ffmpeg="$work/bin/ffmpeg"
ffprobe="$work/bin/ffprobe"

# Command output is written to files first and read from there: a reader that
# stops early (grep -q, awk exit) would otherwise make the writer die of
# SIGPIPE and, under pipefail, turn a pass into a random failure.

# --- 1. License ---------------------------------------------------------------

check_configuration() {
  local name="$1" bin="$2" out="$work/$1.version" config flag token bad=0
  if ! "$bin" -version >"$out" 2>&1; then
    fail "$name -version did not run"
    return
  fi
  config="$(grep -m 1 '^configuration:' "$out" || true)"
  if [ -z "$config" ]; then
    fail "$name -version has no configuration: line"
    return
  fi
  for flag in $FORBIDDEN_FLAGS; do
    for token in $config; do
      if [ "$token" = "$flag" ]; then
        fail "$name is configured with $flag"
        bad=1
      fi
    done
  done
  [ "$bad" -eq 1 ] || pass "$name configuration has none of: $FORBIDDEN_FLAGS"
}

check_configuration ffmpeg "$ffmpeg"
check_configuration ffprobe "$ffprobe"

# The license text wraps lines in the middle of its phrases, so whitespace is
# collapsed before matching.
if "$ffmpeg" -L >"$work/license.txt" 2>&1; then
  license="$(tr -s '[:space:]' ' ' <"$work/license.txt")"
  case "$license" in
    *"GNU Lesser General Public License"*"version 2.1"*)
      pass "ffmpeg -L reports the GNU Lesser General Public License version 2.1"
      ;;
    *) fail "ffmpeg -L does not report the GNU Lesser General Public License version 2.1" ;;
  esac
else
  fail "ffmpeg -L did not run"
fi

# --- 2. Components ------------------------------------------------------------

# Each listing has a flags column followed by the name, so the name is $2.
for kind in encoders decoders filters muxers demuxers devices; do
  if ! "$ffmpeg" -hide_banner "-$kind" >"$work/$kind.txt" 2>&1; then
    fail "ffmpeg -$kind did not run"
  fi
done

while read -r kind name; do
  if awk -v n="$name" '$2 == n { found = 1 } END { exit !found }' "$work/$kind.txt"; then
    pass "-$kind has $name"
  else
    fail "-$kind lacks $name"
  fi
done <<EOF
$COMPONENTS
EOF

# --- 3. Shape -----------------------------------------------------------------

check_shape() {
  local name="$1" bin="$2" dep archs minos bad=0
  if ! otool -L "$bin" >"$work/$name.otool-L" 2>&1; then
    fail "otool -L $name did not run"
  else
    # The first line is the file itself; each following line starts with a
    # library path.
    while read -r dep _; do
      case "$dep" in
        /usr/lib/* | /System/Library/*) ;;
        *)
          fail "$name links a library outside the OS: $dep"
          bad=1
          ;;
      esac
    done < <(tail -n +2 "$work/$name.otool-L")
    [ "$bad" -eq 1 ] || pass "$name links only /usr/lib and /System/Library"
  fi

  if archs="$(lipo -archs "$bin" 2>&1)" && [ "$archs" = "$REQUIRED_ARCHS" ]; then
    pass "$name is $REQUIRED_ARCHS only"
  else
    fail "$name architectures are '$archs', expected '$REQUIRED_ARCHS'"
  fi

  if ! otool -l "$bin" >"$work/$name.otool-l" 2>&1; then
    fail "otool -l $name did not run"
  else
    minos="$(awk '$1 == "cmd" { in_build = ($2 == "LC_BUILD_VERSION") }
                  in_build && $1 == "minos" { print $2; exit }' "$work/$name.otool-l")"
    if [ "$minos" = "$REQUIRED_MINOS" ]; then
      pass "$name minos is $REQUIRED_MINOS"
    elif [ -z "$minos" ]; then
      fail "$name has no LC_BUILD_VERSION minos"
    else
      fail "$name minos is $minos, expected $REQUIRED_MINOS"
    fi
  fi

  if codesign --verify --strict "$bin" >"$work/$name.codesign" 2>&1; then
    pass "$name signature verifies"
  else
    fail "$name signature does not verify: $(tr -s '[:space:]' ' ' <"$work/$name.codesign")"
  fi
}

check_shape ffmpeg "$ffmpeg"
check_shape ffprobe "$ffprobe"

# --- 4. Smoke run -------------------------------------------------------------

# A one-second synthetic test pattern with a tone.
make_clip() {
  local out="$1"
  shift
  "$ffmpeg" -nostdin -v error -y \
    -f lavfi -i "testsrc=size=160x120:rate=25:duration=1" \
    -f lavfi -i "sine=frequency=440:duration=1" \
    -pix_fmt yuv420p "$@" -shortest "$out" 2>"$out.err"
}

check_probe() {
  local clip="$1" json="$1.json"
  if ! "$ffprobe" -v error -print_format json -show_streams -show_format "$clip" >"$json" 2>&1; then
    fail "ffprobe cannot read $(basename "$clip"): $(tr -s '[:space:]' ' ' <"$json")"
    return
  fi
  if grep -q '"codec_type": "video"' "$json" && grep -q '"codec_type": "audio"' "$json"; then
    pass "ffprobe reads a video and an audio stream from $(basename "$clip")"
  else
    fail "ffprobe does not report both a video and an audio stream in $(basename "$clip")"
  fi
}

vp9_args="-c:v libvpx-vp9 -deadline realtime -cpu-used 8 -c:a libopus"
mpeg4_args="-c:v mpeg4 -c:a aac"
for spec in "vp9-opus.mp4:$vp9_args" "vp9-opus.webm:$vp9_args" "mpeg4-aac.mp4:$mpeg4_args"; do
  clip="$work/out/${spec%%:*}"
  # Word splitting of the codec arguments is intended.
  # shellcheck disable=SC2086
  if make_clip "$clip" ${spec#*:}; then
    pass "made $(basename "$clip")"
    check_probe "$clip"
  else
    fail "cannot make $(basename "$clip"): $(tr -s '[:space:]' ' ' <"$clip.err")"
  fi
done

# Exports from a clip: raw s16le samples, FLAC audio and an MJPEG frame.
export_from() {
  local source="$1" label="$2" out="$3"
  shift 3
  if "$ffmpeg" -nostdin -v error -y -i "$source" "$@" "$out" 2>"$out.err" && [ -s "$out" ]; then
    pass "exported $label"
  else
    fail "cannot export $label: $(tr -s '[:space:]' ' ' <"$out.err")"
  fi
}

source_clip="$work/out/vp9-opus.mp4"
if [ -s "$source_clip" ]; then
  export_from "$source_clip" "s16le" "$work/out/audio.s16le" -vn -f s16le -ac 1 -ar 16000
  export_from "$source_clip" "FLAC" "$work/out/audio.flac" -vn -c:a flac
  export_from "$source_clip" "MJPEG" "$work/out/frame.jpg" -frames:v 1 -c:v mjpeg -f image2
else
  fail "no clip to export from; s16le, FLAC and MJPEG exports were not tried"
fi

# --- 5. Hashes ----------------------------------------------------------------

echo
echo "SHA-256:"
echo "$(shasum -a 256 "$archive" | awk '{ print $1 }')  $(basename "$archive")"
echo "$(shasum -a 256 "$ffmpeg" | awk '{ print $1 }')  $top/bin/ffmpeg"
echo "$(shasum -a 256 "$ffprobe" | awk '{ print $1 }')  $top/bin/ffprobe"

echo
if [ "$failures" -gt 0 ]; then
  echo "check.sh: $failures check(s) failed for $archive" >&2
  exit 1
fi
echo "check.sh: all checks passed for $archive"

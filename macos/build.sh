#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
#
# Builds static LGPL ffmpeg and ffprobe for macOS arm64 from pinned sources and
# packages them, with the corresponding sources and license texts, into dist/.
#
# Usage: macos/build.sh   (from any directory; paths are relative to the repo)
#
# dist/ must not exist yet. Under GitHub Actions (GITHUB_ACTIONS set) the work
# tree must also match HEAD, because HEAD is attached as the build scripts.
#
# Steps:
#   1. Fetch every source in macos/sources.sh and check its SHA-256 (libvpx:
#      its commit). Any mismatch stops the build.
#   2. Install the pinned Meson into a virtualenv (work/venv).
#   3. Build dav1d, Opus and libvpx as static libraries into work/prefix, then
#      FFmpeg against them. pkg-config only sees work/prefix, so nothing from
#      Homebrew or elsewhere on the machine can be linked in.
#   4. Strip ffmpeg and ffprobe, keeping a valid ad-hoc signature.
#   5. Write dist/: the archive, the sources as downloaded (libvpx as a
#      `git archive` of the pinned commit), the license texts, build-info.md
#      (also the release notes) and SHA256SUMS.
#
# Xcode is not selected here. The workflow selects XCODE_VERSION from
# sources.sh; locally the active developer directory (Xcode or Command Line Tools) is used
# and recorded in build-info.md.
#
# Runs with the bash 3.2 that ships with macOS.

# shellcheck source-path=SCRIPTDIR
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
cd "$repo_root"

# shellcheck source=sources.sh
. "$script_dir/sources.sh"

die() {
  echo "build.sh: error: $*" >&2
  exit 1
}

step() {
  echo
  echo "==> $*"
}

sha256_of() {
  shasum -a 256 "$1" | awk '{print $1}'
}

# Prints the first line of its argument (no pipe into head: see pipefail).
first_line() {
  printf '%s\n' "$1" | sed -n 1p
}

# ---------------------------------------------------------------------------
# 1. Environment
# ---------------------------------------------------------------------------

[ "$(uname -s)" = Darwin ] || die "this script builds on macOS only"
[ "$(uname -m)" = arm64 ] || die "this script builds on Apple silicon (arm64) only"
for tool in curl shasum git python3 ninja pkg-config clang make strip codesign tar xcrun; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done

WORK=$PWD/work
DOWNLOADS=$WORK/downloads
SRC=$WORK/src
BUILD=$WORK/build
STAGE=$WORK/stage
PREFIX=$PWD/work/prefix
DIST=$PWD/dist
JOBS=$(sysctl -n hw.ncpu)
MIN_FLAG="-mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET}"

export MACOSX_DEPLOYMENT_TARGET
# Replace pkg-config's default search path so only the libraries built here
# are found (no Homebrew .pc files).
export PKG_CONFIG_LIBDIR=$PREFIX/lib/pkgconfig
unset PKG_CONFIG_PATH
# Keep AppleDouble (._*) files out of tar.
export COPYFILE_DISABLE=1
# Flags from the caller's environment would change the build silently.
unset CC CXX CFLAGS CXXFLAGS CPPFLAGS LDFLAGS OBJCFLAGS

NAME="ffmpeg-${FFMPEG_VERSION}-${RELEASE_NUMBER}-macos-arm64-lgpl"
ARCHIVE="$DIST/${NAME}.tar.xz"
FFMPEG_TARBALL="ffmpeg-${FFMPEG_VERSION}.tar.xz"
DAV1D_TARBALL="dav1d-${DAV1D_VERSION}.tar.xz"
OPUS_TARBALL="opus-${OPUS_VERSION}.tar.gz"
LIBVPX_TARBALL="libvpx-${LIBVPX_VERSION}.tar.gz"

# dist/ is what gets released: never replace an earlier one silently.
[ ! -e "$DIST" ] || die "dist/ already exists; remove it first"

# The build-scripts tarball is a git archive of HEAD. In CI the work tree must
# be exactly HEAD (work/ and dist/ aside), so the tarball is what ran; locally a
# notice is enough.
SCRIPTS_COMMIT=""
if git -C "$repo_root" rev-parse --verify --quiet 'HEAD^{commit}' >/dev/null 2>&1; then
  SCRIPTS_COMMIT=$(git -C "$repo_root" rev-parse 'HEAD^{commit}')
  tree_changes=$(git -C "$repo_root" status --porcelain -- . ':(exclude)work' ':(exclude)dist')
  if [ -z "$tree_changes" ]; then
    SCRIPTS_INFO="$SCRIPTS_COMMIT"
  elif [ -n "${GITHUB_ACTIONS:-}" ]; then
    printf '%s\n' "$tree_changes" >&2
    die "the work tree differs from $SCRIPTS_COMMIT, so the build-scripts tarball would not match what ran"
  else
    echo "notice: the work tree has uncommitted changes; the build-scripts tarball (HEAD) does not include them" >&2
    SCRIPTS_INFO="$SCRIPTS_COMMIT (working tree has uncommitted changes)"
  fi
elif [ -n "${GITHUB_ACTIONS:-}" ]; then
  die "the repository has no commit to archive as the build-scripts tarball"
else
  SCRIPTS_INFO="none (the repository has no commit yet)"
fi

step "Cleaning previous build outputs in work/ (downloads are kept and re-checked)"
rm -rf "$SRC" "$BUILD" "$STAGE" "$PREFIX" "$WORK/venv" "$WORK/libvpx-git" "$WORK/verify"
mkdir -p "$DOWNLOADS" "$SRC" "$BUILD" "$STAGE" "$PREFIX" "$DIST"

# ---------------------------------------------------------------------------
# 2. Sources
# ---------------------------------------------------------------------------

# fetch <url> <file name> <sha256>: downloads into work/downloads (unless
# already there) and stops on a hash mismatch.
fetch() {
  local url=$1 file=$2 expected=$3 dest actual
  dest="$DOWNLOADS/$file"
  if [ ! -f "$dest" ]; then
    echo "Downloading $url"
    rm -f "$dest.part"
    curl --fail --silent --show-error --location --retry 3 \
      --proto '=https' --proto-redir '=https' --output "$dest.part" "$url"
    mv "$dest.part" "$dest"
  fi
  actual=$(sha256_of "$dest")
  if [ "$actual" != "$expected" ]; then
    rm -f "$dest"
    die "SHA-256 mismatch for $file: expected $expected, got $actual"
  fi
  echo "ok: $file $actual"
}

step "Fetching and checking sources"
fetch "$FFMPEG_URL" "$FFMPEG_TARBALL" "$FFMPEG_SHA256"
fetch "$DAV1D_URL" "$DAV1D_TARBALL" "$DAV1D_SHA256"
fetch "$OPUS_URL" "$OPUS_TARBALL" "$OPUS_SHA256"

echo "Cloning $LIBVPX_REPO at $LIBVPX_TAG"
git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$LIBVPX_TAG" \
  "$LIBVPX_REPO" "$WORK/libvpx-git"
libvpx_actual=$(git -C "$WORK/libvpx-git" rev-parse 'HEAD^{commit}')
if [ "$libvpx_actual" != "$LIBVPX_COMMIT" ]; then
  die "libvpx $LIBVPX_TAG is commit $libvpx_actual, expected $LIBVPX_COMMIT"
fi
echo "ok: libvpx $LIBVPX_TAG $libvpx_actual"
# The released source is this archive, and libvpx is built from it.
git -C "$WORK/libvpx-git" archive --format=tar.gz --prefix="libvpx-${LIBVPX_VERSION}/" \
  --output="$DIST/$LIBVPX_TARBALL" "$LIBVPX_COMMIT"
LIBVPX_ARCHIVE_SHA256=$(sha256_of "$DIST/$LIBVPX_TARBALL")

step "Unpacking sources"
tar -xf "$DOWNLOADS/$FFMPEG_TARBALL" -C "$SRC"
tar -xf "$DOWNLOADS/$DAV1D_TARBALL" -C "$SRC"
tar -xf "$DOWNLOADS/$OPUS_TARBALL" -C "$SRC"
tar -xf "$DIST/$LIBVPX_TARBALL" -C "$SRC"
FFMPEG_SRC="$SRC/ffmpeg-${FFMPEG_VERSION}"
DAV1D_SRC="$SRC/dav1d-${DAV1D_VERSION}"
OPUS_SRC="$SRC/opus-${OPUS_VERSION}"
LIBVPX_SRC="$SRC/libvpx-${LIBVPX_VERSION}"
for dir in "$FFMPEG_SRC" "$DAV1D_SRC" "$OPUS_SRC" "$LIBVPX_SRC"; do
  [ -d "$dir" ] || die "expected source folder not found: $dir"
done

# ---------------------------------------------------------------------------
# 3. Build tools
# ---------------------------------------------------------------------------

step "Installing Meson $MESON_VERSION into work/venv"
python3 -m venv "$WORK/venv"
printf 'meson==%s --hash=sha256:%s\n' "$MESON_VERSION" "$MESON_WHEEL_SHA256" \
  >"$WORK/meson-requirements.txt"
"$WORK/venv/bin/python3" -m pip install --quiet --disable-pip-version-check \
  --require-hashes --only-binary=:all: --no-deps -r "$WORK/meson-requirements.txt"
MESON="$WORK/venv/bin/meson"
[ "$("$MESON" --version)" = "$MESON_VERSION" ] || die "unexpected Meson version"

# ---------------------------------------------------------------------------
# 4. Libraries and FFmpeg
# ---------------------------------------------------------------------------

step "Building dav1d $DAV1D_VERSION"
"$MESON" setup "$BUILD/dav1d" "$DAV1D_SRC" \
  --prefix="$PREFIX" --libdir=lib \
  --buildtype=release --default-library=static --wrap-mode=nodownload \
  -Denable_tools=false -Denable_tests=false \
  -Dc_args="$MIN_FLAG" -Dc_link_args="$MIN_FLAG"
ninja -C "$BUILD/dav1d" install

step "Building Opus $OPUS_VERSION"
mkdir -p "$BUILD/opus"
(
  cd "$BUILD/opus"
  "$OPUS_SRC/configure" --prefix="$PREFIX" \
    --enable-static --disable-shared --disable-doc --disable-extra-programs \
    CFLAGS="-O2 $MIN_FLAG"
  make -j"$JOBS"
  make install
)

step "Building libvpx $LIBVPX_VERSION"
mkdir -p "$BUILD/libvpx"
(
  cd "$BUILD/libvpx"
  # Captured first, then searched: a pipe into grep -q could end in SIGPIPE.
  libvpx_help=$("$LIBVPX_SRC/configure" --help 2>&1 || true)
  case "$libvpx_help" in
    *"$LIBVPX_TARGET"*) ;;
    *) die "libvpx $LIBVPX_VERSION has no configure target $LIBVPX_TARGET" ;;
  esac
  "$LIBVPX_SRC/configure" --prefix="$PREFIX" --target="$LIBVPX_TARGET" \
    --enable-static --disable-shared --enable-pic \
    --disable-examples --disable-tools --disable-docs --disable-unit-tests \
    --extra-cflags="$MIN_FLAG"
  make -j"$JOBS"
  make install
)

step "Building FFmpeg $FFMPEG_VERSION"
mkdir -p "$BUILD/ffmpeg"
(
  cd "$BUILD/ffmpeg"
  # No --enable-gpl, --enable-nonfree or --enable-version3: the result is
  # LGPL-2.1-or-later. No --disable-everything: all built-in components stay.
  # --disable-autodetect keeps whatever happens to be installed on the machine
  # out; only OS libraries and the three libraries above are enabled.
  # --extra-libs=-liconv: with --disable-autodetect, FFmpeg's configure only
  # looks for iconv in libc (libc_iconv) and never adds -liconv, yet keeps
  # --enable-iconv on. On macOS iconv lives in /usr/lib/libiconv.2.dylib, so
  # without this the final link fails with undefined _iconv* symbols.
  if ! "$FFMPEG_SRC/configure" \
    --prefix="$PREFIX" --arch=arm64 --cc=clang \
    --enable-static --disable-shared --pkg-config-flags=--static \
    --disable-autodetect \
    --enable-zlib --enable-bzlib --enable-iconv \
    --enable-audiotoolbox --enable-videotoolbox \
    --enable-libdav1d --enable-libopus --enable-libvpx \
    --disable-ffplay --disable-doc --disable-debug \
    --extra-cflags="$MIN_FLAG" \
    --extra-ldflags="$MIN_FLAG" \
    --extra-libs=-liconv \
    --extra-version="ffmpeg-macos-lgpl-${RELEASE_NUMBER}"; then
    tail -n 40 ffbuild/config.log >&2 || true
    die "FFmpeg configure failed (see ffbuild/config.log above)"
  fi
  make -j"$JOBS"
  make install
)

# ---------------------------------------------------------------------------
# 5. Stage: strip, keep the signature valid
# ---------------------------------------------------------------------------

step "Staging $NAME"
TOP="$STAGE/$NAME"
mkdir -p "$TOP/bin" "$TOP/licenses"
SIGNATURE_NOTES=""
for prog in ffmpeg ffprobe; do
  cp "$PREFIX/bin/$prog" "$TOP/bin/$prog"
  chmod 755 "$TOP/bin/$prog"
  strip "$TOP/bin/$prog"
  if codesign --verify --strict "$TOP/bin/$prog" >/dev/null 2>&1; then
    how="the linker's ad-hoc signature (from ld), still valid after strip; not re-signed"
  else
    codesign --sign - --force "$TOP/bin/$prog"
    codesign --verify --strict "$TOP/bin/$prog" || die "$prog: signature invalid after re-signing"
    how="re-signed ad hoc with codesign -s - -f after strip, because strip invalidated the linker's ad-hoc signature"
  fi
  signature_details=$(codesign --display --verbose=2 "$TOP/bin/$prog" 2>&1)
  flags=$(printf '%s\n' "$signature_details" | sed -n 's/.*flags=\(0x[0-9a-f]*([^)]*)\).*/\1/p')
  note="$prog: ${how} (CodeDirectory flags ${flags:-unknown})"
  echo "$note"
  SIGNATURE_NOTES="${SIGNATURE_NOTES}- ${note}
"
done

# License texts: in the archive and as individual release assets.
FFMPEG_LICENSE_ASSET="ffmpeg-COPYING.LGPLv2.1.txt"
cp "$FFMPEG_SRC/COPYING.LGPLv2.1" "$TOP/LICENSE.txt"
cp "$FFMPEG_SRC/COPYING.LGPLv2.1" "$DIST/$FFMPEG_LICENSE_ASSET"
# "<source file> <asset name>" per line.
LICENSE_FILES="$DAV1D_SRC/COPYING dav1d-COPYING.txt
$OPUS_SRC/COPYING opus-COPYING.txt
$LIBVPX_SRC/LICENSE libvpx-LICENSE.txt
$LIBVPX_SRC/PATENTS libvpx-PATENTS.txt"
while read -r license_src license_name; do
  cp "$license_src" "$TOP/licenses/$license_name"
  cp "$license_src" "$DIST/$license_name"
done <<EOF
$LICENSE_FILES
EOF

# ---------------------------------------------------------------------------
# 6. Build record
# ---------------------------------------------------------------------------

step "Recording the build environment"
version_output=$("$TOP/bin/ffmpeg" -hide_banner -version)
FFMPEG_VERSION_LINE=$(first_line "$version_output")
CONFIGURATION_LINE=$(printf '%s\n' "$version_output" | sed -n 's/^configuration: //p')
[ -n "$CONFIGURATION_LINE" ] || die "ffmpeg -version printed no configuration line"

if xcode_output=$(xcodebuild -version 2>/dev/null); then
  XCODE_INFO=$(printf '%s\n' "$xcode_output" | tr '\n' ' ' | sed 's/ *$//')
elif clt_output=$(pkgutil --pkg-info=com.apple.pkg.CLTools_Executables 2>/dev/null); then
  XCODE_INFO="Command Line Tools $(printf '%s\n' "$clt_output" | sed -n 's/^version: //p'), no Xcode selected"
else
  XCODE_INFO="unknown"
fi
DEVELOPER_DIR_INFO=$(xcode-select -p 2>/dev/null || echo unknown)
SDK_VERSION=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || echo unknown)
SDK_BUILD=$(xcrun --sdk macosx --show-sdk-build-version 2>/dev/null || echo unknown)
MACOS_INFO="$(sw_vers -productVersion) ($(sw_vers -buildVersion))"
if [ -n "${ImageOS:-}" ] || [ -n "${ImageVersion:-}" ]; then
  RUNNER_INFO="GitHub-hosted runner, image ${ImageOS:-unknown} ${ImageVersion:-unknown}"
else
  RUNNER_INFO="not a GitHub-hosted runner (local build)"
fi
if [ -n "${GITHUB_RUN_ID:-}" ]; then
  RUN_INFO="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID}"
else
  RUN_INFO="none"
fi
CLANG_INFO=$(first_line "$(clang --version)")
MAKE_INFO=$(first_line "$(make --version)")
NINJA_INFO=$(ninja --version)
PKGCONFIG_INFO="$(pkg-config --version) ($(command -v pkg-config))"
PYTHON_INFO=$(python3 --version 2>&1)
GIT_INFO=$(git --version)

FENCE='```'

# The part of the record that is known before the archive exists. It goes into
# the archive as BUILD-INFO.md and opens dist/build-info.md.
write_build_record() {
  cat <<EOF
# FFmpeg ${FFMPEG_VERSION} for macOS arm64 (LGPL), ${RELEASE_NUMBER}

Static \`ffmpeg\` and \`ffprobe\` for macOS on Apple silicon, built from source
under the GNU Lesser General Public License, version 2.1 or later. This is not
an official FFmpeg release. The FFmpeg libraries are linked statically with
dav1d (BSD-2-Clause), Opus (BSD-3-Clause) and libvpx (BSD-3-Clause, with the
libvpx PATENTS grant); the binaries reference only macOS system libraries.

The corresponding sources, the license texts and the build scripts are
attached to the same release.

## Configuration

${FENCE}
${FFMPEG_VERSION_LINE}
configuration: ${CONFIGURATION_LINE}
${FENCE}

## Sources

| Source | Version | Origin | Pinned by |
|--------|---------|--------|-----------|
| FFmpeg | ${FFMPEG_VERSION} | ${FFMPEG_URL} | SHA-256 \`${FFMPEG_SHA256}\` |
| dav1d | ${DAV1D_VERSION} | ${DAV1D_URL} | SHA-256 \`${DAV1D_SHA256}\` |
| Opus | ${OPUS_VERSION} | ${OPUS_URL} | SHA-256 \`${OPUS_SHA256}\` |
| libvpx | ${LIBVPX_VERSION} | ${LIBVPX_REPO} tag \`${LIBVPX_TAG}\` | commit \`${LIBVPX_COMMIT}\` |

libvpx has no byte-stable upstream tarball, so the release carries
\`${LIBVPX_TARBALL}\`, a \`git archive\` of the pinned commit, with SHA-256
\`${LIBVPX_ARCHIVE_SHA256}\`. The other source tarballs are attached exactly as
downloaded.

## Build environment

- Runner: ${RUNNER_INFO}
- Workflow run: ${RUN_INFO}
- macOS: ${MACOS_INFO}
- Xcode: ${XCODE_INFO} (expected in CI: Xcode ${XCODE_VERSION}, selected by the workflow)
- Developer directory: ${DEVELOPER_DIR_INFO}
- macOS SDK: ${SDK_VERSION} (${SDK_BUILD})
- MACOSX_DEPLOYMENT_TARGET: ${MACOSX_DEPLOYMENT_TARGET}
- Build scripts commit: ${SCRIPTS_INFO}

## Build tools

- Compiler: ${CLANG_INFO}
- Meson: ${MESON_VERSION} (pip, hash-checked)
- Ninja: ${NINJA_INFO}
- pkg-config: ${PKGCONFIG_INFO}
- Python: ${PYTHON_INFO}
- Make: ${MAKE_INFO}
- Git: ${GIT_INFO}

## Strip and signature

${SIGNATURE_NOTES}
EOF
}

write_build_record >"$TOP/BUILD-INFO.md"

# ---------------------------------------------------------------------------
# 7. Archive and dist/
# ---------------------------------------------------------------------------

step "Creating $(basename "$ARCHIVE")"
# Member paths start with "$NAME/" (no leading "./").
tar -C "$STAGE" --no-mac-metadata --no-xattrs \
  --uid 0 --gid 0 --uname root --gname wheel \
  -cJf "$ARCHIVE" "$NAME"

members=$(tar -tJf "$ARCHIVE")
while read -r member; do
  case "$member" in
    "$NAME"/* | "$NAME") ;;
    *) die "unexpected archive member: $member" ;;
  esac
done <<EOF
$members
EOF

# Hash the binaries as a download yields them: extracted from the archive.
mkdir -p "$WORK/verify"
for prog in ffmpeg ffprobe; do
  tar -xOf "$ARCHIVE" -- "$NAME/bin/$prog" >"$WORK/verify/$prog"
done
ARCHIVE_SHA256=$(sha256_of "$ARCHIVE")
FFMPEG_BIN_SHA256=$(sha256_of "$WORK/verify/ffmpeg")
FFPROBE_BIN_SHA256=$(sha256_of "$WORK/verify/ffprobe")
[ "$FFMPEG_BIN_SHA256" = "$(sha256_of "$TOP/bin/ffmpeg")" ] || die "ffmpeg in the archive differs from the staged one"
[ "$FFPROBE_BIN_SHA256" = "$(sha256_of "$TOP/bin/ffprobe")" ] || die "ffprobe in the archive differs from the staged one"

step "Copying sources into dist/"
cp "$DOWNLOADS/$FFMPEG_TARBALL" "$DOWNLOADS/$DAV1D_TARBALL" "$DOWNLOADS/$OPUS_TARBALL" "$DIST/"

if [ -n "$SCRIPTS_COMMIT" ]; then
  SCRIPTS_TARBALL="ffmpeg-macos-lgpl-${SCRIPTS_COMMIT}.tar.gz"
  git -C "$repo_root" archive --format=tar.gz --prefix="ffmpeg-macos-lgpl-${SCRIPTS_COMMIT}/" \
    --output="$DIST/$SCRIPTS_TARBALL" "$SCRIPTS_COMMIT"
  SCRIPTS_ASSET="\`${SCRIPTS_TARBALL}\` (\`git archive\` of ${SCRIPTS_COMMIT})"
else
  echo "notice: the repository has no commit, so the build scripts tarball is skipped" >&2
  SCRIPTS_ASSET="not attached (local build without a commit)"
fi

step "Writing dist/build-info.md and dist/SHA256SUMS"
{
  write_build_record
  cat <<EOF
## Archive and binaries

| File | SHA-256 |
|------|---------|
| \`$(basename "$ARCHIVE")\` | \`${ARCHIVE_SHA256}\` |
| \`${NAME}/bin/ffmpeg\` | \`${FFMPEG_BIN_SHA256}\` |
| \`${NAME}/bin/ffprobe\` | \`${FFPROBE_BIN_SHA256}\` |

The binary hashes are of the files extracted from the archive
(\`tar -xOf <archive> -- <member>\`).

Build scripts: ${SCRIPTS_ASSET}

\`SHA256SUMS\` lists the SHA-256 of every file attached to the release.
EOF
} >"$DIST/build-info.md"

(
  cd "$DIST"
  export LC_ALL=C
  shasum -a 256 -- * >"$WORK/SHA256SUMS"
)
mv "$WORK/SHA256SUMS" "$DIST/SHA256SUMS"

step "Done"
echo "Archive: $ARCHIVE"
echo "  sha256 $ARCHIVE_SHA256"
echo "  ffmpeg  $FFMPEG_BIN_SHA256"
echo "  ffprobe $FFPROBE_BIN_SHA256"
ls -l "$DIST"

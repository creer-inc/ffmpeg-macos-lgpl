#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
#
# Mirror the LGPL builds of one FFmpeg-Builds autobuild release, unmodified, together with
# the source code that corresponds to them.
#
#   mirror/mirror.sh <upstream_tag>        e.g. mirror/mirror.sh autobuild-2026-11-30-12-45
#
# Inputs (in this folder, one set per upstream tag):
#   <upstream_tag>.sha256          the archives to mirror, in `sha256sum -c` format
#   <upstream_tag>.commit          the FFmpeg-Builds commit the tag must point to
#   <upstream_tag>.ffmpeg-commit   the full FFmpeg commit named (abbreviated) in the archive names
#   <upstream_tag>.image           FFmpeg-Builds' base image, by digest
#
# Output: dist/ (must not exist yet; it is created only when every check has passed)
#   - the upstream archives, byte-identical, checked three ways: the hash computed here, the
#     pinned hash, and the digest the upstream release API reports
#   - ffmpeg-builds-<short>.tar.gz   FFmpeg-Builds build scripts at the tag's commit
#   - ffmpeg-<version>-source.tar.xz FFmpeg source at the commit named in the archive names
#   - src-<stage>.tar.xz             source of each FFmpeg-Builds stage the archives use
#   - src-<stage>-vendor.tar.xz      Rust crates a stage fetches at build time (rav1e)
#   - THIRD-PARTY-NOTICES.txt         license files of every included component but FFmpeg
#   - LICENSE.txt, COPYING.GPLv3, SOURCES.md, release-notes.md, SHA256SUMS
#
# Requires: git, curl, jq, xz, tar, unzip, file, docker, and bash 4 or later on PATH for
# FFmpeg-Builds' download.sh (this script itself also runs on bash 3.2). Downloads several
# GB. Set GH_TOKEN or GITHUB_TOKEN to raise the GitHub API rate limit; only the API request
# here uses it, and both are unset right after it. No container and no FFmpeg-Builds script
# receives them.
set -euo pipefail

readonly UPSTREAM_REPO="FFmpeg-Builds/FFmpeg-Builds"
readonly UPSTREAM_GIT="https://github.com/${UPSTREAM_REPO}.git"
readonly UPSTREAM_API="https://api.github.com/repos/${UPSTREAM_REPO}"
readonly UPSTREAM_DOWNLOAD="https://github.com/${UPSTREAM_REPO}/releases/download"
readonly FFMPEG_GIT="https://github.com/FFmpeg/FFmpeg.git"
# FFmpeg-Builds' own tool image, under the name download.sh runs. The digest comes from
# mirror/<tag>.image; the pinned image is tagged with this name so that download.sh uses it.
# This script runs generate.sh, readelf, strings, cargo and tar in it by digest, so that they
# behave the same on every host.
readonly BASE_IMAGE="ghcr.io/ffmpeg-builds/ffmpeg-builds/base:latest"
readonly MAX_ASSET_BYTES=2147483648 # GitHub's limit for one release asset (2 GiB)
# Stages whose build fetches Rust crates from crates.io instead of taking them from the
# download cache. Their crates are vendored into src-<stage>-vendor.tar.xz.
readonly CARGO_VENDOR_STAGES="50-rav1e"
# Shared libraries the Linux build may load from the user's system: glibc and the GCC runtime.
readonly LINUX_SYSTEM_LIBS="libc.so.6 libm.so.6 libdl.so.2 librt.so.1 libpthread.so.0 libmvec.so.1 ld-linux-x86-64.so.2 libgcc_s.so.1"

die() {
  echo "mirror.sh: $*" >&2
  exit 1
}

log() {
  echo "mirror.sh: $*" >&2
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

size_of() {
  wc -c <"$1" | tr -d ' '
}

root="$(cd "$(dirname "$0")/.." && pwd)"
dist="$root/dist"

[[ $# -eq 1 ]] || die "usage: mirror/mirror.sh <upstream_tag>"
tag="$1"
[[ "$tag" =~ ^autobuild-[0-9]{4}(-[0-9]{2}){4}$ ]] ||
  die "not an FFmpeg-Builds autobuild tag: $tag"
pins="$root/mirror/$tag.sha256"
commit_file="$root/mirror/$tag.commit"
[[ -f "$pins" ]] || die "no pinned hashes for $tag (expected mirror/$tag.sha256)"
[[ -f "$commit_file" ]] || die "no pinned commit for $tag (expected mirror/$tag.commit)"
ffmpeg_commit_file="$root/mirror/$tag.ffmpeg-commit"
image_file="$root/mirror/$tag.image"
[[ -f "$ffmpeg_commit_file" ]] ||
  die "no pinned FFmpeg commit for $tag (expected mirror/$tag.ffmpeg-commit)"
[[ -f "$image_file" ]] || die "no pinned base image for $tag (expected mirror/$tag.image)"
[[ ! -e "$dist" ]] || die "dist/ already exists; remove it first"

work="$root/work/mirror-$tag"
out="$work/out" # becomes dist/ once every check has passed
rm -rf "$out"
mkdir -p "$out"

for tool in git curl jq xz tar unzip file docker; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done

# --- Pins --------------------------------------------------------------------------------
# Every archive name looks like ffmpeg-<version>-<target>-lgpl-<ffver>.<ext>, for example
# ffmpeg-n9.1-7-gb19b76de55-win64-lgpl-9.1.zip. The FFmpeg version, its commit, the target and
# the FFmpeg-Builds add-in (9.1) are read from the names instead of being repeated here.
expected_commit="$(tr -d '[:space:]' <"$commit_file")"
[[ "$expected_commit" =~ ^[0-9a-f]{40}$ ]] || die "mirror/$tag.commit is not a commit hash"
ffmpeg_commit="$(tr -d '[:space:]' <"$ffmpeg_commit_file")"
[[ "$ffmpeg_commit" =~ ^[0-9a-f]{40}$ ]] || die "mirror/$tag.ffmpeg-commit is not a commit hash"
base_ref="$(tr -d '[:space:]' <"$image_file")"
[[ "$base_ref" =~ ^ghcr\.io/ffmpeg-builds/ffmpeg-builds/base@sha256:[0-9a-f]{64}$ ]] ||
  die "mirror/$tag.image is not ghcr.io/ffmpeg-builds/ffmpeg-builds/base@sha256:<digest>"

names=()
hashes=()
targets=()
ffmpeg_version=""
ffver=""
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ -n "$line" ]] || continue
  [[ "$line" =~ ^([0-9a-f]{64})\ \ (ffmpeg-(n[0-9.]+(-[0-9]+-g[0-9a-f]+)?)-([a-z0-9]+)-lgpl-([0-9.]+)\.(zip|tar\.xz))$ ]] ||
    die "mirror/$tag.sha256: not an LGPL archive pin: $line"
  names+=("${BASH_REMATCH[2]}")
  hashes+=("${BASH_REMATCH[1]}")
  targets+=("${BASH_REMATCH[5]}")
  [[ -z "$ffmpeg_version" || "$ffmpeg_version" == "${BASH_REMATCH[3]}" ]] ||
    die "mirror/$tag.sha256: the archives name different FFmpeg versions"
  [[ -z "$ffver" || "$ffver" == "${BASH_REMATCH[6]}" ]] ||
    die "mirror/$tag.sha256: the archives name different FFmpeg-Builds add-ins"
  ffmpeg_version="${BASH_REMATCH[3]}"
  ffver="${BASH_REMATCH[6]}"
done <"$pins"
[[ ${#names[@]} -gt 0 ]] || die "mirror/$tag.sha256 is empty"
# n9.1-7-gb19b76de55 names a commit after the tag n9.1; a plain n9.1 names the tag itself.
if [[ "$ffmpeg_version" == *-g* ]]; then
  ffmpeg_ref="${ffmpeg_version##*-g}"
  [[ "$ffmpeg_commit" == "$ffmpeg_ref"* ]] ||
    die "mirror/$tag.ffmpeg-commit ($ffmpeg_commit) does not start with $ffmpeg_ref from the archive names"
else
  ffmpeg_ref="$ffmpeg_version"
fi

# --- 1. Upstream archives, checked three ways ---------------------------------------------
api_get() {
  local token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
  if [[ -n "$token" ]]; then
    # The header is read from stdin so that the token is not visible in the process list.
    printf 'Authorization: Bearer %s\n' "$token" |
      curl -fsSL --retry 3 -H @- -H "Accept: application/vnd.github+json" "$1"
  else
    curl -fsSL --retry 3 -H "Accept: application/vnd.github+json" "$1"
  fi
}

log "reading the upstream release $tag"
api_get "$UPSTREAM_API/releases/tags/$tag" >"$work/release.json"
# Nothing after this point needs the token.
unset GH_TOKEN GITHUB_TOKEN

for i in "${!names[@]}"; do
  name="${names[$i]}"
  pinned="${hashes[$i]}"
  digest="$(jq -r --arg n "$name" \
    '[.assets[] | select(.name == $n) | .digest // ""] | if length == 1 then .[0] else "" end' \
    "$work/release.json")"
  [[ -n "$digest" ]] || die "$name: the upstream release has no such asset or no digest"
  [[ "$digest" == "sha256:$pinned" ]] ||
    die "$name: upstream digest $digest does not match the pinned sha256:$pinned"

  log "downloading $name"
  curl -fsSL --retry 3 -o "$out/$name" "$UPSTREAM_DOWNLOAD/$tag/$name"
  computed="$(sha256_of "$out/$name")"
  [[ "$computed" == "$pinned" ]] ||
    die "$name: downloaded file has sha256 $computed, pinned $pinned"
done

# --- 2. License text from the archives -----------------------------------------------------
# Each archive carries FFmpeg's license file as <archive stem>/LICENSE.txt; all must agree.
for i in "${!names[@]}"; do
  name="${names[$i]}"
  case "$name" in
  *.zip) unzip -p "$out/$name" "${name%.zip}/LICENSE.txt" >"$work/LICENSE.$i.txt" ;;
  *.tar.xz) tar -xJf "$out/$name" -O "${name%.tar.xz}/LICENSE.txt" >"$work/LICENSE.$i.txt" ;;
  esac
  [[ -s "$work/LICENSE.$i.txt" ]] || die "$name: no LICENSE.txt"
  cmp -s "$work/LICENSE.0.txt" "$work/LICENSE.$i.txt" ||
    die "$name: LICENSE.txt differs from ${names[0]}"
done
if ! grep -q "GNU LESSER GENERAL PUBLIC LICENSE" "$work/LICENSE.0.txt" ||
  ! grep -q "Version 3" "$work/LICENSE.0.txt"; then
  die "LICENSE.txt in the archives is not the LGPL v3"
fi
cp "$work/LICENSE.0.txt" "$out/LICENSE.txt"

# --- 3. FFmpeg-Builds build scripts at the tag's commit -----------------------------------
log "resolving $tag in $UPSTREAM_GIT"
# An annotated tag is listed twice; the peeled line (^{}) names the commit.
refs="$(git ls-remote "$UPSTREAM_GIT" "refs/tags/$tag" "refs/tags/$tag^{}")"
tag_commit="$(awk -v r="refs/tags/$tag^{}" '$2 == r { print $1 }' <<<"$refs")"
[[ -n "$tag_commit" ]] || tag_commit="$(awk -v r="refs/tags/$tag" '$2 == r { print $1 }' <<<"$refs")"
[[ -n "$tag_commit" ]] || die "$tag does not exist in $UPSTREAM_GIT"
[[ "$tag_commit" == "$expected_commit" ]] ||
  die "$tag points to $tag_commit, pinned $expected_commit"

fb="$work/ffmpeg-builds"
# The checkout is reused between runs so that download.sh can reuse .cache/downloads; all
# other leftovers are removed.
[[ -d "$fb/.git" ]] || git init -q "$fb"
git -C "$fb" fetch -q --depth 1 "$UPSTREAM_GIT" "$expected_commit"
git -C "$fb" checkout -q --force --detach "$expected_commit"
git -C "$fb" clean -q -ffdx -e /.cache/
fb_short="${expected_commit:0:7}"
fb_archive="ffmpeg-builds-$fb_short.tar.gz"
git -C "$fb" archive --format=tar.gz --prefix="ffmpeg-builds-$fb_short/" \
  -o "$out/$fb_archive" "$expected_commit"

# --- 4. FFmpeg source -----------------------------------------------------------------------
# FFmpeg-Builds clones release/<ffver> for each build; clone it the same way, with its tags,
# and take the commit named in the archive names.
ff="$work/ffmpeg"
rm -rf "$ff"
log "cloning FFmpeg release/$ffver"
git clone -q --filter=blob:none --no-checkout --branch="release/$ffver" "$FFMPEG_GIT" "$ff"
resolved="$(git -C "$ff" rev-parse --verify --quiet "$ffmpeg_ref^{commit}")" ||
  die "FFmpeg $ffmpeg_ref is not in $FFMPEG_GIT"
[[ "$resolved" == "$ffmpeg_commit" ]] ||
  die "FFmpeg $ffmpeg_ref resolves to $resolved, pinned $ffmpeg_commit"
git -C "$ff" merge-base --is-ancestor "$ffmpeg_commit" "refs/remotes/origin/release/$ffver" ||
  die "FFmpeg $ffmpeg_commit is not on release/$ffver"
git -C "$ff" checkout -q --detach "$ffmpeg_commit"
described="$(sh "$ff/ffbuild/version.sh" "$ff")"
[[ "$described" == "$ffmpeg_version" ]] ||
  die "FFmpeg $ffmpeg_commit describes itself as $described, the archives say $ffmpeg_version"
ffmpeg_archive="ffmpeg-$ffmpeg_version-source.tar.xz"
# FF_VERSION makes a build from this tree report the same version without the git history.
git -C "$ff" archive --format=tar --prefix="ffmpeg-$ffmpeg_version/" \
  --add-virtual-file="ffmpeg-$ffmpeg_version/FF_VERSION:$ffmpeg_version"$'\n' "$ffmpeg_commit" | xz -T0 >"$out/$ffmpeg_archive"
cp "$ff/COPYING.GPLv3" "$out/COPYING.GPLv3"

# --- 5. Base image ---------------------------------------------------------------------------
# Pull by digest and give it the name download.sh runs. download.sh uses plain `docker run`,
# which pulls only when the name is missing locally, so it runs this image; that is checked
# again after download.sh.
log "pulling $base_ref"
docker pull -q "$base_ref" >/dev/null
docker tag "$base_ref" "$BASE_IMAGE"
base_id="$(docker image inspect -f '{{.Id}}' "$base_ref")"
[[ "$(docker image inspect -f '{{.Id}}' "$BASE_IMAGE")" == "$base_id" ]] ||
  die "$BASE_IMAGE is not the pinned image after tagging"

# --- 5a. Configuration of the mirrored builds ----------------------------------------------
# Every FFmpeg library embeds its configure line. Reject the builds if any of them enables
# GPL or nonfree parts. Where the host can run the Linux build, its `-version` is checked too.
mkdir -p "$work/bin"
for i in "${!names[@]}"; do
  name="${names[$i]}"
  for tool in ffmpeg ffprobe; do
    case "$name" in
    *.zip)
      member="${name%.zip}/bin/$tool.exe"
      unzip -p "$out/$name" "$member" >"$work/bin/$tool.$i"
      ;;
    *.tar.xz)
      member="${name%.tar.xz}/bin/$tool"
      tar -xJf "$out/$name" -O "$member" >"$work/bin/$tool.$i"
      ;;
    esac
    [[ -s "$work/bin/$tool.$i" ]] || die "$name: no $member"
    chmod 755 "$work/bin/$tool.$i"
    docker run --rm --network none -v "$work/bin:/b:ro" "$base_ref" \
      strings -n 8 "/b/$tool.$i" | { grep -e '--prefix=' || true; } | sort -u >"$work/bin/$tool.$i.config"
    [[ -s "$work/bin/$tool.$i.config" ]] || die "$member: no configure line found"
    ! grep -qE -e '(^| )--enable-(gpl|nonfree)( |$)' "$work/bin/$tool.$i.config" ||
      die "$member was configured with --enable-gpl or --enable-nonfree"
  done
done
docker_arch="$(docker info -f '{{.Architecture}}')"
for i in "${!names[@]}"; do
  [[ "${targets[$i]}" == linux64 ]] || continue
  if [[ "$docker_arch" != x86_64 ]]; then
    log "not running the linux64 ffmpeg on a $docker_arch Docker host; checked its strings only"
    continue
  fi
  docker run --rm --network none -v "$work/bin:/b:ro" "$base_ref" "/b/ffmpeg.$i" -hide_banner -version \
    >"$work/bin/ffmpeg.$i.version" || die "${names[$i]}: ffmpeg -version failed"
  grep -q '^configuration: ' "$work/bin/ffmpeg.$i.version" ||
    die "${names[$i]}: ffmpeg -version prints no configuration"
  ! grep -E '^configuration: ' "$work/bin/ffmpeg.$i.version" |
    grep -qE -e '(^| )--enable-(gpl|nonfree)( |$)' ||
    die "${names[$i]}: ffmpeg -version shows --enable-gpl or --enable-nonfree"
done

# --- 5b. Linking of the Linux build --------------------------------------------------------

elf_notes="$work/elf-notes.md"
: >"$elf_notes"
for i in "${!names[@]}"; do
  name="${names[$i]}"
  [[ "${targets[$i]}" == linux* ]] || continue
  mkdir -p "$work/elf"
  tar -xJf "$out/$name" -O "${name%.tar.xz}/bin/ffmpeg" >"$work/elf/ffmpeg"
  {
    echo "### \`${name%.tar.xz}/bin/ffmpeg\`"
    echo
    echo '```'
    echo "\$ file ffmpeg"
    (cd "$work/elf" && file ffmpeg)
    echo "\$ readelf -d ffmpeg | grep NEEDED"
    docker run --rm --network none -v "$work/elf:/elf:ro" "$base_ref" readelf -d /elf/ffmpeg |
      { grep NEEDED || echo "(no NEEDED entries)"; } | tee "$work/elf/needed.txt"
    echo '```'
    echo
  } >>"$elf_notes"
  # The license notes below say that only glibc and libgcc_s are loaded from the system.
  while IFS= read -r lib; do
    [[ " $LINUX_SYSTEM_LIBS " == *" $lib "* ]] ||
      die "${name%.tar.xz}/bin/ffmpeg needs $lib, which is neither glibc nor libgcc_s"
  done < <(sed -nE 's/.*Shared library: \[([^]]+)\].*/\1/p' "$work/elf/needed.txt")
done

# --- 6. Component sources -------------------------------------------------------------------
# generate.sh writes one Dockerfile per target. For every stage the variant enables, it
# writes `ENV SELF="<script>" STAGENAME="<basename of script without .sh>"`, and, when the
# stage downloads anything, a RUN line that mounts
#   .cache/downloads/<STAGENAME>_<sha256 of the stage's ffbuild_dockerdl output>.tar.xz
# download.sh creates that same file name for every stage. The mounted file is the exact
# source the build used, so it is taken from the RUN line, not recomputed.
# The API token is for this script only; upstream scripts never see it.
upstream_env=(env -u REGISTRY_OVERRIDE -u DOCKER_TAG_SUFFIX -u GH_TOKEN -u GITHUB_TOKEN
  "GITHUB_REPOSITORY=$UPSTREAM_REPO")

selection="$work/stages.tsv" # <script> <cache file> <target>
: >"$selection"
for target in "${targets[@]}"; do
  log "generating the $target lgpl $ffver Dockerfile"
  # The checkout is mounted read-only; generate.sh runs on a copy (without the download cache
  # and git data) inside the container and the Dockerfile is printed out.
  # shellcheck disable=SC2016 # expanded by the container's shell
  docker run --rm --network none -u "$(id -u):$(id -g)" -e "GITHUB_REPOSITORY=$UPSTREAM_REPO" \
    -v "$fb:/fb:ro" "$base_ref" bash -c '
      set -e
      mkdir /tmp/fb
      tar -C /fb --exclude=./.cache --exclude=./.git -cf - . | tar -C /tmp/fb -xf -
      cd /tmp/fb
      bash ./generate.sh "$1" lgpl "$2" >&2
      cat Dockerfile' generate "$target" "$ffver" >"$work/Dockerfile.$target" ||
    die "generate.sh failed for $target"
  sed -nE 's#^RUN --mount=src=([^,]+),dst=/stage\.sh --mount=src=(\.cache/downloads/[^,]+\.tar\.xz),dst=/cache\.tar\.xz .*#\1 \2#p' \
    "$work/Dockerfile.$target" | awk -v t="$target" '{ print $1 "\t" $2 "\t" t }' >>"$selection"
  mounts="$(grep -c '\.cache/downloads/' "$work/Dockerfile.$target" || true)"
  rows="$(grep -c $'\t'"$target\$" "$selection" || true)"
  [[ "$rows" -gt 0 && "$rows" -eq "$mounts" ]] ||
    die "the $target Dockerfile mounts $mounts downloads but $rows were recognised; has generate.sh changed?"
done

# One row per stage: <stage> <script> <cache file> <targets, comma-separated>
stages="$work/stages-merged.tsv"
sort -t$'\t' -k1,1 -k2,2 -k3,3 "$selection" | awk -F'\t' '
  { key = $1 "\t" $2; if (key != prev) { if (prev != "") print row; row = key "\t" $3; prev = key }
    else row = row "," $3 }
  END { if (prev != "") print row }' |
  while IFS=$'\t' read -r script cache used; do
    # Both paths are used on the host; keep them inside the checkout.
    [[ "$script" =~ ^scripts\.d/([^/]+/)?[^/]+\.sh$ && "$script" != *..* ]] ||
      die "unexpected stage script path in a Dockerfile: $script"
    [[ "$cache" =~ ^\.cache/downloads/[^/]+\.tar\.xz$ && "$cache" != *..* ]] ||
      die "unexpected download cache path in a Dockerfile: $cache"
    stage="$(basename "$script" .sh)"
    [[ "$(basename "$cache")" == "${stage}_"* ]] ||
      die "$script mounts $cache; expected a file named after the stage ($stage)"
    printf '%s\t%s\t%s\t%s\n' "$stage" "$script" "$cache" "$used"
  done | sort >"$stages"
dupes="$(cut -f1 "$stages" | uniq -d)"
[[ -z "$dupes" ]] || die "different sources share a stage name: $dupes"

# download.sh fetches every stage in scripts.d, including GPL-only ones that are not mirrored,
# and stops at the first one whose server is down. Remove the stages the archives do not use
# from the work checkout first. download.sh itself is unchanged; the next run's checkout
# restores the files, and ffmpeg-builds-<short>.tar.gz was made from the commit, not this tree.
cut -f2 "$stages" | LC_ALL=C sort -u >"$work/keep.txt"
(cd "$fb" && find scripts.d -maxdepth 2 -type f -name '*.sh') | LC_ALL=C sort |
  LC_ALL=C comm -23 - "$work/keep.txt" | while IFS= read -r unused; do
  rm -f "$fb/$unused"
done

# The checkout must be the pinned commit with only those stage scripts removed.
expected_status="$(LC_ALL=C comm -23 <(cd "$fb" && git ls-files scripts.d | LC_ALL=C sort) \
  "$work/keep.txt" | grep -E '\.sh$' | sed 's/^/ D /' || true)"
actual_status="$(git -C "$fb" status --porcelain --untracked-files=all | LC_ALL=C sort)"
[[ "$actual_status" == "$(LC_ALL=C sort <<<"$expected_status")" ]] ||
  die "the FFmpeg-Builds checkout has changes besides the removed stage scripts"
[[ "$(git -C "$fb" rev-parse HEAD)" == "$expected_commit" ]] ||
  die "the FFmpeg-Builds checkout is not at $expected_commit"

bash_major="$(bash -c 'echo "${BASH_VERSINFO[0]}"')"
[[ "$bash_major" -ge 4 ]] ||
  die "FFmpeg-Builds' download.sh needs bash 4 or later on PATH (found $bash_major)"
log "running FFmpeg-Builds' download.sh for $(wc -l <"$work/keep.txt" | tr -d ' ') stages"
"${upstream_env[@]}" bash "$fb/download.sh" >"$work/download.log" 2>&1 ||
  die "download.sh failed; see $work/download.log"
[[ "$(docker image inspect -f '{{.Id}}' "$BASE_IMAGE")" == "$base_id" ]] ||
  die "$BASE_IMAGE changed while download.sh ran; it did not use the pinned image"

sources_rows="$work/sources-rows.md"
components="$work/components.tsv" # input of third-party-notices.sh
: >"$sources_rows"
: >"$components"
while IFS=$'\t' read -r stage script cache used; do
  [[ -f "$fb/$cache" && ! -L "$fb/$cache" ]] ||
    die "stage $stage: download.sh did not create $cache"
  asset="src-$stage.tar.xz"
  cp "$fb/$cache" "$out/$asset"
  # Read the recipe from the pinned commit, not the work tree that download.sh could write to.
  recipe="$(git -C "$fb" show "$expected_commit:$script")"
  upstream="$({ grep -E '^SCRIPT_[A-Z0-9_]+=' <<<"$recipe" || true; } | tr -d "\"'" |
    awk '{ printf "%s`%s`", (NR > 1 ? "<br>" : ""), $0 }')"
  printf 'stage\t%s\t/out/%s\t%s\t%s\n' "$stage" "$asset" "$asset" \
    "$({ grep -E '^SCRIPT_[A-Z0-9_]+=' <<<"$recipe" || true; } | tr -d "\"'" | paste -sd ';' - |
      sed 's/;/; /g')" >>"$components"
  # shellcheck disable=SC2016 # the backticks are Markdown
  printf '| %s | `%s` | %s | %s | `%s` | %s |\n' \
    "$stage" "$script" "${upstream:-—}" "$asset" "$(sha256_of "$out/$asset")" "${used//,/, }" \
    >>"$sources_rows"
done <"$stages"

# --- 6b. Rust crates ------------------------------------------------------------------------
# FFmpeg-Builds' rav1e stage runs cargo at build time, which fetches the crates in Cargo.lock
# from crates.io; they are not in the download cache. Vendor them with cargo from the base
# image. `cargo vendor` only downloads and unpacks crates: it builds nothing and runs no build
# scripts. The container gets no token.
cargo_version="$(docker run --rm --network none "$base_ref" cargo --version)"
vendor_notes="$work/vendor-notes.md"
: >"$vendor_notes"
for stage in $CARGO_VENDOR_STAGES; do
  [[ -f "$out/src-$stage.tar.xz" ]] || continue
  vdir="$work/vendor-$stage"
  rm -rf "$vdir"
  mkdir -p "$vdir/src" "$vdir/pack/.cargo"
  tar -xJf "$out/src-$stage.tar.xz" -C "$vdir/src"
  [[ -f "$vdir/src/Cargo.lock" ]] || die "stage $stage: no Cargo.lock in its source"
  log "vendoring the Rust crates of $stage"
  # Run in the source tree with a relative target so that the printed config says "vendor".
  docker run --rm -u "$(id -u):$(id -g)" -e CARGO_HOME=/tmp/cargo-home -v "$vdir:/v" -w /v/src \
    "$base_ref" cargo vendor --locked --versioned-dirs vendor \
    >"$vdir/pack/.cargo/config.toml" 2>"$work/vendor-$stage.log" ||
    die "cargo vendor failed for $stage; see $work/vendor-$stage.log"
  mv "$vdir/src/vendor" "$vdir/pack/vendor"
  # Every package in Cargo.lock with a source (registry or git) is a crate to vendor; the
  # workspace's own packages have none.
  locked="$(grep -c '^source = ' "$vdir/src/Cargo.lock" || true)"
  vendored="$(find "$vdir/pack/vendor" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
  [[ "$locked" -gt 0 && "$vendored" -eq "$locked" ]] ||
    die "stage $stage: vendored $vendored crates, Cargo.lock lists $locked"
  cc_locked="$(awk '$0 == "name = \"cc\"" { getline; gsub(/version = |"/, ""); print }' \
    "$vdir/src/Cargo.lock")"
  asset="src-$stage-vendor.tar.xz"
  # Fixed times and one xz thread, so that the same crates always give the same bytes.
  docker run --rm --network none -u "$(id -u):$(id -g)" -v "$vdir:/v" "$base_ref" \
    tar --sort=name --owner=0 --group=0 --numeric-owner --mtime=@0 -I "xz -T1" \
    -cf "/v/$asset" -C /v/pack .
  mv "$vdir/$asset" "$out/$asset"
  printf 'crates\t%s\t/out/%s\t%s\t%s\n' "$stage" "$asset" "$asset" \
    "crates.io, as locked in the Cargo.lock of src-$stage.tar.xz" >>"$components"
  {
    echo "- \`$asset\`: the $vendored crates in the \`Cargo.lock\` of \`src-$stage.tar.xz\`, from"
    echo "  \`cargo vendor --locked --versioned-dirs\`, with the \`.cargo/config.toml\` it printed. Extract"
    echo "  it into the extracted \`src-$stage.tar.xz\` to build offline."
    echo "- SHA-256: \`$(sha256_of "$out/$asset")\`"
    echo "- Made with $cargo_version in \`$base_ref\`."
    if [[ -n "$cc_locked" ]]; then
      echo "- FFmpeg-Builds runs \`cargo update cc\` before building, so the \`cc\` crate it used may"
      echo "  be newer than the locked $cc_locked included here. \`cc\` is a build-time helper that"
      echo "  compiles C code; it is not linked into the library."
    fi
    echo
  } >>"$vendor_notes"
done

# --- 6c. Third-party notices ---------------------------------------------------------------
log "collecting the license files of $(wc -l <"$components" | tr -d ' ') sources"
notices="THIRD-PARTY-NOTICES.txt"
docker run --rm --network none -u "$(id -u):$(id -g)" -v "$out:/out:ro" -v "$work:/w:ro" \
  -v "$root/mirror:/m:ro" "$base_ref" \
  bash /m/third-party-notices.sh /w/components.tsv "$tag" >"$work/$notices" ||
  die "third-party-notices.sh failed"
mv "$work/$notices" "$out/$notices"
notices_count="$(grep -c '^Component: ' "$out/$notices" || true)"
notices_missing="$(sed -n '/^Components with no license file found$/,$p' "$out/$notices" |
  grep -c '^- ' || true)"

# --- 7. SOURCES.md and release notes --------------------------------------------------------
{
  echo "# Sources for the FFmpeg-Builds $tag LGPL builds"
  echo
  echo "## Mirrored archives (unmodified)"
  echo
  echo "| Archive | SHA-256 |"
  echo "|---|---|"
  for i in "${!names[@]}"; do
    echo "| ${names[$i]} | \`${hashes[$i]}\` |"
  done
  echo
  echo "Each hash was checked three ways: computed from the download, pinned in"
  echo "\`mirror/$tag.sha256\`, and reported by the upstream release API. The configure line"
  echo "embedded in each \`ffmpeg\` and \`ffprobe\` has neither \`--enable-gpl\` nor \`--enable-nonfree\`."
  echo
  echo "## FFmpeg"
  echo
  echo "- Source: \`$ffmpeg_archive\` (\`git archive\` of $FFMPEG_GIT, branch \`release/$ffver\`,"
  echo "  commit \`$ffmpeg_commit\`, \`ffbuild/version.sh\` reports \`$ffmpeg_version\`). The only"
  echo "  file added is \`FF_VERSION\`, so that a build from this tree reports the same version."
  echo "- SHA-256: \`$(sha256_of "$out/$ffmpeg_archive")\`"
  echo "- License: LGPL v3 or later (\`--enable-version3\`). \`LICENSE.txt\` is the copy shipped in"
  echo "  the archives (\`COPYING.LGPLv3\`); \`COPYING.GPLv3\` is included because the LGPL v3"
  echo "  incorporates the terms of the GPL v3."
  echo
  echo "## Build scripts"
  echo
  echo "- \`$fb_archive\`: \`git archive\` of $UPSTREAM_GIT at \`$expected_commit\` (the commit"
  echo "  \`$tag\` points to), including \`scripts.d/\`, \`variants/\` and \`patches/\`"
  echo "- SHA-256: \`$(sha256_of "$out/$fb_archive")\`"
  echo "- Stage sources were fetched by that commit's \`download.sh\` in \`$base_ref\`"
  echo "  (pinned in \`mirror/$tag.image\`, run under the name \`$BASE_IMAGE\`)."
  echo
  echo "## Component sources"
  echo
  echo "One asset per FFmpeg-Builds stage that the \`<target> lgpl $ffver\` builds above use"
  echo "(\`generate.sh\` output for $(printf '%s ' "${targets[@]}" | sed 's/ $//; s/ /, /g')), exactly as"
  echo "\`download.sh\` packed it. Each component's license text is inside its source."
  echo
  echo "Limits of this list:"
  echo
  echo "- The sources were fetched by FFmpeg-Builds' own recipes (\`ffbuild_dockerdl\` in each"
  echo "  stage script), not by this mirror. Most recipes pin a git commit, but not every one is"
  echo "  pinned by content hash: some fetch a tag or a branch name (for example the openssl"
  echo "  tag), an svn revision (libmp3lame), or run fetch steps of their own (for example"
  echo "  \`autogen\`, submodule and subproject downloads)."
  echo "- The cache file name is the hash of the recipe text, not of the content fetched, so the"
  echo "  same name does not prove the same bytes. The SHA-256 above is that of the file this"
  echo "  mirror fetched."
  echo
  echo "| Stage | Script | Upstream | Asset | SHA-256 | Used by |"
  echo "|---|---|---|---|---|---|"
  cat "$sources_rows"
  echo
  echo "## Third-party notices"
  echo
  echo "- \`$notices\`: the license files of the $notices_count components above (stages and"
  echo "  vendored crates) other than FFmpeg, taken from their sources: files named \`LICENSE*\`,"
  echo "  \`LICENCE*\`, \`COPYING*\`, \`COPYRIGHT*\`, \`NOTICE*\`, \`PATENTS*\` or \`UNLICENSE*\` at the"
  echo "  top level, or one level down when the top level has none. A source with no such file"
  echo "  gets the license comments at the top of its C sources; a crate with none gets the"
  echo "  standard text of the license its Cargo.toml declares, with its listed authors."
  echo "- $notices_missing sources have neither; they are listed at the end of the file."
  echo "- SHA-256: \`$(sha256_of "$out/$notices")\`"
  echo
  if [[ -s "$vendor_notes" ]]; then
    echo "## Rust crates fetched at build time"
    echo
    cat "$vendor_notes"
  fi
  if [[ -s "$elf_notes" ]]; then
    echo "## Linking of the Linux build"
    echo
    echo "Everything is linked statically except these shared libraries, which are loaded from"
    echo "the user's system and are not shipped:"
    echo
    echo "- glibc (\`libc\`, \`libm\`, \`libdl\`, \`librt\`, \`libpthread\`, \`libmvec\`, \`ld-linux-x86-64\`),"
    echo "  the operating system's C library"
    echo "- \`libgcc_s.so.1\`, the operating system's GCC runtime library, licensed under the GPL v3"
    echo "  with the GCC Runtime Library Exception"
    echo
    cat "$elf_notes"
  fi
} >"$out/SOURCES.md"

{
  echo "Unmodified copies of the LGPL builds from the FFmpeg-Builds release"
  echo "[$tag](https://github.com/$UPSTREAM_REPO/releases/tag/$tag), with the source code"
  echo "that corresponds to them and their third-party notices ($notices). These are not"
  echo "official FFmpeg builds."
  echo
  sed '1d' "$out/SOURCES.md"
} >"$out/release-notes.md"

# --- 8. Checksums and size limit ------------------------------------------------------------
(
  cd "$out"
  for f in *; do
    printf '%s  %s\n' "$(sha256_of "$f")" "$f"
  done >"$work/SHA256SUMS"
  mv "$work/SHA256SUMS" SHA256SUMS
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c --quiet SHA256SUMS
  else
    shasum -a 256 -c --quiet SHA256SUMS
  fi
) || die "SHA256SUMS does not verify"

for f in "$out"/*; do
  [[ "$(size_of "$f")" -lt "$MAX_ASSET_BYTES" ]] ||
    die "$(basename "$f") is 2 GiB or larger, over the limit for a release asset"
done

# The archives in dist/ must still be the pinned ones.
for i in "${!names[@]}"; do
  [[ "$(sha256_of "$out/${names[$i]}")" == "${hashes[$i]}" ]] ||
    die "${names[$i]} changed during the run"
done

mv "$out" "$dist"
log "done: $(find "$dist" -type f | wc -l | tr -d ' ') files in dist/"

# ffmpeg-macos-lgpl

LGPL builds of `ffmpeg` and `ffprobe`, published as GitHub releases together with the
complete corresponding source code. This repository holds two things:

1. **macOS arm64 builds**, made from source by the workflow in this repository.
2. **Unmodified mirrors of the Windows x64 and Linux x64 LGPL builds** of
   [FFmpeg-Builds](https://github.com/FFmpeg-Builds/FFmpeg-Builds), with the source code of
   everything those builds contain.

These are not official FFmpeg builds. FFmpeg is a trademark of Fabrice Bellard, originator of
the FFmpeg project. Nothing here is built with `--enable-gpl` or `--enable-nonfree`.

## Releases

| Release tag | Contents | ffmpeg license |
|-------------|----------|----------------|
| `ffmpeg-<version>-macos-arm64-r<N>` | macOS arm64 (macOS 13 or later), statically linked with dav1d, Opus and libvpx | LGPL-2.1-or-later |
| `mirror-<upstream tag>-r<N>` | FFmpeg-Builds `win64-lgpl` and `linux64-lgpl` archives, byte-identical to upstream | LGPL-3.0-or-later (upstream configures with `--enable-version3`) |

Each release body says how the release was made and gives the SHA-256 of its main assets.
`SHA256SUMS` in each release lists every asset. A published release is never changed. A
rebuild or a redone mirror gets a new tag (`-r<N+1>`), so a pinned URL and hash keep
pointing at the same bytes.

## macOS arm64 build

The workflow `.github/workflows/build-macos-arm64.yml` runs on `macos-26` and builds:

- FFmpeg from the official release tarball (pinned by SHA-256)
- dav1d and Opus from their official release tarballs (pinned by SHA-256)
- libvpx from the commit of its release tag (pinned by commit; there is no byte-stable tarball)

All the versions, URLs and hashes live in [`macos/sources.sh`](macos/sources.sh). FFmpeg is
configured with `--disable-autodetect`, and only these are enabled explicitly: zlib, bzip2,
iconv, AudioToolbox and VideoToolbox from macOS, and libdav1d, libopus and libvpx. The full
`configure` line is in each release body and in `ffmpeg -version`.

The binaries depend only on libraries and frameworks that ship with macOS (`/usr/lib`,
`/System/Library`). They carry an ad-hoc signature and are not notarized. The signature is
the linker's, or is re-applied after stripping; `BUILD-INFO.md` records which.

[`macos/check.sh`](macos/check.sh) runs on the packed archive before anything is published.
It checks:

- the license, from the `configure` line and `ffmpeg -L`
- the encoders, decoders, filters, muxers, demuxers and devices that must be present
- the linked libraries, the architecture, the minimum macOS version and the code signature
- a short encode and probe run

A macOS release contains:

- `ffmpeg-<version>-r<N>-macos-arm64-lgpl.tar.xz`, which holds `bin/ffmpeg`, `bin/ffprobe`,
  the license texts and `BUILD-INFO.md`
- the source tarballs of FFmpeg, dav1d, Opus and libvpx, as they were built
- `ffmpeg-macos-lgpl-<commit>.tar.gz`, the scripts of this repository that made the build
- the license texts and `SHA256SUMS`

### Building locally

On an Apple silicon Mac with the Xcode command line tools, `ninja`, `pkgconf` and `python3`,
run:

```sh
macos/build.sh
macos/check.sh dist/ffmpeg-9.1-r1-macos-arm64-lgpl.tar.xz
```

The build uses `work/` and writes to `dist/`. Meson is installed into a virtualenv under
`work/`. Libraries from Homebrew are not used. A local build is not byte-identical to a
release build.

## Mirrors of FFmpeg-Builds

The workflow `.github/workflows/mirror-ffmpeg-builds.yml` runs
[`mirror/mirror.sh`](mirror/mirror.sh) for one upstream `autobuild-*` tag. That tag needs its
pins in `mirror/`:

- `<tag>.sha256`, the archives to mirror and their SHA-256
- `<tag>.commit`, the FFmpeg-Builds commit the tag must point to
- `<tag>.ffmpeg-commit`, the FFmpeg commit the archives were built from
- `<tag>.image`, the digest of FFmpeg-Builds' tool image used to fetch the sources

Each archive is accepted only if three values agree: the hash computed after download, the
pinned hash, and the digest reported by the upstream release.

The corresponding source is collected by running FFmpeg-Builds' own scripts at that commit,
keeping only the stages that the mirrored LGPL variants use. A mirror release contains:

- the upstream archives, unmodified
- the FFmpeg-Builds scripts at the tag's commit
- the FFmpeg source at the commit named in the archive names
- one `src-<stage>.tar.xz` for each stage that was built in, plus the Rust crates that rav1e
  was built with
- `SOURCES.md`, which lists every stage with its repository, commit and hash
- `THIRD-PARTY-NOTICES.txt`, with the license texts and copyright notices of the components
  other than FFmpeg, collected from their sources
- the LGPL v3 and GPL v3 texts, and `SHA256SUMS`

## Publishing

Both workflows are started by hand (`workflow_dispatch`). With `publish: false` they only
build or collect, check, and upload a workflow artifact. With `publish: true`, which is
accepted from `main` only, they also create the release:

1. A job with read-only access builds or collects, and checks.
2. For macOS, a second job on a fresh runner checks the uploaded artifact again, using only
   the scripts and pins of the commit being built:
   - every file must be listed in `SHA256SUMS` and match it
   - the source tarballs must match `macos/sources.sh`
   - the build scripts of that commit must be included
   - `macos/check.sh` must pass
3. A separate job with `contents: write`, in the `release` environment, checks the assets
   again with [`ci/verify-dist.sh`](ci/verify-dist.sh). For macOS, `SHA256SUMS` must be the
   one the second job checked; for a mirror, the archives must match `mirror/<tag>.sha256`.
   It then creates the tag, creates the release as a draft with the assets, and publishes it
   ([`ci/release.sh`](ci/release.sh)).

With `publish: true`, both workflows refuse a tag or release that already exists. If GitHub
cannot say whether one exists, they fail rather than guess. If publishing fails before the
release is public, the draft and the tag that run created are deleted, so the same run can
be repeated. If the cleanup itself fails, delete the draft release and the tag by hand
before running again.

### Repository settings

The workflows rely on these settings:

- **Actions → General → Workflow permissions**: read repository contents only. Each job asks
  for what it needs.
- **Releases → immutable releases**: on. A published release, its assets and its tag cannot
  be changed afterwards.
- **Environments → `release`**: created before the first publish, with a required reviewer
  and with deployment branches limited to `main`. The `main`-only checks in the workflow
  files can be edited on another branch; this environment rule cannot. If the environment is
  missing, GitHub creates it without protection when a job first uses it.

## License

The scripts and workflows in this repository are licensed under the GNU Lesser General Public
License, version 2.1 or (at your option) any later version. See [LICENSE](LICENSE).

The binaries in the releases are under the licenses stated in each release. The license texts
are in the archives and are attached to each release.

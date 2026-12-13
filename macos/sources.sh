#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
#
# Pinned inputs of the macOS arm64 build. This file is sourced (not executed) by
# macos/build.sh and by the workflow; it is the only place these values live.
#
# Every SHA-256 below was computed from the file downloaded from the listed URL.
# libvpx has no byte-stable official tarball, so it is pinned by the commit its
# release tag points to; build.sh checks the cloned commit and ships a
# `git archive` of it.
#
# To rebuild with different inputs, change the values here and bump
# RELEASE_NUMBER: a published release is never replaced.

# shellcheck disable=SC2034 # The variables are used by the scripts that source this file.

# Release number of this build of FFMPEG_VERSION. The release tag is
# ffmpeg-${FFMPEG_VERSION}-macos-arm64-${RELEASE_NUMBER}.
RELEASE_NUMBER="r1"

# FFmpeg (LGPL-2.1-or-later as configured by build.sh). Signed release tarball;
# the signature (ffmpeg-9.1.tar.xz.asc) was checked against the FFmpeg release
# signing key FCF986EA15E6E293A5644F10B4322F04D67658D8 when this hash was pinned.
FFMPEG_VERSION="9.1"
FFMPEG_URL="https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz"
FFMPEG_SHA256="1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433"

# dav1d (BSD-2-Clause). The hash matches the upstream dav1d-1.5.5.tar.xz.sha256.
DAV1D_VERSION="1.5.5"
DAV1D_URL="https://downloads.videolan.org/pub/videolan/dav1d/${DAV1D_VERSION}/dav1d-${DAV1D_VERSION}.tar.xz"
DAV1D_SHA256="ca96b1d0ba3f01f55de7231d775892b64994ba061aaeeaaa4f662a390b3abf9e"

# Opus (BSD-3-Clause). The hash matches the upstream SHA256SUMS.txt.
OPUS_VERSION="1.6.1"
OPUS_URL="https://downloads.xiph.org/releases/opus/opus-${OPUS_VERSION}.tar.gz"
OPUS_SHA256="6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1"

# libvpx (BSD-3-Clause plus PATENTS). LIBVPX_COMMIT is the commit the annotated
# tag v${LIBVPX_VERSION} points to (`git ls-remote <repo> refs/tags/v<ver>^{}`).
LIBVPX_VERSION="1.17.0"
LIBVPX_REPO="https://chromium.googlesource.com/webm/libvpx"
LIBVPX_TAG="v${LIBVPX_VERSION}"
LIBVPX_COMMIT="6df3ec34557879fff673706f4a1d9fbd0f3a6f0e"

# Meson, installed into a virtualenv with pip in hash-checking mode.
MESON_VERSION="1.12.1"
MESON_WHEEL_SHA256="930bc7542cbd9f57009e182fd014eba48cf1a0180a7b9006d2d32d8f168d8b02"

# Xcode selected by the workflow (/Applications/Xcode_${XCODE_VERSION}.app).
# build.sh does not select Xcode; it records whichever toolchain is active.
XCODE_VERSION="26.6"

# Oldest macOS the binaries support (LC_BUILD_VERSION minos).
MACOSX_DEPLOYMENT_TARGET="13.0"
# libvpx names targets by Darwin version: Darwin 22 is macOS 13. Change both
# values together.
LIBVPX_TARGET="arm64-darwin22-gcc"

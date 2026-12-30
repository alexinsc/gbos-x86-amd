#!/bin/sh
# Fetch the kernel build inputs into the container volume "gbos-ksrc":
#
#   /build/src                     AOSP kernel/common (android17-6.18-lts) at the pinned commit
#   /build/inputs/clang-r584948b  AOSP clang prebuilt (same toolchain the shipped kernel used)
#   /build/inputs/KernelSU        KernelSU sources (tiann/KernelSU, tag v3.3.2)
#
# Everything is skipped when it is already at the pinned version, so re-running is cheap.
# Needs: docker or podman, git, curl, tar, gzip. ~2.5 GB of downloads, ~7 GB in the volume.
set -e
cd "$(dirname "$0")/.."
ROOT=$(pwd)

VOL=gbos-ksrc
KSRC_COMMIT=9a2b741e393318774a1b39b2dbc293e0415e9219   # AOSP kernel/common android17-6.18-lts (6.18.70 + 208 commits)
KSRC_URL=https://android.googlesource.com/kernel/common
CLANG_TAG=android-17.0.0_r1        # AOSP prebuilts/clang/host/linux-x86
CLANG_DIR=clang-r584948b           # the toolchain the shipped kernel #37 was built with
KSU_TAG=v3.3.2

CONTAINER=${CONTAINER:-$(command -v docker || command -v podman || true)}
IMG=${GBOS_FETCH_IMAGE:-localhost/gbos-kbuild:latest}

DL=$ROOT/build/dl
mkdir -p "$DL"
say() { printf '\n== %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[ -n "$CONTAINER" ] || die "neither docker nor podman is installed"
"$CONTAINER" info >/dev/null 2>&1 || die "$CONTAINER is installed but not running"
"$CONTAINER" volume inspect "$VOL" >/dev/null 2>&1 || "$CONTAINER" volume create "$VOL" >/dev/null

# --- 1. kernel source --------------------------------------------------------------
if "$CONTAINER" run --rm -v "$VOL":/build "$IMG" sh -c "test -f /build/src/Makefile && [ \"\$(cat /build/src/.gbos-ksrc-commit 2>/dev/null)\" = '$KSRC_COMMIT' ]"; then
  say "kernel source: $KSRC_COMMIT already present in $VOL"
else
  say "kernel source: android.googlesource.com kernel/common @ $KSRC_COMMIT"
  # A shallow git fetch of the pinned commit, exported with git archive (a plain tree, no .git, as the tarball was). Git checks
  # every object against its hash, so the commit id is the integrity check. The +archive/<commit>.tar.gz download used before is
  # generated on request: its bytes (and the sha256 this script used to pin) changed while the tree did not.
  G=$DL/kernel-common.git
  [ -d "$G" ] || git init -q --bare "$G"
  git -C "$G" cat-file -e "$KSRC_COMMIT^{commit}" 2>/dev/null || git -C "$G" fetch -q --depth 1 "$KSRC_URL" "$KSRC_COMMIT"
  [ "$(git -C "$G" rev-parse "$KSRC_COMMIT^{commit}")" = "$KSRC_COMMIT" ] || die "could not fetch $KSRC_COMMIT from $KSRC_URL"
  git -C "$G" archive --format=tar "$KSRC_COMMIT" | "$CONTAINER" run --rm -i -v "$VOL":/build "$IMG" \
    sh -c "set -e; rm -rf /build/src; mkdir -p /build/src; tar -xf - -C /build/src; printf '%s\n' '$KSRC_COMMIT' > /build/src/.gbos-ksrc-commit"
fi

# --- 2. AOSP clang -----------------------------------------------------------------
if "$CONTAINER" run --rm -v "$VOL":/build "$IMG" test -x /build/inputs/$CLANG_DIR/bin/clang; then
  say "clang: present in $VOL"
else
  say "clang: android.googlesource.com prebuilts/clang/host/linux-x86 ($CLANG_TAG)"
  rm -rf "$DL/clang-prebuilts"
  git clone --filter=blob:none --sparse --depth 1 --branch "$CLANG_TAG" \
    https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86 "$DL/clang-prebuilts"
  git -C "$DL/clang-prebuilts" sparse-checkout set "$CLANG_DIR"
  # Only the toolchain is needed; the NDK runtimes and the C++ library are not.
  rm -rf "$DL/clang-prebuilts/$CLANG_DIR"/{android_libc++,musl,python3,runtimes_ndk_cxx}
  "$CONTAINER" run --rm -v "$VOL":/build -v "$DL":/dl:ro "$IMG" \
    bash -c "set -e; mkdir -p /build/inputs; cp -a /dl/clang-prebuilts/$CLANG_DIR /build/inputs/"
fi

# --- 3. KernelSU -------------------------------------------------------------------
if "$CONTAINER" run --rm -v "$VOL":/build "$IMG" sh -c "git config --global --add safe.directory /build/inputs/KernelSU && test -d /build/inputs/KernelSU/kernel && [ \"\$(git -C /build/inputs/KernelSU describe --tags --exact-match 2>/dev/null)\" = '$KSU_TAG' ]"; then
  say "KernelSU: $KSU_TAG already present in $VOL"
else
  say "KernelSU: github.com/tiann/KernelSU ($KSU_TAG)"
  rm -rf "$DL/KernelSU"
  git clone https://github.com/tiann/KernelSU "$DL/KernelSU"
  git -C "$DL/KernelSU" checkout "$KSU_TAG"
  # The kernel side derives its version from the commit count; a shallow clone would
  # report a wrong version, so keep the full history.
  "$CONTAINER" run --rm -v "$VOL":/build -v "$DL":/dl:ro "$IMG" \
    bash -c "set -e; rm -rf /build/inputs/KernelSU; cp -a /dl/KernelSU /build/inputs/KernelSU; chown -R root:root /build/inputs/KernelSU"
fi

say "done: $VOL now holds /build/src ($KSRC_COMMIT), /build/inputs/$CLANG_DIR and /build/inputs/KernelSU ($KSU_TAG)"
echo "Next: sh kernel/build_kernel.sh [BASE_CONFIG] [JOBS]"

#!/usr/bin/env bash
set -uo pipefail

WORK="${1:-/work}"
K="$WORK/dby/kernel"
O="$WORK/out"
LOG="$WORK/build.log"
: > "$LOG"

export PATH="$WORK/tc/clang10/bin:$WORK/tc/gcc49/bin:$PATH"
export KBUILD_BUILD_USER=Sun-Yunxi
export KBUILD_BUILD_HOST=SkyDiary
export KBUILD_BUILD_TIMESTAMP="2026-12-19 12:30:00 +0800"
export TZ=Asia/Shanghai
export KCFLAGS="-Wno-error -Wno-unknown-warning-option -Wno-unused-but-set-variable"

MAKE_ARGS="O=$O ARCH=arm64 CC=clang CROSS_COMPILE=aarch64-linux-android- CLANG_TRIPLE=aarch64-linux-gnu- TARGET_BUILD_VARIANT=user"

mkdir -p "$O"

echo "== clang version ==" | tee -a "$LOG"
clang --version 2>&1 | tee -a "$LOG" | head -3
aarch64-linux-android-gcc --version 2>&1 | tee -a "$LOG" | head -1

echo "== defconfig ==" | tee -a "$LOG"
make -C "$K" $MAKE_ARGS merge_kona_defconfig 2>&1 | tee -a "$LOG"

echo "== apply reference config ==" | tee -a "$LOG"
cp "$WORK/dby/config/config_dby_w09_419_permissive_susfs_sunyunxi" "$O/.config"

echo "== olddefconfig ==" | tee -a "$LOG"
make -C "$K" $MAKE_ARGS olddefconfig 2>&1 | tee -a "$LOG"

echo "== build ==" | tee -a "$LOG"
# -k: keep going after errors so a single run reports every missing/broken file
make -C "$K" $MAKE_ARGS -j4 -k Image 2>&1 | tee -a "$LOG"
RC=${PIPESTATUS[0]}
echo "make exit: $RC" | tee -a "$LOG"

if [ -f "$O/arch/arm64/boot/Image" ]; then
  ls -l "$O/arch/arm64/boot/Image" | tee -a "$LOG"
  sha256sum "$O/arch/arm64/boot/Image" | tee -a "$LOG"
fi
exit "$RC"

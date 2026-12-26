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

echo "== apply stock 4.2 config + KSU/SUSFS options ==" | tee -a "$LOG"
cp "$WORK/stock_config.txt" "$O/.config"
CFG="$K/scripts/config"
KSU_MODE="${KSU_MODE:-ksu}"
echo "KSU_MODE=$KSU_MODE" | tee -a "$LOG"
if [ "$KSU_MODE" != "plain" ]; then
  for opt in KSU KSU_LSM_SECURITY_HOOKS KSU_FEATURE_ADBROOT KSU_HEURISTIC_IN_TREE_BUILD \
           KSU_SUSFS KSU_SUSFS_ENABLE_LOG KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS KSU_SUSFS_INLINE_HOOK \
           KSU_SUSFS_OPEN_REDIRECT KSU_SUSFS_PRIORITY_UID_FILTER KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG \
           KSU_SUSFS_SPOOF_UNAME KSU_SUSFS_SUS_KSTAT KSU_SUSFS_SUS_MAP KSU_SUSFS_SUS_MOUNT \
           KSU_SUSFS_SUS_PATH SECURITY_SELINUX_DEVELOP KPROBES KPROBE_EVENTS KRETPROBES; do
    bash "$CFG" --file "$O/.config" --enable "$opt"
  done
else
  echo "plain mode: KSU explicitly disabled (Kconfig defaults it to y)" | tee -a "$LOG"
  bash "$CFG" --file "$O/.config" --disable KSU
  bash "$CFG" --file "$O/.config" --disable KSU_SUSFS
fi
# no Huawei signing key available: drop module signature enforcement
bash "$CFG" --file "$O/.config" --disable MODULE_SIG
bash "$CFG" --file "$O/.config" --disable MODULE_SIG_ALL
bash "$CFG" --file "$O/.config" --disable MODULE_SIG_FORCE
grep -E '^CONFIG_(KSU|SECURITY_SELINUX_DEVELOP|KPROBES|KRETPROBES|MODULE_SIG|IKCONFIG)' "$O/.config" | tee -a "$LOG" || true

echo "== olddefconfig ==" | tee -a "$LOG"
make -C "$K" $MAKE_ARGS olddefconfig 2>&1 | tee -a "$LOG"
echo "== config check ==" | tee -a "$LOG"
grep -E '^CONFIG_(KSU|KSU_SUSFS|KPROBES|KRETPROBES|KPROBE_EVENTS|SECURITY_SELINUX_DEVELOP)=|^# CONFIG_(KSU|KSU_SUSFS|KPROBES|KRETPROBES|KPROBE_EVENTS|SECURITY_SELINUX_DEVELOP) is not set|^# CONFIG_KSU_SUSFS is not set' "$O/.config" | tee -a "$LOG" || true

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

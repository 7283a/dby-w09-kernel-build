#!/usr/bin/env bash
set -uo pipefail

WORK="${1:-/work}"
DBY="$WORK/dby"
KSU="$WORK/ksu"
K="$DBY/kernel"

LOG="$WORK/prepare.log"
: > "$LOG"
KSU_MODE="${KSU_MODE:-ksu}"
log() { echo "== $*" | tee -a "$LOG"; }

run_patch() {
  local dir="$1"; local strip="$2"; local file="$3"; local label="$4"
  if [ ! -f "$file" ]; then
    echo "!! missing patch $file" | tee -a "$LOG"
    return 1
  fi
  echo "-- [$label] $(basename "$file")" | tee -a "$LOG"
  if patch -d "$dir" -p"$strip" --batch --forward --no-backup-if-mismatch < "$file" >> "$LOG" 2>&1; then
    echo "   ok" | tee -a "$LOG"
  else
    echo "   FAILED (see reject files)" | tee -a "$LOG"
  fi
}


# 0. GitHub uploads lose the executable bit -> restore on scripts
chmod -R u+x "$K/scripts" 2>/dev/null || true
find "$K" -type f \( -name '*.sh' -o -name '*.pl' -o -name '*.py' \) -exec chmod u+x {} + 2>/dev/null || true
log "restored executable bits for kernel scripts"

# 0b. the author's patches carry CRLF line endings; normalize both sides to LF
log "normalize line endings (CRLF -> LF)"
find "$DBY/patches" -type f -name '*.patch' -exec sed -i 's/\r$//' {} +
grep -rlI $'\r' "$K" 2>/dev/null | while IFS= read -r f; do sed -i 's/\r$//' "$f"; done

# 0c. net/netfilter/xt_mark.c includes <linux/netfilter/xt_mark.h>; the repo
#     ships only xt_MARK.h (a wrapper that itself includes xt_mark.h), so the
#     real header is missing. Add it from upstream Linux 4.19.
if [ ! -e "$K/include/uapi/linux/netfilter/xt_mark.h" ]; then
  cat > "$K/include/uapi/linux/netfilter/xt_mark.h" <<'XTMARK'
/* SPDX-License-Identifier: GPL-2.0 WITH Linux-syscall-note */
#ifndef _XT_MARK_H
#define _XT_MARK_H

#include <linux/types.h>

struct xt_mark_tginfo2 {
	__u32 mark, mask;
};

struct xt_mark_mtinfo1 {
	__u32 mark, mask;
	__u8 invert;
};

#endif /*_XT_MARK_H*/
XTMARK
  log "added upstream 4.19 xt_mark.h (missing from repo)"
fi

# 0d. the Huawei source snapshot is missing several netfilter files that the
#     Makefile still references (xt_DSCP.c, xt_HL.c, xt_RATEEST.c) and their
#     headers. Take them verbatim from upstream Linux 4.19.
if [ -d "$WORK/vendor/upstream-4.19" ]; then
  (cd "$WORK/vendor/upstream-4.19" && find . -type f -print0) | while IFS= read -r -d '' rel; do
    src="$WORK/vendor/upstream-4.19/$rel"
    dst="$K/$rel"
    if [ ! -e "$dst" ]; then
      mkdir -p "$(dirname "$dst")"
      cp "$src" "$dst"
      log "vendored upstream-4.19 file: $rel"
    fi
  done
fi
# 1. base kernel-tree patch
run_patch "$K" 1 "$DBY/patches/00-base/kernel-tree/dby_w09_stock_419_permissive_sukisu.patch" "00-base/kernel-tree"

# 2. put SukiSU-Nova kernel + uapi into drivers/kernelsu
log "copy SukiSU-Nova kernel -> drivers/kernelsu"
rm -rf "$K/drivers/kernelsu"
mkdir -p "$K/drivers/kernelsu"
# SukiSU-Nova builtin (unity) source: kernel/ + uapi/ ; kernel/include/uapi is
# a symlink to ../../uapi, so the uapi dir must sit next to kernel/.
cp -a "$KSU/kernel/." "$K/drivers/kernelsu/"
if [ -d "$KSU/uapi" ]; then
  # link target: drivers/kernelsu/include/uapi -> ../../uapi == drivers/uapi
  cp -a "$KSU/uapi" "$K/drivers/uapi"
  log "copied SukiSU uapi -> drivers/uapi (resolves drivers/kernelsu/include/uapi -> ../../uapi)"
  # The only published manager (SukiSU Nova v3.0.0, 35000-6) speaks UAPI 6;
  # this snapshot is UAPI 7 (adds ioctls only). Report 6 so the manager stops
  # warning "update manager" - set KSU_UAPI_COMPAT=7 to keep the new value.
  UAPI_COMPAT="${KSU_UAPI_COMPAT:-6}"
  if [ "$UAPI_COMPAT" != "7" ] && [ -f "$K/drivers/uapi/supercall.h" ]; then
    sed -i "s/^#define KERNEL_SU_UAPI_VERSION 7\$/#define KERNEL_SU_UAPI_VERSION $UAPI_COMPAT/" "$K/drivers/uapi/supercall.h"
    grep -n '^#define KERNEL_SU_UAPI_VERSION' "$K/drivers/uapi/supercall.h" | tee -a "$LOG"
  fi
fi
# Hide the built-in module from sysfs: /sys/module/kernelsu only exists because
# of the block_modules module_param. Remove that param (unused here) so the
# directory disappears; detection tools otherwise find it via path_quorum.
python3 - "$K/drivers/kernelsu/feature/module_blacklist.c" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
old = "module_param_cb(block_modules, &block_modules_param_ops, NULL, 0440);"
if s.count(old) != 1:
    raise SystemExit("ERROR block_modules module_param count=%d" % s.count(old))
s = s.replace(old, "/* hidden: block_modules module_param removed (no /sys/module/kernelsu) */", 1)
open(p, "w", encoding="utf-8").write(s)
print("removed block_modules module_param")
PYEOF
grep -rlI $'\r' "$K/drivers/kernelsu" 2>/dev/null | while IFS= read -r f; do sed -i 's/\r$//' "$f"; done
echo "   drivers/kernelsu files: $(find "$K/drivers/kernelsu" -type f | wc -l)" | tee -a "$LOG"
ls -l "$K/drivers/kernelsu/include/" | tee -a "$LOG"

# 3. ksu-source compat patch.
#    The compat patch was generated against the non-unity SukiSU-Nova tree and
#    does NOT apply to the unity (builtin) source, which already carries its
#    own non-GKI guards. Only apply it when the unity marker is absent.
if [ -f "$K/drivers/kernelsu/core/unity.h" ]; then
  log "unity source detected -> skipping 00-base/ksu-source compat patch"
else
  log "normalize + apply 00-base/ksu-source"
  python3 "$WORK/scripts/normalize_diff.py" "$DBY/patches/00-base/ksu-source/sukisu_nova_419_compat.patch" > "$WORK/compat.patch"
  if patch -d "$K" -p1 --batch --forward --no-backup-if-mismatch < "$WORK/compat.patch" >> "$LOG" 2>&1; then
    echo "   ok" | tee -a "$LOG"
  else
    echo "   FAILED (see reject files)" | tee -a "$LOG"
  fi
fi

# 4. 10-kernel
log "patches/10-kernel"
for f in "$DBY"/patches/10-kernel/*.patch; do run_patch "$K" 1 "$f" "10-kernel"; done

# 5. 20-susfs
log "patches/20-susfs"
run_patch "$K" 1 "$DBY/patches/20-susfs/susfs_patch_to_4.19.patch" "20-susfs"
run_patch "$K" 1 "$DBY/patches/20-susfs/susfs_huawei_fixups.patch" "20-susfs"

# 6. 30-ksu
log "patches/30-ksu"
for f in "$DBY"/patches/30-ksu/kernel-tree/*.patch; do
  base=$(basename "$f")
  case "$KSU_MODE" in
    ksu_nohooks)
      log "KSU_MODE=ksu_nohooks -> skip $base"
      continue ;;
    ksu_reboot_only)
      if [ "$base" != "ksu-reboot-hook.patch" ]; then
        log "KSU_MODE=ksu_reboot_only -> skip $base"
        continue
      fi ;;
    ksu_noexec)
      if [ "$base" = "ksu-execve-hook.patch" ]; then
        log "KSU_MODE=ksu_noexec -> skip $base"
        continue
      fi ;;
  esac
  if [ "$base" = "ksu-execve-hook.patch" ] && [ "${KSU_HOOKVARIANT:-all}" != "all" ]; then
    keeps=""
    case "$KSU_HOOKVARIANT" in
      exec_only) keeps="fs/exec.c" ;;
      open_only) keeps="fs/open.c" ;;
      stat_only) keeps="fs/stat.c" ;;
      no_exec)   keeps="fs/open.c fs/stat.c" ;;
      *)         keeps="" ;;
    esac
    python3 "$WORK/scripts/split_patch.py" "$f" "$WORK/execve_hook_$KSU_HOOKVARIANT.patch" $keeps
    run_patch "$K" 1 "$WORK/execve_hook_$KSU_HOOKVARIANT.patch" "30-ksu/kernel-tree[$KSU_HOOKVARIANT]"
    continue
  fi
  run_patch "$K" 1 "$f" "30-ksu/kernel-tree"
done
for f in "$DBY"/patches/30-ksu/ksu-source/*.patch; do run_patch "$K/drivers/kernelsu" 2 "$f" "30-ksu/ksu-source"; done

# 7. 40-version (may not apply to v3.0.0; harmless)
log "patches/40-version"
run_patch "$K/drivers/kernelsu" 2 "$DBY/patches/40-version/version_fix_35000_6.patch" "40-version"

# 8. 50-selinux
log "patches/50-selinux-setenforce"
for f in "$DBY"/patches/50-selinux-setenforce/*.patch; do run_patch "$K" 1 "$f" "50-selinux"; done

# 9. The author's kernel-tree hook patch calls ksu_handle_faccessat_inline(const
#    char __user **) / ksu_handle_stat_inline(const char __user **), but the
#    unity source only exports ksu_handle_faccessat(int *dfd, const char __user
#    **, int *mode, int *flags) and ksu_handle_stat(int *dfd, const char __user
#    **, int *flags). Both ignore the extra arguments, so adapt the call sites.
log "adapt ksu sucompat hook ABI"
python3 - "$K/fs/open.c" "$K/fs/stat.c" <<'PYEOF'
import sys
open_p, stat_p = sys.argv[1], sys.argv[2]
s = open(open_p, encoding="utf-8").read()
s = s.replace(
    "extern int ksu_handle_faccessat_inline(const char __user **filename_user);",
    "extern int ksu_handle_faccessat(int *dfd, const char __user **filename_user, int *mode, int *flags);")
s = s.replace(
    "ksu_handle_faccessat_inline(&filename);",
    "ksu_handle_faccessat(NULL, &filename, NULL, NULL);")
open(open_p, "w", encoding="utf-8").write(s)
s = open(stat_p, encoding="utf-8").read()
s = s.replace(
    "extern int ksu_handle_stat_inline(const char __user **filename_user);",
    "extern int ksu_handle_stat(int *dfd, const char __user **filename_user, int *flags);")
s = s.replace(
    "ksu_handle_stat_inline(&filename);",
    "ksu_handle_stat(NULL, &filename, NULL);")
open(stat_p, "w", encoding="utf-8").write(s)
print("sucompat hook ABI adapted")
PYEOF
grep -rn "ksu_handle_[a-z_]*_inline" "$K/fs" "$K/kernel" "$K/mm" 2>/dev/null | tee -a "$LOG" || true

# 10. sucompat faccessat/stat hooks for the >=3.14 (struct filename) ABI.
#     With CONFIG_KSU_SUSFS the unity source exports
#       ksu_handle_faccessat(int *, struct filename **, int *, int *)
#       ksu_handle_stat(int *, struct filename **, int *)
#     The author's 30-ksu fs/open.c + fs/stat.c hunks call the old
#     const char __user ** ABI (crash at boot), so instead hook the
#     getname_flags() result, following the SUSFS reference integration.
log "install struct-filename sucompat hooks (faccessat/stat)"
KSU_MODE_ENV="$KSU_MODE" python3 - "$K/fs/open.c" "$K/fs/stat.c" "$K/fs/namei.c" <<'PYEOF'
import os
import sys

open_p, stat_p, namei_p = sys.argv[1], sys.argv[2], sys.argv[3]
mode = os.environ.get("KSU_MODE_ENV", "ksu")
if mode == "plain":
    print("plain mode: skip struct-filename sucompat hooks")
    sys.exit(0)


def sub_block(s, anchor, old, new, label, span=4000):
    i = s.find(anchor)
    if i < 0:
        raise SystemExit("ERROR anchor not found: " + label)
    block = s[i:i + span]
    if block.count(old) != 1:
        raise SystemExit("ERROR %s: block count=%d" % (label, block.count(old)))
    block = block.replace(old, new)
    return s[:i] + block + s[i + span:]


# --- fs/open.c: do_faccessat ---
s = open(open_p, encoding="utf-8").read()
s = s.replace(
    "long do_faccessat(int dfd, const char __user *filename, int mode)\n{",
    "#ifdef CONFIG_KSU_SUSFS\n"
    "#include <linux/jump_label.h>\n"
    "extern struct static_key_true ksu_su_compat_enabled;\n"
    "extern bool __ksu_is_allow_uid_for_current(uid_t uid);\n"
    "extern int filename_lookup(int dfd, struct filename *name, unsigned flags, struct path *path, struct path *root);\n"
    "extern int ksu_handle_faccessat(int *dfd, struct filename **filename, int *mode, int *__unused_flags);\n"
    "#endif\n\n"
    "long do_faccessat(int dfd, const char __user *filename, int mode)\n{", 1)
s = sub_block(s, "long do_faccessat(",
    "\tunsigned int lookup_flags = LOOKUP_FOLLOW;\n",
    "\tunsigned int lookup_flags = LOOKUP_FOLLOW;\n"
    "#ifdef CONFIG_KSU_SUSFS\n"
    "\tstruct filename *fname = NULL;\n"
    "#endif\n",
    "open local")
s = sub_block(s, "long do_faccessat(",
    "retry:\n\tres = user_path_at(dfd, filename, lookup_flags, &path);\n",
    "retry:\n"
    "#ifdef CONFIG_KSU_SUSFS\n"
    "\tfname = getname_flags(filename, lookup_flags, NULL);\n"
    "\tif (static_branch_likely(&ksu_su_compat_enabled) &&\n"
    "\t    unlikely(__ksu_is_allow_uid_for_current(current_uid().val)))\n"
    "\t\tksu_handle_faccessat(&dfd, &fname, &mode, NULL);\n"
    "\tres = filename_lookup(dfd, fname, lookup_flags, &path, NULL);\n"
    "#else\n"
    "\tres = user_path_at(dfd, filename, lookup_flags, &path);\n"
    "#endif\n",
    "open hook")
open(open_p, "w", encoding="utf-8").write(s)

# --- fs/stat.c: vfs_statx ---
t = open(stat_p, encoding="utf-8").read()
t = t.replace(
    "int vfs_statx(int dfd, const char __user *filename, int flags,\n",
    "#ifdef CONFIG_KSU_SUSFS\n"
    "#include <linux/jump_label.h>\n"
    "extern struct static_key_true ksu_su_compat_enabled;\n"
    "extern bool __ksu_is_allow_uid_for_current(uid_t uid);\n"
    "extern int filename_lookup(int dfd, struct filename *name, unsigned flags, struct path *path, struct path *root);\n"
    "extern int ksu_handle_stat(int *dfd, struct filename **filename, int *flags);\n"
    "#endif\n\n"
    "int vfs_statx(int dfd, const char __user *filename, int flags,\n", 1)
t = sub_block(t, "int vfs_statx(",
    "\tunsigned int lookup_flags = LOOKUP_FOLLOW | LOOKUP_AUTOMOUNT;\n",
    "\tunsigned int lookup_flags = LOOKUP_FOLLOW | LOOKUP_AUTOMOUNT;\n"
    "#ifdef CONFIG_KSU_SUSFS\n"
    "\tstruct filename *fname = NULL;\n"
    "#endif\n",
    "stat local")
t = sub_block(t, "int vfs_statx(",
    "retry:\n\terror = user_path_at(dfd, filename, lookup_flags, &path);\n",
    "retry:\n"
    "#ifdef CONFIG_KSU_SUSFS\n"
    "\tfname = getname_flags(filename, lookup_flags, NULL);\n"
    "\tif (static_branch_likely(&ksu_su_compat_enabled) &&\n"
    "\t    unlikely(__ksu_is_allow_uid_for_current(current_uid().val)))\n"
    "\t\tksu_handle_stat(&dfd, &fname, &flags);\n"
    "\terror = filename_lookup(dfd, fname, lookup_flags, &path, NULL);\n"
    "#else\n"
    "\terror = user_path_at(dfd, filename, lookup_flags, &path);\n"
    "#endif\n",
    "stat hook")
open(stat_p, "w", encoding="utf-8").write(t)

# --- fs/namei.c: export filename_lookup (Huawei 4.19 makes it static) ---
n = open(namei_p, encoding="utf-8").read()
old = ("static int filename_lookup(int dfd, struct filename *name, unsigned flags,\n"
       "\t\t\t   struct path *path, struct path *root)\n")
new = ("int filename_lookup(int dfd, struct filename *name, unsigned flags,\n"
       "\t\t    struct path *path, struct path *root)\n")
if n.count(old) != 1:
    raise SystemExit("ERROR namei filename_lookup: count=%d" % n.count(old))
n = n.replace(old, new, 1)
open(namei_p, "w", encoding="utf-8").write(n)

print("struct-filename sucompat hooks installed")
PYEOF
grep -n "ksu_handle_stat\|ksu_handle_faccessat\|getname_flags\|filename_lookup" "$K/fs/open.c" "$K/fs/stat.c" | tee -a "$LOG" || true

# --- UAPI compat shim -------------------------------------------------------
# The only published SukiSU-Nova userspace (ksud + manager v3.0.0) speaks
# UAPI 6 and aborts on any mismatch; this kernel snapshot is UAPI 7, which
# only ADDS ioctls (all 6-era ioctls remain). Report 6 to that legacy
# userspace so the kernel keeps working, and 7 to everyone else so Zygisk
# Next 1.5.4 (which requires >= 7) accepts this kernel.
python3 - "$K/drivers/kernelsu/supercall/dispatch.c" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
old = "cmd.uapi_version = KERNEL_SU_UAPI_VERSION;"
if s.count(old) != 1:
    raise SystemExit("ERROR dispatch.c uapi_version assignment count=%d" % s.count(old))
new = old + """
	/* compat shim: SukiSU-Nova v3.0.0 userspace (ksud, the manager app, its
	 * bundled ksud which the build renames to a random lib*.so, and the su
	 * applet) is UAPI 6 and refuses to run on a mismatch; UAPI 7 only adds
	 * ioctls, so it is safe to report 6 to it. Everyone else (Zygisk Next
	 * 1.5.4 etc.) still sees 7. */
	if (!strcmp(current->comm, "ksud") ||
	    !strcmp(current->comm, "su") ||
	    !strcmp(current->comm, "com.sukisu.nova") ||
	    !strncmp(current->comm, "lib", 3))
		cmd.uapi_version = 6;"""
if "#include <linux/string.h>" not in s:
    s = "#include <linux/string.h>\n" + s
s = s.replace(old, new, 1)
open(p, "w", encoding="utf-8").write(s)
print("installed UAPI compat shim (ksud/manager see 6, others 7)")
PYEOF
grep -n "uapi_version" "$K/drivers/kernelsu/supercall/dispatch.c" | tee -a "$LOG"

# --- /proc/cpuinfo Hardware line --------------------------------------------
# envdetector (小骨检测) compares the cpuinfo "Hardware" line against
# Build.HARDWARE (ro.hardware = qcom) and against its Snapdragon table; the
# stock Qualcomm socinfo string "Qualcomm Technologies, Inc KONA" gets flagged
# as a spoofed model. Report the platform's own ro.hardware value instead.
python3 - "$K/arch/arm64/kernel/cpuinfo.c" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
old = (
    '\tif (!arch_read_hardware_id)\n'
    '\t\tseq_printf(m, "Hardware\\t: %s\\n", machine_name);\n'
    '\telse\n'
    '\t\tseq_printf(m, "Hardware\\t: %s\\n", arch_read_hardware_id());'
)
if s.count(old) != 1:
    raise SystemExit("ERROR cpuinfo Hardware block count=%d" % s.count(old))
new = (
    '\t/* report the platform ro.hardware value ("qcom") so cpuinfo matches\n'
    '\t * Build.HARDWARE (envdetector cross-check) */\n'
    '\tseq_printf(m, "Hardware\\t: %s\\n", "qcom");'
)
s = s.replace(old, new, 1)
open(p, "w", encoding="utf-8").write(s)
print("cpuinfo Hardware line forced to qcom")
PYEOF
grep -n "Hardware" "$K/arch/arm64/kernel/cpuinfo.c" | tail -5 | tee -a "$LOG"

# --- kernel banner: report the stock kernel string ---------------------------
# Risk Detector compares /proc/version against the stock banner; the CI build's
# own banner (Sun-Yunxi@SkyDiary / clang 10.0.5 / build date, and a release
# without the trailing '+') is flagged as a tampered kernel string.
# Pin both linux_banner (dmesg) and linux_proc_banner (/proc/version) to the
# exact banner of the stock DBY-W09 boot image.
python3 - "$K/init/version.c" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
stock = ("Linux version 4.19.157-perf+ (HarmonyOS@localhost) "
         "(clang version 10.0.7 for Android NDK, GNU ld (binutils-2.27-bd24d23f) 2.27.0.20170315) "
         "#1 SMP PREEMPT Tue May 21 16:18:56 CST 2024")
old_banner = ('const char linux_banner[] =\n'
              '\t"Linux version " UTS_RELEASE " (" LINUX_COMPILE_BY "@"\n'
              '\tLINUX_COMPILE_HOST ") (" LINUX_COMPILER ") " UTS_VERSION "\\n";')
new_banner = ('const char linux_banner[] =\n'
              '\t"' + stock + '\\n";')
if s.count(old_banner) != 1:
    raise SystemExit("ERROR linux_banner block count=%d" % s.count(old_banner))
s = s.replace(old_banner, new_banner, 1)
old_proc = ('const char linux_proc_banner[] =\n'
            '\t"%s version %s"\n'
            '\t" (" LINUX_COMPILE_BY "@" LINUX_COMPILE_HOST ")"\n'
            '\t" (" LINUX_COMPILER ") %s\\n";')
new_proc = ('const char linux_proc_banner[] =\n'
            '\t"' + stock + '\\n";')
if s.count(old_proc) != 1:
    raise SystemExit("ERROR linux_proc_banner block count=%d" % s.count(old_proc))
s = s.replace(old_proc, new_proc, 1)
open(p, "w", encoding="utf-8").write(s)
print("kernel banner pinned to stock string")
PYEOF
grep -n "linux_banner\|linux_proc_banner" "$K/init/version.c" | tee -a "$LOG"

# --- MapleDetect: close the netlink neighbour boundary ------------------------
# This 4.19 kernel has no netlink_getneigh policy capability, so an app
# (or its app_zygote) can still dump the neighbour table over rtnetlink.
# MapleDetect scores that "network neighbour boundary leak" as a KernelSU trait.
# Third-party app UIDs may no longer issue RTM_GETNEIGH; isolated UIDs keep no
# netlink at all.  Ordinary link/address/route queries are untouched.
python3 - "$K/security/selinux/hooks.c" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
old = ("static int selinux_netlink_send(struct sock *sk, struct sk_buff *skb)\n"
       "{\n"
       "\treturn selinux_nlmsg_perm(sk, skb);\n"
       "}")
if s.count(old) != 1:
    raise SystemExit("ERROR selinux_netlink_send block count=%d" % s.count(old))
new = ("static int selinux_netlink_send(struct sock *sk, struct sk_buff *skb)\n"
       "{\n"
       "\t/* DBY-W09: no netlink_getneigh policy capability on 4.19; third-party\n"
       "\t * app UIDs may not dump the neighbour table, isolated UIDs keep no\n"
       "\t * netlink at all (MapleDetect netlink boundary trait). */\n"
       "\t{\n"
       "\t\tu32 uid = current_uid().val;\n"
       "\t\tstruct nlmsghdr *nlh = (struct nlmsghdr *)skb->data;\n"
       "\t\tif (uid >= 90000 && uid < 100000)\n"
       "\t\t\treturn -EACCES;\n"
       "\t\tif (uid >= 10000 && skb->len >= sizeof(*nlh) &&\n"
       "\t\t    nlh->nlmsg_type == 30 /* RTM_GETNEIGH */)\n"
       "\t\t\treturn -EACCES;\n"
       "\t}\n"
       "\n"
       "\treturn selinux_nlmsg_perm(sk, skb);\n"
       "}")
s = s.replace(old, new, 1)
open(p, "w", encoding="utf-8").write(s)
print("selinux_netlink_send: RTM_GETNEIGH denied for app uids")
PYEOF
grep -n "RTM_GETNEIGH\|selinux_netlink_send" "$K/security/selinux/hooks.c" | head -5 | tee -a "$LOG"

# --- SELinux oracle access: let app domains read selinuxfs query files --------
# Hunter's SELinux policy/context oracle items and LingQingDetector's
# getenforce currently get EACCES on /sys/fs/selinux/*; Hunter reports those
# items as "not evaluated" and LingQingDetector misreads the state as
# permissive.  Grant the read side only (no /access queries).
python3 - "$K/drivers/kernelsu/selinux/rules.c" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
old = ('\tksu_allow(db, "domain", KERNEL_SU_DOMAIN, "unix_stream_socket", "getattr");\n'
       '\n'
       '\treturn 0;\n'
       '}')
if s.count(old) != 1:
    raise SystemExit("ERROR ksu rules anchor count=%d" % s.count(old))
rules = ""
for dom in ("untrusted_app", "untrusted_app_29", "app_zygote", "isolated_app"):
    rules += ('\tksu_allow(db, "%s", "selinuxfs", "file", "read");\n'
              '\tksu_allow(db, "%s", "selinuxfs", "file", "getattr");\n'
              '\tksu_allow(db, "%s", "selinuxfs", "file", "open");\n'
              '\tksu_allow(db, "%s", "selinuxfs", "file", "map");\n'
              '\tksu_allow(db, "%s", "selinuxfs", "dir", "search");\n') % (dom, dom, dom, dom, dom)
new = ('\tksu_allow(db, "domain", KERNEL_SU_DOMAIN, "unix_stream_socket", "getattr");\n'
       '\n'
       '\t/* DBY-W09: allow app-side SELinux oracles to read selinuxfs */\n'
       + rules +
       '\n'
       '\treturn 0;\n'
       '}')
s = s.replace(old, new, 1)
open(p, "w", encoding="utf-8").write(s)
print("ksu rules: added selinuxfs read allow for app domains")
PYEOF
grep -n "selinuxfs" "$K/drivers/kernelsu/selinux/rules.c" | head -20 | tee -a "$LOG"

log "reject files"
find "$K" -name '*.rej' -print | tee -a "$LOG"
log "done"

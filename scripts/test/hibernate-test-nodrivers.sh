#!/bin/bash
# hibernate-test-nodrivers.sh - Surface Laptop Ultra hibernation test with the
# drivers that break on hibernate (NVIDIA GPU, mt7925e Wi-Fi) unloaded first.
#
# Run DETACHED, because it stops the desktop (which kills the terminal):
#   sudo systemd-run --unit=hibtest --collect <repo>/fix/hibernate-test-nodrivers.sh [dry|full]
#
#   dry  : only the pm_test "devices" dry run (no power-off), then restore desktop
#   full : dry run; if the kernel log is clean, a REAL hibernate (disk=shutdown);
#          after resume, restore drivers and desktop
#   core : pm_test=core dry run (freeze + freeze_noirq + CPUs off + syscore,
#          then thaw back; no image, no power-off); logs survive, then restore
#   real : skip the dry run, go straight to a REAL hibernate (tests whether the
#          dry run's thaw is what leaves xhci unable to freeze)
#
# Log: /var/log/hibtest.log (fsynced after every line) + "HIBTEST:" kmsg markers.
#       After a resume: /var/log/hibtest-dmesg-<time>.txt (full kernel log).
# v2 (needs kernel 7.0.14-1025.26+hib2 with the arm-smmu-v3 hibernation restore
# patch, and sdw_pad_drive with resume/restore re-apply):
#   - audio stays loaded (tests the pad re-apply)
#   - after resume: SMMU health gate; if the SMMUs did not come back, reboot
#     instead of loading nvidia (that hung the machine on the 16:28 test)
#   - watchdog: if the driver reload does not finish in 180 s, sync + reboot
set -u
MODE=${1:-dry}
LOG=/var/log/hibtest.log
log() { echo "$(date '+%F %T') $*" >>"$LOG"; echo "HIBTEST: $*" >/dev/kmsg 2>/dev/null; sync "$LOG"; }

PAD=/sys/kernel/debug/pinctrl/NVDA9221:00-pinctrl_paris/pinconf-pins
pads() { grep -E '^pin 6[67] ' "$PAD" 2>/dev/null | sed -E 's/.*\((GPIO6[67])\):.*drive strength \(([0-9]+ mA)\).*/\1=\2/' | tr '\n' ' '; }
force_reboot() {
  log "FORCED REBOOT: $*"
  echo 1 >/proc/sys/kernel/sysrq; sync; sleep 2
  echo s >/proc/sysrq-trigger; sleep 2; echo u >/proc/sysrq-trigger; sleep 1; echo b >/proc/sysrq-trigger
}

restore() {
  log "restore: pm_test=none, reload drivers, start desktop"
  echo none >/sys/power/pm_test 2>/dev/null
  # watchdog: a hung modprobe (D state) cannot be killed; reboot instead
  ( sleep 180; grep -q "restore done.*$RUNID" "$LOG" || force_reboot "watchdog: restore not done after 180 s" ) &
  modprobe mt7925e   >>"$LOG" 2>&1 || log "WARN modprobe mt7925e failed"
  modprobe nvidia_drm >>"$LOG" 2>&1 || log "WARN modprobe nvidia_drm failed"
  modprobe nvidia_uvm >>"$LOG" 2>&1
  systemctl start nvidia-persistenced >>"$LOG" 2>&1
  systemctl start display-manager >>"$LOG" 2>&1 || log "WARN display-manager start failed"
  systemctl start surface-ultra-brightness.service >>"$LOG" 2>&1 || log "WARN brightness start failed"
  log "after reload: nvidia errors: $(dmesg | sed -n '/HIBTEST: REAL hibernate/,$p' | grep -E 'FWSEC|RM cannot boot|GSP boot failed|Xid|badf' | head -5 | tr '\n' ';')"
  log "after reload: wifi: $(ip -br link 2>/dev/null | grep -E '^wl' | tr '\n' ' ') mt7925e errors: $(dmesg | sed -n '/HIBTEST: REAL hibernate/,$p' | grep -cE 'mt7925e.*(timeout|failed)')"
  log "restore done $RUNID"
}
trap restore EXIT

[[ $EUID -eq 0 ]] || { echo "run as root"; trap - EXIT; exit 1; }
[[ $MODE == dry || $MODE == full || $MODE == core || $MODE == real ]] || { echo "mode: dry|full|core|real"; trap - EXIT; exit 1; }
RUNID=run$$
log "===== start mode=$MODE kernel=$(uname -r) pkg=$(dpkg-query -W -f='${Version}' linux-image-$(uname -r) 2>/dev/null) $RUNID"
log "smmu hib patch: $(grep -c arm_smmu_pm_restore_noirq /proc/kallsyms) pads: $(pads) audio card: $(ls /sys/devices/platform/NVDA9100:00/mtk_sdw_mc/sound 2>/dev/null | tr '\n' ' ')"
grep -q '\[shutdown\]' /sys/power/disk || echo shutdown >/sys/power/disk
log "disk=$(cat /sys/power/disk) resume=$(cat /sys/power/resume) offset=$(cat /sys/power/resume_offset)"

# 1. stop everything that holds the GPU
# stop the brightness service cleanly first: killing it mid-call trips its
# safety latch (/var/lib/surface-ultra-fixes/brightness.disabled)
systemctl stop surface-ultra-brightness.service >>"$LOG" 2>&1
systemctl stop display-manager >>"$LOG" 2>&1
systemctl stop nvidia-persistenced >>"$LOG" 2>&1
for i in $(seq 1 30); do
  users=$(fuser /dev/nvidia* /dev/dri/* 2>/dev/null | tr -s ' ')
  [[ -z ${users// } ]] && break
  [[ $i -eq 20 ]] && { log "killing remaining GPU users:$users"; kill -9 $users 2>/dev/null; }
  sleep 1
done
log "GPU users after stop: '$(fuser /dev/nvidia* /dev/dri/* 2>/dev/null)'"

# 2. unload NVIDIA + Wi-Fi
if ! modprobe -r nvidia_drm nvidia_modeset nvidia_uvm nvidia >>"$LOG" 2>&1; then
  log "ABORT: could not unload nvidia: $(lsmod | grep ^nvidia | tr '\n' ';')"; exit 1
fi
modprobe -r mt7925e >>"$LOG" 2>&1 || log "WARN: mt7925e unload failed"
log "unloaded; remaining: $(lsmod | grep -E '^(nvidia|mt7925e) ' | awk '{print $1}' | tr '\n' ' ')"

# 3. dry run: devices freeze/thaw, no power-off
if [[ $MODE != real ]]; then
LVL=devices; [[ $MODE == core ]] && LVL=core
echo 1 >/sys/power/pm_print_times 2>/dev/null
echo 1 >/sys/power/pm_debug_messages 2>/dev/null
log "dry run: pm_test=$LVL"
echo $LVL >/sys/power/pm_test
touch /run/hibtest-dryrun-done   # xhci cannot freeze again until reboot
echo disk >/sys/power/state; rc=$?
echo none >/sys/power/pm_test
sleep 2
errs=$(dmesg | sed -n '/HIBTEST: dry run: pm_test=/,$p' | grep -E 'returns -|failed to (freeze|thaw|restore|suspend|resume)|error -[0-9]+|Xid|Call trace|WARNING:' | head -20)
log "dry run rc=$rc; errors: ${errs:-none}"
[[ -n $errs || $rc -ne 0 ]] && { log "dry run NOT clean - stopping before real hibernate"; exit 1; }
[[ $MODE == dry || $MODE == core ]] && { log "dry run clean; mode=$MODE so done"; exit 0; }
fi

# 4. real hibernate
# any pm_test dry run (devices or core) in this boot leaves the 4 NVDA8000 xhci
# controllers unable to freeze (xHCI sleep failed, -110) - seen in tests #1 and #5
if [[ -e /run/hibtest-dryrun-done ]]; then
  log "REFUSING real hibernate: a dry run already ran this boot (xhci freeze would fail). Reboot first."
  exit 1
fi
# debug: per-device PM callback timing + PM core messages; both live in kernel
# memory, so they are still on after the resume
echo 1 >/sys/power/pm_print_times 2>/dev/null
echo 1 >/sys/power/pm_debug_messages 2>/dev/null
T0=$(date +%Y%m%d-%H%M%S)
dmesg >/var/log/hibtest-dmesg-before-$T0.txt 2>&1
lsmod >/var/log/hibtest-lsmod-before-$T0.txt 2>&1; sync
log "debug: pm_print_times=$(cat /sys/power/pm_print_times) pm_debug_messages=$(cat /sys/power/pm_debug_messages) $(grep -o 'log_buf_len=[^ ]*' /proc/cmdline || echo log_buf_len=default) pstore=$(lsmod | grep -c efi_pstore) kdump=$(cat /sys/kernel/kexec_crash_loaded)"
# power-on must boot the hibernation kernel, or the image is never resumed
grub-reboot surface-hibernate && log "grub-reboot surface-hibernate set (next boot only)"
log "REAL hibernate now (disk=$(cat /sys/power/disk)) - machine should power off"
echo disk >/sys/power/state; rc=$?
T=$(date +%Y%m%d-%H%M%S)
dmesg >/var/log/hibtest-dmesg-$T.txt 2>&1; sync
log "back from hibernate rc=$rc (resumed or aborted - see kernel log); dmesg saved: /var/log/hibtest-dmesg-$T.txt"
# aborted (no image) -> drop the one-shot boot entry so the next reboot is normal
[[ $rc -ne 0 ]] && grub-editenv - unset next_entry && log "aborted: cleared grub next_entry"
log "smmu: $(dmesg | sed -n '/HIBTEST: REAL hibernate/,$p' | grep -E 'hib restore-(before|after)|reset failed' | sed -E 's/.*(arm-smmu-v3\.[0-9]).*hib (restore-[a-z]+): CR0=([^ ]+).*/\1 \2 CR0=\3/' | tr '\n' ';')"
log "pads after resume: $(pads)  soundwire attach msgs: $(dmesg | sed -n '/HIBTEST: REAL hibernate/,$p' | grep -c 'slave attached')"
bad=$(dmesg | sed -n '/HIBTEST: REAL hibernate/,$p' | grep -cE 'CMD_SYNC timeout|hib restore: reset failed')
resumed=$(dmesg | sed -n '/HIBTEST: REAL hibernate/,$p' | grep -c 'hib restore-after')
log "slowest PM callbacks: $(dmesg | sed -n '/HIBTEST: REAL hibernate/,$p' | grep -E 'returned -?[0-9]+ after [0-9]+ usecs' | sed -E 's/^\[[^]]*\] *([^ ]+ [^ ]+): ([^ ]+) returned (-?[0-9]+) after ([0-9]+) usecs.*/\4 \1 \2 rc=\3/' | sort -rn | head -6 | tr '\n' ';')"
log "pm errors: $(dmesg | sed -n '/HIBTEST: REAL hibernate/,$p' | grep -E 'PM: .*(error|failed|returns -)|Call trace|BUG:|WARNING:' | head -8 | cut -c1-160 | tr '\n' ';')"
log "smmu health: restore-after lines=$resumed bad=$bad"
if [[ $resumed -gt 0 && $bad -gt 0 ]]; then
  trap - EXIT
  force_reboot "SMMU not healthy after resume - not loading nvidia"
  exit 1
fi
log "freeze errors: $(dmesg | sed -n '/HIBTEST: REAL hibernate/,$p' | grep -E 'returns -|failed to|sleep failed' | head -10 | tr '\n' ';')"
exit 0

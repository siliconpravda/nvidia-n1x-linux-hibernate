#!/bin/bash
# surface-hibernate - production hibernate for the Surface Laptop Ultra (N1X / GB20B), iteration 97.
# Installed as /usr/local/sbin/surface-hibernate and run as ExecStart of systemd-hibernate.service
# (drop-in /etc/systemd/system/systemd-hibernate.service.d/surface-hibernate.conf).
# It is fix/hibernate-test-session.sh (`wifi-unload none reboot keep`) without the diagnostics;
# the ORDER of the steps is the tested one, do not reorder without a test.
#
# How it works: the image is written to swap, the machine RESTARTS (disk mode "reboot": the firmware
# must re-initialise the SoC/GPU), grub boots the same kernel, the image is restored, nvidia.ko cold-boots
# a fresh GSP-RM and replays the recorded RPCs (surface_hib_mode=1, surface_hib_bootmode=4).
#
# Log: /var/log/surface-hibernate.log
set -u
PATH=/usr/sbin:/usr/bin:/sbin:/bin
LIB=/usr/local/lib/surface-hibernate
LOG=/var/log/surface-hibernate.log
NVP=/sys/module/nvidia/parameters
DISKMODE=${SURFACE_HIBERNATE_DISK:-shutdown}
log() { echo "$(date '+%F %T') $*" >>"$LOG"; echo "surface-hibernate: $*" >/dev/kmsg 2>/dev/null; }
hooks() {
  for h in /usr/lib/systemd/system-sleep/* /etc/systemd/system-sleep/*; do
    [[ -x $h ]] || continue
    SYSTEMD_SLEEP_ACTION=hibernate timeout 60 "$h" "$1" hibernate >>"$LOG" 2>&1 || log "hook $h $1 rc=$?"
  done
}
[[ $EUID -eq 0 ]] || { echo "run as root"; exit 1; }
log "===== start disk=$DISKMODE kernel=$(uname -r)"

# --- checks: refuse instead of losing the session ---
notify() {  # tell the logged-in user(s) why nothing happened (lid close gives no other feedback)
  local b u
  for b in /run/user/*/bus; do
    [[ -S $b ]] || continue; u=$(stat -c %U "$b")
    timeout 5 runuser -u "$u" -- env DBUS_SESSION_BUS_ADDRESS=unix:path=$b notify-send -u critical -i dialog-error "Hibernate refused" "$*" >/dev/null 2>&1
  done
}
fail() { log "REFUSING: $*"; notify "$*"; exit 1; }
[[ -e /proc/driver/nvidia/version ]] || fail "nvidia driver not loaded"   # no /proc/driver/nvidia/suspend here: the driver uses kernel PM notifiers, nvidia-sleep.sh is a no-op
[[ -e $NVP/surface_hib_bootmode && -e $NVP/surface_hib_replayskip ]] || fail "nvidia.ko has no surface_hib support"
[[ $(tr ',' '\n' <$NVP/surface_hib_replayskip | grep -c .) -ge 15 ]] || fail "surface_hib_replayskip list missing (/etc/modprobe.d/surface-hib.conf)"
[[ $(grep -c arm_smmu_pm_restore_noirq /proc/kallsyms) -ge 1 ]] || fail "not the surface-hibernate kernel"
grep -q 'resume=' /proc/cmdline || fail "no resume= on the kernel command line"
[[ -e /run/hibtest-dryrun-done ]] && fail "a pm_test dry run ran in this boot; reboot first"
# iter101: the resume replays the RM RPCs recorded since boot; if the record overflowed (prod 2026-12-07:
# 192 MiB full after ~20 h, nvkms Oops + frozen desktop after resume) the GPU state cannot come back
[[ $(cat $NVP/surface_hib_rpcrec 2>/dev/null) == 1 ]] || fail "nvidia RPC recorder is off (surface_hib_rpcrec)"
if [[ -e $NVP/surface_hib_rec_broken ]]; then
  [[ $(cat $NVP/surface_hib_rec_broken) == 0 ]] || fail "GPU RPC record overflowed in this boot ($(cat $NVP/surface_hib_rec_kb) KiB): save your work and reboot, then hibernate works again"
  log "rpc record: $(cat $NVP/surface_hib_rec_kb) KiB, $(cat $NVP/surface_hib_rec_live) records"
elif journalctl -k -b 0 --no-pager 2>/dev/null | grep -q 'rpcrec: .*recording stopped'; then
  fail "GPU RPC record overflowed in this boot: save your work and reboot, then hibernate works again"
fi
[[ -f $LIB/hibsig.ko ]] || fail "$LIB/hibsig.ko missing"
case $DISKMODE in shutdown|reboot) ;; *) fail "unknown disk mode $DISKMODE" ;; esac
# audible status (user 2026-12-05): one long beep = starting; three short = preparation done, power-off follows
$LIB/surface-hib-beep.sh long 2>/dev/null

MODE_OLD=$(cat $NVP/surface_hib_mode); BOOTMODE_OLD=$(cat $NVP/surface_hib_bootmode)
echo 1 >$NVP/surface_hib_mode; echo 4 >$NVP/surface_hib_bootmode
echo $DISKMODE >/sys/power/disk
WIFI=0; lsmod | grep -q '^mt7925e ' && { WIFI=1; modprobe -r mt7925e >>"$LOG" 2>&1 || log "WARN mt7925e unload failed"; }
grub-reboot surface-hibernate
hooks pre
# fbcon must not draw on the suspended GPU (CPU stall): unbind it for the cycle
FBCON=$(grep -l 'frame buffer' /sys/class/vtconsole/vtcon*/name 2>/dev/null | head -1); FBCON=${FBCON%/name}
[[ -n $FBCON ]] && echo 0 >"$FBCON/bind"
if ! timeout 120 /usr/bin/nvidia-sleep.sh hibernate >>"$LOG" 2>&1; then
  log "ABORT: nvidia-sleep.sh hibernate failed"
  /usr/bin/nvidia-sleep.sh resume; hooks post; [[ -n $FBCON ]] && echo 1 >"$FBCON/bind"
  grub-editenv - unset next_entry; [[ $WIFI == 1 ]] && modprobe mt7925e
  echo "$MODE_OLD" >$NVP/surface_hib_mode; echo "$BOOTMODE_OLD" >$NVP/surface_hib_bootmode
  exit 1
fi
PRINTK_OLD=$(tr '\t' ' ' </proc/sys/kernel/printk); CS_OLD=$(cat /sys/module/printk/parameters/console_suspend)
echo 1 >/proc/sys/kernel/printk; echo Y >/sys/module/printk/parameters/console_suspend
# hardware watchdog: a wedge during entry / image write / restore resets the board instead of hanging
[[ -x $LIB/hib-wdt.py ]] && $LIB/hib-wdt.py arm 420 >/dev/null 2>&1
# the crashkernel region is not in the image: no kdump and no panic on oops across the cycle
POO=$(cat /proc/sys/kernel/panic_on_oops); KDL=$(cat /sys/kernel/kexec_crash_loaded)
kexec -p -u >/dev/null 2>&1; echo 0 >/proc/sys/kernel/panic_on_oops
# the firmware's FACS hardware signature changes between boots: write the image without it
SIGA=$(awk '$3=="swsusp_hardware_signature"{print $1}' /proc/kallsyms); SIGV=$(xxd -s 8 -l 4 -e /sys/firmware/acpi/tables/FACS | awk '{print $2}')
insmod $LIB/hibsig.ko addr=0x$SIGA expect=0x$SIGV 2>/dev/null
log "hibsig: $(dmesg | grep 'hibsig:' | tail -1)"
$LIB/surface-hib-beep.sh short3 2>/dev/null   # last moment with sound: the speaker amp goes away with SoundWire
# SoundWire master storms after a restore: unbind it for the cycle
SDW=0; [[ -e /sys/bus/platform/drivers/mtk-soundwire/NVDA9100:00 ]] && { SDW=1; echo NVDA9100:00 | timeout 20 tee /sys/bus/platform/drivers/mtk-soundwire/unbind >/dev/null 2>&1; }
log "hibernate now"; sync; sleep 1

bash -c "echo disk >/sys/power/state"; rc=$?

echo "$POO" >/proc/sys/kernel/panic_on_oops
[ "$KDL" = 1 ] && ( kdump-config load >/dev/null 2>&1 & )
[[ -x $LIB/hib-wdt.py ]] && $LIB/hib-wdt.py disarm >/dev/null 2>&1
echo shutdown >/sys/power/disk
echo "$PRINTK_OLD" >/proc/sys/kernel/printk; echo "$CS_OLD" >/sys/module/printk/parameters/console_suspend
log "back from hibernate rc=$rc"
# the system clock does not count the time spent powered off (RTC is not usable here) and chronyd only slews:
# step it once the network is back (own transient unit, so the script does not wait for it)
systemd-run --quiet --no-block --collect --unit=surface-hib-clock sh -c 'sleep 8; timeout 120 chronyc waitsync 40 0 0 3 >/dev/null 2>&1; chronyc makestep' >/dev/null 2>&1
[[ $rc -ne 0 ]] && grub-editenv - unset next_entry
hooks post        # nvidia post hook = nvidia-sleep.sh resume; EC wake
[[ -n $FBCON ]] && echo 1 >"$FBCON/bind"
[[ $WIFI == 1 ]] && { timeout 60 modprobe mt7925e >>"$LOG" 2>&1 || log "WARN modprobe mt7925e failed"; }
echo "$MODE_OLD" >$NVP/surface_hib_mode; echo "$BOOTMODE_OLD" >$NVP/surface_hib_bootmode
if [[ $SDW == 1 && ! -e /sys/bus/platform/drivers/mtk-soundwire/NVDA9100:00 ]]; then
  echo NVDA9100:00 | timeout 30 tee /sys/bus/platform/drivers/mtk-soundwire/bind >/dev/null 2>&1
fi
# restart wireplumber for each logged-in user after every resume:
# - after a soundwire rebind it stays on "Dummy Output"
# - its in-process libcamera stops delivering camera frames after a hibernate (stream shows active, driver idle)
( sleep 10
  for d in /run/user/*; do u=$(stat -c %U "$d"); [[ $u == root ]] && continue
    sudo -u "$u" XDG_RUNTIME_DIR="$d" systemctl --user try-restart wireplumber >/dev/null 2>&1 \
      && echo "$(date '+%F %T') wireplumber restarted for $u" >>"$LOG"
  done ) &
# touchscreen (MSHW0735): if its driver is not bound (e.g. it gave up on a frozen chip before the
# power-off), probe it again now that the chip has been power-cycled
if [[ ! -e /sys/bus/i2c/drivers/i2c_hid_acpi/i2c-MSHW0735:00 ]]; then
  echo i2c-MSHW0735:00 > /sys/bus/i2c/drivers/i2c_hid_acpi/bind 2>/dev/null
  log "touchscreen rebind: $([[ -e /sys/bus/i2c/drivers/i2c_hid_acpi/i2c-MSHW0735:00 ]] && echo ok || echo failed)"
fi
log "done rc=$rc; gpu: $(timeout -s KILL 60 nvidia-smi -L 2>&1 | head -1); wifi: $(ip -br link | awk '/^wl/{print $1,$2}')"
wait
exit $rc

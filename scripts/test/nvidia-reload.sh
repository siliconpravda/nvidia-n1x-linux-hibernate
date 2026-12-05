#!/bin/bash
# Reload the nvidia modules without a reboot: stop gdm -> rmmod -> modprobe -> start gdm.
# Ends the GNOME session (gdm autologin starts a new one, which starts the autoloop again).
# Run detached: sudo systemd-run --unit=nvreloadN --collect --on-active=15 <repo>/fix/nvidia-reload.sh
# If anything fails or hangs, it reboots (same result as the old way).
LOG=/var/log/nvreload.log
K=$(uname -r)
log() { echo "$(date '+%F %T') $*" >>"$LOG"; }
force_reboot() {
  log "FORCED REBOOT: $*"; sync
  systemctl reboot; sleep 60
  echo 1 >/proc/sys/kernel/sysrq; echo s >/proc/sysrq-trigger; sleep 2; echo u >/proc/sysrq-trigger; sleep 1; echo b >/proc/sysrq-trigger
}
[[ $EUID -eq 0 ]] || { echo "run as root"; exit 1; }
RUNID=rl$$
log "===== start $RUNID kernel=$K want=$(sha256sum /lib/modules/$K/updates/dkms/nvidia.ko | cut -c1-16) gnome-shell=$(pgrep -x gnome-shell | head -1)"
sync
( sleep 240; grep -q "done $RUNID" "$LOG" || force_reboot "watchdog: reload not done after 240 s" ) &
systemctl stop surface-ultra-brightness.service >>"$LOG" 2>&1
systemctl stop display-manager >>"$LOG" 2>&1
systemctl stop nvidia-persistenced >>"$LOG" 2>&1
for i in $(seq 1 30); do
  users=$(fuser /dev/nvidia* /dev/dri/* 2>/dev/null | tr -s ' ')
  [[ -z ${users// } ]] && break
  [[ $i -eq 20 ]] && { log "killing remaining GPU users:$users"; kill -9 $users 2>/dev/null; }
  sleep 1
done
if ! modprobe -r nvidia_drm nvidia_modeset nvidia_uvm nvidia >>"$LOG" 2>&1; then
  log "could not unload nvidia: $(lsmod | grep ^nvidia | tr '\n' ';')"
  force_reboot "unload failed"; exit 1
fi
log "unloaded; remaining: $(lsmod | grep -c '^nvidia')"
sleep 2
modprobe nvidia_drm >>"$LOG" 2>&1 || log "WARN modprobe nvidia_drm failed"
modprobe nvidia_uvm >>"$LOG" 2>&1
smi=$(timeout 60 nvidia-smi -L 2>&1 | head -1)
errs=$(dmesg | tail -n 400 | grep -E 'FWSEC|RM cannot boot|GSP boot failed|Xid|badf' | head -3 | tr '\n' ';')
log "loaded: smi='$smi' params: $(grep -H . /sys/module/nvidia/parameters/surface_hib_* 2>/dev/null | sed 's#.*/##' | tr '\n' ' ') errors: $errs"
if [[ $smi != GPU* || -n $errs ]]; then force_reboot "nvidia not healthy after reload"; exit 1; fi
systemctl start nvidia-persistenced >>"$LOG" 2>&1
systemctl start display-manager >>"$LOG" 2>&1 || log "WARN display-manager start failed"
systemctl start surface-ultra-brightness.service >>"$LOG" 2>&1 || log "WARN brightness start failed"
log "done $RUNID RESULT=RELOADED"
sync

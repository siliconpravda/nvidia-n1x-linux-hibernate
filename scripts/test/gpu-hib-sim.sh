#!/bin/bash
# Live simulation of the GPU side of a real hibernate (no system hibernate, no power button):
#   nvidia-sleep.sh hibernate (RM saves GPU state, same as the session test)
#   -> optional GPU power cut via ACPI D3cold (gpucut.ko) = what a real power-off does to the GPU
#   -> nvidia-sleep.sh resume (RM resume path that fails after a real hibernate)
# Usage: gpu-hib-sim.sh "MODE:CUTMS [MODE:CUTMS ...]"   e.g. "0:0 0:2000"
#   MODE = nvidia surface_hib_mode (0 vendor SR, 1 standby path), CUTMS = power-off ms (0 = no cut)
# Steps run in order; stops at the first failure. On failure: logs, then reboots (watchdog backs the reboot).
LOG=/var/log/gpusim.log
STEPS=${1:-"0:0 0:2000"}
REBOOT_ON_FAIL=${REBOOT_ON_FAIL:-1}
log() { echo "$(date '+%F %T') $*" >>"$LOG"; sync -f "$LOG" 2>/dev/null; }
WDT=<repo>/fix/hib-wdt.py
FBCON=$(grep -l 'frame buffer' /sys/class/vtconsole/vtcon*/name 2>/dev/null | head -1); FBCON=${FBCON%/name}
fbcon_bind() { [[ -n $FBCON ]] && echo "$1" >"$FBCON/bind"; }
smi() { timeout 30 nvidia-smi -L 2>&1 | head -1; }
kmark() { echo "gpusim: $*" >/dev/kmsg; }

log "===== start steps='$STEPS' kernel=$(uname -r) nvidia=$(modinfo -F version nvidia) param=$(cat /sys/module/nvidia/parameters/surface_hib_mode 2>&1)"
modprobe gpucut || { log "ABORT: gpucut not loadable"; exit 1; }
log "watchdog: $($WDT arm 900 2>&1 | tr '\n' ' ')"
loginctl lock-sessions; sleep 2
GS=$(pgrep -x gnome-shell | head -1)
log "before: gnome-shell=$GS smi='$(smi)'"

fail=0
for st in $STEPS; do
  mode=${st%%:*}; cut=${st##*:}
  echo "$mode" >/sys/module/nvidia/parameters/surface_hib_mode
  log "--- step mode=$mode cut=${cut}ms"
  kmark "step mode=$mode cut=$cut begin"
  fbcon_bind 0
  if ! timeout 120 /usr/bin/nvidia-sleep.sh hibernate >>"$LOG" 2>&1; then
    log "FAIL: nvidia-sleep.sh hibernate rc!=0"; fail=1
  else
    log "GPU suspended (procfs hibernate)"
    if [[ $cut != 0 ]]; then
      kmark "power cut $cut ms"
      echo "$cut" >/sys/module/gpucut/parameters/cut 2>>"$LOG"; log "gpucut rc=$? : $(dmesg | grep gpucut | tail -3 | tr '\n' '|')"
    else
      sleep 5
    fi
    kmark "resume"
    t0=$(date +%s)
    timeout 300 /usr/bin/nvidia-sleep.sh resume >>"$LOG" 2>&1; rc=$?
    log "nvidia-sleep.sh resume rc=$rc after $(( $(date +%s)-t0 )) s"
  fi
  fbcon_bind 1
  sleep 3
  S=$(smi); ERRS=$(dmesg | sed -n '/gpusim: step mode='"$mode"' cut='"$cut"' begin/,$p' | grep -iE 'Xid|lockdown|GSP.*(fail|error|timeout)|NVRM:.*(fail|error)' | head -8 | tr '\n' '|')
  log "after: smi='$S' gnome-shell=$(pgrep -x gnome-shell | head -1)"
  log "surface-hib lines: $(dmesg | grep -E 'surface-hib|gpucut' | tail -6 | tr '\n' '|')"
  log "errors: $ERRS"
  if [[ $S == GPU\ 0* && -z $ERRS ]]; then log "STEP PASS mode=$mode cut=$cut"; else log "STEP FAIL mode=$mode cut=$cut"; fail=1; fi
  dmesg >/var/log/gpusim-dmesg-$mode-$cut.txt; sync
  [[ $fail == 1 ]] && break
done

if [[ $fail == 0 ]]; then
  log "RESULT=PASS (all steps)"; $WDT disarm >/dev/null 2>&1
else
  log "RESULT=FAIL"
  if [[ $REBOOT_ON_FAIL == 1 ]]; then
    log "rebooting (GPU is likely dead); watchdog armed 240 s as backup"; $WDT arm 240 >/dev/null 2>&1; sync
    grub-reboot surface-hibernate 2>/dev/null; systemctl reboot
  fi
fi

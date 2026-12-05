#!/bin/bash
# Live test of the nvidia RM hibernate path (no system hibernate, no power button):
#   nvidia-sleep.sh hibernate (procfs: modeset/UVM/channels only; on zero-FB N1X the RM is NOT touched here)
#   -> echo HOLD > /sys/module/nvidia/parameters/surface_hib_cycle
#      = nv_pmops_freeze (RM HIBERNATE) + nv_pmops_restore (RM RESUME), the path a real hibernate runs
#   -> nvidia-sleep.sh resume
# Usage: gpu-rm-cycle.sh "MODE:HOLDS[:FLR[:FBSR[:CARVE[:WIPE[:BOOT]]]]] ..."   e.g. "0:5:0:1:0 0:5:0:1:1:1"
#   BOOT  = surface_hib_bootmode (iter27; default 0 = SR_RESUME; 1 = resume the GSP as SR_WITH_WPR_IN_SYSMEM;
#           2 = SR_RESUME, on failure retry as WPR-in-sysmem: the step passes if the GPU is back, "lockdown" lines are expected)
#   MODE  = nvidia surface_hib_mode (0 vendor SR, 1 standby path), HOLDS = seconds between suspend and resume
#   FLR   = surface_hib_flr (default 0; 1 = PCI FLR before the RM resume: kills this iGPU, keep 0)
#   FBSR  = surface_hib_fbsr (default 1: send FBSR_INIT with the SR meta address on the hibernate path; 0 vendor; 2 send, ignore error)
#   CARVE = surface_hib_carve (default 1: save/restore the display carveouts RM reports; 0 off; 2 all IOMMU direct regions)
#   WIPE  = 0 keep, 1 zero the saved carveout pages during the hold (simulated power loss), 2 also write junk into empty pages
# (gpucut/ACPI D3cold was dropped: IGPU _PR0 TDPR is the panel/touch rail, not GPU power.)
# Steps run in order; stops at the first failure. On failure: logs, then reboots (watchdog backs the reboot).
LOG=/var/log/gpucycle.log
STEPS=${1:-"1:5 0:5"}
REBOOT_ON_FAIL=${REBOOT_ON_FAIL:-1}
log() { echo "$(date '+%F %T') $*" >>"$LOG"; sync -f "$LOG" 2>/dev/null; }
WDT=<repo>/fix/hib-wdt.py
FBCON=$(grep -l 'frame buffer' /sys/class/vtconsole/vtcon*/name 2>/dev/null | head -1); FBCON=${FBCON%/name}
fbcon_bind() { [[ -n $FBCON ]] && echo "$1" >"$FBCON/bind"; }
smi() { timeout 30 nvidia-smi -L 2>&1 | head -1; }
kmark() { echo "gpusim: $*" >/dev/kmsg; }

log "===== start steps='$STEPS' kernel=$(uname -r) nvidia=$(modinfo -F version nvidia) param=$(cat /sys/module/nvidia/parameters/surface_hib_mode 2>&1)"
[[ -e /sys/module/nvidia/parameters/surface_hib_cycle ]] || { log "ABORT: nvidia has no surface_hib_cycle"; exit 1; }
log "watchdog: $($WDT arm 300 2>&1 | tr '\n' ' ')"
# iter30: fast bail-out. A failed GSP boot leaves the cycle write stuck in RM timeouts for minutes (black screen).
# This watcher reboots within seconds of the first fatal line; the hw watchdog (300 s) backs it up.
fastfail() {
  while sleep 2; do
    L=$(dmesg | grep -E 'GSP boot failed|Timeout waiting for lockdown release|kgspWaitForRmResumeDone|Xid \(PCI[^)]*\): (119|154)|GPU lost from the bus' | tail -1)
    [[ -z $L ]] && continue
    [[ -e /run/gpucycle-nofastfail ]] && continue
    log "FASTFAIL: $L"; <repo>/fix/hib-beep.sh reboot; sleep 6   # 3 beeps / 10 s = reboot is coming by itself
    dmesg | sed -n '/gpusim: step/,$p' | grep -E 'surface-hib|FWSEC|COT Polling|Devinit Boot|FRTS Completion' | sed 's/^/    /' >>"$LOG"
    dmesg | grep -v "Modules linked in\|logfind:" | tail -6000 >/var/log/gpucycle-dmesg-fastfail.txt
    # iter33: GSP firmware log buffers ~8 s after the failure and 5 s later (how far did the GSP boot get?)
    log "$(bash <repo>/fix/gsplog-dump.sh fail-a 2>&1)"; sleep 5
    log "$(bash <repo>/fix/gsplog-dump.sh fail-b 2>&1)"
    log "RESULT=FAIL (fastfail) rebooting now"; sync
    $WDT arm 60 >/dev/null 2>&1; grub-reboot surface-hibernate 2>/dev/null
    systemctl reboot; sleep 20; echo b >/proc/sysrq-trigger
  done
}
[[ ${FASTFAIL:-1} == 1 ]] && { fastfail & FFPID=$!; }
: # no session lock (user request 2026-12-04 iter43)
<repo>/fix/hib-beep.sh running   # 1 beep / 10 s = test running, screen may be black
GS=$(pgrep -x gnome-shell | head -1)
log "before: gnome-shell=$GS smi='$(smi)'"

fail=0
for st in $STEPS; do
  IFS=: read -r mode cut flr fbsr carve wipe boot <<<"$st"; flr=${flr:-0}; fbsr=${fbsr:-1}; carve=${carve:-1}; wipe=${wipe:-0}; boot=${boot:-0}
  P=/sys/module/nvidia/parameters
  echo "$mode" >$P/surface_hib_mode
  setp() {  # name value default: write the param; a missing param is fatal only for a non-default value
    if [[ -e $P/$1 ]]; then echo "$2" >$P/$1; elif [[ $2 != "$3" ]]; then log "ABORT: nvidia has no $1"; return 1; fi
  }
  setp surface_hib_flr "$flr" 0 && setp surface_hib_fbsr "$fbsr" x && setp surface_hib_carve "$carve" x && setp surface_hib_bootmode "$boot" 0 || { fail=1; break; }
  step=$((${step:-0}+1)); tag="$step-m$mode-h$cut-f$flr-b$fbsr-c$carve-w$wipe-r$boot"
  if [[ $boot == 2 ]]; then touch /run/gpucycle-nofastfail; else rm -f /run/gpucycle-nofastfail; fi
  log "--- step $step mode=$mode hold=${cut}s flr=$flr fbsr=$fbsr carve=$carve wipe=$wipe bootmode=$boot"
  kmark "step $step mode=$mode cut=$cut begin"
  fbcon_bind 0
  if ! timeout 120 /usr/bin/nvidia-sleep.sh hibernate >>"$LOG" 2>&1; then
    log "FAIL: nvidia-sleep.sh hibernate rc!=0"; fail=1
  else
    log "GPU suspended (procfs hibernate)"
    # iter25: let the compositor finish its VT-switch cleanup while the RM is still up. Without this its
    # buffer frees (nvidia-drm -> nvkms -> RM) land in the suspended RM: rs_client auto-unmap asserts and a
    # 30-60 s stall in the sysmem scrubber ("ceutilsMemset: Cannot get putIndex") that holds the RM lock.
    # A real hibernate has no such race: user space is frozen before the RM suspend runs.
    sleep 8
    log "$(bash <repo>/fix/gsplog-dump.sh pre-$tag 2>&1)"
    kmark "rm cycle hold=$cut"
    # iter33: snapshot the GSP logs while the GSP is unloaded (the cycle write below blocks for the hold)
    ( for i in $(seq 80); do dmesg | grep -q "cycle suspend(HIBERNATE) status" && break; sleep 0.5; done; sleep 1; log "$(bash <repo>/fix/gsplog-dump.sh unload-$tag 2>&1)" ) &
    t1=$(date +%s)
    timeout 400 sh -c "echo $cut:$wipe > /sys/module/nvidia/parameters/surface_hib_cycle" 2>>"$LOG"; crc=$?
    log "rm cycle rc=$crc after $(( $(date +%s)-t1 )) s"
    log "$(bash <repo>/fix/gsplog-dump.sh post-$tag 2>&1)"
    dmesg | grep -v "_intrServiceStall\|Modules linked in" | tail -3000 >/var/log/gpucycle-early-$tag.txt; sync
    [[ $crc != 0 ]] && fail=1
    kmark "resume"
    t0=$(date +%s)
    timeout 300 /usr/bin/nvidia-sleep.sh resume >>"$LOG" 2>&1; rc=$?
    log "nvidia-sleep.sh resume rc=$rc after $(( $(date +%s)-t0 )) s"
  fi
  fbcon_bind 1
  sleep 3
  # our own debug lines (surface-hib and the SEC2 register dump they trigger) contain "error"/"Failing": not errors.
  # ERRS = the GPU did not come back; WARNS = other NVRM complaints (logged, do not fail the step).
  S=$(smi); STEPLOG=$(dmesg | grep -v _intrServiceStall | sed -n "/gpusim: step $step mode=$mode cut=$cut begin/,\$p" | grep -vE 'surface-hib|ksec2DumpDebugState')
  ERRS=$(grep -iE 'Xid|lockdown|GSP.*(fail|error|timeout)|RM cannot boot|GPU lost|fallen off|nvidia-modeset: ERROR' <<<"$STEPLOG" | head -8 | tr '\n' '|')
  WARNS=$(grep -iE 'NVRM:.*(fail|error|cannot)' <<<"$STEPLOG" | grep -viE 'Xid|lockdown|GSP.*(fail|error|timeout)' | head -6 | cut -c1-200 | tr '\n' '|')
  [[ -n $WARNS ]] && log "warnings (not fatal): $WARNS"
  log "after: smi='$S' gnome-shell=$(pgrep -x gnome-shell | head -1)"
  # every surface-hib line of this step (FBSR_INIT status, SR meta/buffer, carveout save/restore, GSP state)
  dmesg | sed -n "/gpusim: step $step mode=$mode cut=$cut begin/,\$p" | grep -E 'surface-hib|FWSEC|COT Polling|Devinit Boot|FRTS Completion' | sed 's/^/    /' >>"$LOG"
  log "errors: $ERRS"
  if [[ $boot == 2 && -n $ERRS ]] && grep -q 'surface-hib: fallback bootstrap status=0x0' <<<"$(dmesg | sed -n "/gpusim: step $step mode=$mode cut=$cut begin/,\$p")" && ! grep -qiE 'Xid' <<<"$ERRS"; then
    log "bootmode=2: SR_RESUME failed, fallback boot OK -> errors above are expected"; ERRS=""
  fi
  BADCARVE=$(dmesg | sed -n "/gpusim: step $step mode=$mode cut=$cut begin/,\$p" | grep -E 'carveout (restore|verify-after-restore):' | grep -vE 'mismatch=0 errors=0' | head -2 | tr '\n' '|')
  [[ -n $BADCARVE ]] && log "carveout restore not clean: $BADCARVE"
  if [[ $fail == 0 && $S == GPU\ 0* && -z $ERRS && -z $BADCARVE ]]; then log "STEP PASS $tag"; else log "STEP FAIL $tag"; fail=1; fi
  dmesg | grep -v "Modules linked in" | head -c 20000000 >/var/log/gpucycle-dmesg-$tag.txt; sync
  [[ $fail == 1 ]] && break
done

if [[ $fail == 0 ]]; then
  [[ -n $FFPID ]] && kill $FFPID 2>/dev/null
  <repo>/fix/hib-beep.sh stop; <repo>/fix/hib-beep.sh once 2
  log "RESULT=PASS (all steps)"; $WDT disarm >/dev/null 2>&1
else
  log "RESULT=FAIL"
  if [[ $REBOOT_ON_FAIL == 1 ]]; then
    <repo>/fix/hib-beep.sh reboot
    log "rebooting (GPU is likely dead); watchdog armed 240 s as backup"; $WDT arm 240 >/dev/null 2>&1; sync
    grub-reboot surface-hibernate 2>/dev/null; systemctl reboot
  fi
fi

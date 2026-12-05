#!/bin/bash
# hibernate-test-session.sh - FULL-SESSION hibernate test: the desktop (gdm,
# gnome-shell) and the NVIDIA driver stay loaded; NVIDIA saves VRAM through its
# own hibernate path (PreserveVideoMemoryAllocations=1, /proc/driver/nvidia/suspend).
# Does the same thing as systemd-hibernate (sleep hooks + nvidia-sleep.sh) but
# writes /sys/power/state directly, because logind says CanHibernate=no.
#
#   sudo systemd-run --unit=hibsess<N> --collect --on-active=30 \
#        <repo>/fix/hibernate-test-session.sh [wifi-unload|wifi-keep] [none|test_resume|<pm_test>] [shutdown|reboot]
#
# 3rd arg (iter25) = /sys/power/disk mode for a real hibernate:
#   shutdown = power off after the image is written (somebody must press the power button; rtc-efi has no wake alarm)
#   reboot   = restart instead: firmware re-initialises the SoC/GPU, grub boots the same kernel, the image is
#              restored -> a full hibernate cycle with nobody at the machine. Needs nvidia.ko with
#              surface_hib_frozen (nv_pci_shutdown skips the suspended GPU; the hib4 kernel skip only covers power-off).
#
# Log: /var/log/hibtest.log; result line: "session done <runid> RESULT=PASS|FAIL ..."
set -u
WIFI=${1:-wifi-unload}
PMTEST=${2:-none}   # none = real hibernate; test_resume = write image + restore same boot; freezer|devices|platform|processors|core = pm_test dry run
DISKMODE=${3:-shutdown}   # shutdown | reboot (see header)
XHCIMODE=${4:-unbind}     # iter94: unbind = old way (USB dead after resume); keep = xhci stays bound (needs xhci-plat-hcd.ko with fix/0031: freeze without D3)
LOG=/var/log/hibtest.log
log() { echo "$(date '+%F %T') $*" >>"$LOG"; echo "HIBTEST: $*" >/dev/kmsg 2>/dev/null; sync "$LOG"; }
force_reboot() {
  <repo>/fix/hib-beep.sh reboot 2>/dev/null   # 3 beeps / 10 s = reboot is coming by itself
  log "FORCED REBOOT: $*"
  echo 1 >/proc/sys/kernel/sysrq; sync; sleep 12   # iter31: long enough to hear the reboot beeps twice
  echo s >/proc/sysrq-trigger; sleep 2; echo u >/proc/sysrq-trigger; sleep 1; echo b >/proc/sysrq-trigger
}
hooks() {  # run systemd sleep hooks like systemd-sleep does (nvidia's pre is handled separately)
  for h in /usr/lib/systemd/system-sleep/*; do
    [[ -x $h ]] || continue
    SYSTEMD_SLEEP_ACTION=hibernate timeout 60 "$h" "$1" hibernate >>"$LOG" 2>&1 || log "hook $h $1 rc=$?"
  done
}
since() { dmesg | sed -n "/HIBTEST: SESSION hibernate now $RUNID/,\$p"; }
XHCI="NVDA8000:00 NVDA8000:01 NVDA8000:02 NVDA8000:04"   # USB4 xHCIs: freeze fails (-110) on any 2nd PM cycle per boot
usbstate() { log "iter94: usb $1: bound=$(ls /sys/bus/platform/drivers/xhci-hcd/ | grep -c NVDA8000) buses=$(ls -d /sys/bus/usb/devices/usb* 2>/dev/null | wc -l) devs=$(lsusb 2>/dev/null | wc -l) ippc_sts1: $(for a in 1db68010 1db98010 1dde8010 1d878010; do timeout 5 python3 <repo>/fix/autoloop/data/regs/mr.py $a 1 2>&1 | tr '\n' ' '; done)"; }
xhci() { [[ $XHCIMODE == keep ]] && { usbstate "$1(keep)"; return; }; for d in $XHCI; do echo $d | timeout 20 tee /sys/bus/platform/drivers/xhci-hcd/$1 >/dev/null 2>&1 || log "xhci $1 $d failed"; done; log "xhci $1 done"; }

[[ $EUID -eq 0 ]] || { echo "run as root"; exit 1; }
RUNID=sess$$
log "===== start mode=session($WIFI,pm_test=$PMTEST,disk=$DISKMODE) kernel=$(uname -r) pkg=$(dpkg-query -W -f='${Version}' linux-image-$(uname -r) 2>/dev/null) $RUNID"
if [[ $PMTEST == none && -e /run/hibtest-dryrun-done ]]; then
  log "REFUSING: a pm_test dry run already ran this boot (xhci freeze would fail). Reboot first."; exit 1
fi
case $DISKMODE in
  shutdown|reboot) ;;
  *) log "REFUSING: unknown disk mode '$DISKMODE'"; exit 1 ;;
esac
if [[ $DISKMODE == reboot ]] && ! strings /lib/modules/$(uname -r)/updates/dkms/nvidia.ko | grep -q 'hibernation image written, skipping shutdown'; then
  log "REFUSING: disk=reboot needs nvidia.ko with the surface_hib_frozen shutdown skip (the reboot would hang in nv_pci_shutdown)"; exit 1
fi
echo $DISKMODE >/sys/power/disk; log "/sys/power/disk: $(cat /sys/power/disk)"
SHELLPID=$(pgrep -u "${SUDO_USER:-$(id -un 1000)}" -x gnome-shell | head -1)
# windows that must survive: terminals, Chrome, Claude sessions
APPS_BEFORE=$(pgrep -u "${SUDO_USER:-$(id -un 1000)}" -x 'ptyxis|ptyxis-agent|chrome|claude' | sort | tr '\n' ' ')
log "apps before: $(for p in $APPS_BEFORE; do printf '%s:%s ' $p $(cat /proc/$p/comm); done)"
log "gnome-shell pid before: ${SHELLPID:-none}; nvidia: $(lsmod | grep -c '^nvidia') mods; preserve=$(grep -o 'PreserveVideoMemoryAllocations: [0-9]' /proc/driver/nvidia/params)"

[[ $WIFI == wifi-unload ]] && { modprobe -r mt7925e >>"$LOG" 2>&1 || log "WARN mt7925e unload failed"; }
echo 1 >/sys/power/pm_print_times 2>/dev/null
echo 1 >/sys/power/pm_debug_messages 2>/dev/null
T0=$(date +%Y%m%d-%H%M%S); dmesg >/var/log/hibtest-dmesg-before-$T0.txt 2>&1; sync
[[ $PMTEST == none ]] && grub-reboot surface-hibernate && log "grub-reboot surface-hibernate set (next boot only)"

log "no session lock (user request 2026-12-04 iter43)"
<repo>/fix/hib-beep.sh running   # iter31: 1 beep / 10 s while the test runs (silent while the machine is hibernated/restarting)
xhci unbind
hooks pre
# hibsess4: console loglevel 1 did NOT stop fbcon: drm_fb_helper_damage_work (cursor blink/redraw on VT 63)
# still blits to the nvidia fbdev after nvidia-sleep.sh suspended the GPU -> CPUs stall ~1 s after entry.
# Fix: unbind fbcon from the framebuffer (dummy console) for the whole cycle; rebind after resume.
FBCON=$(grep -l 'frame buffer' /sys/class/vtconsole/vtcon*/name 2>/dev/null | head -1); FBCON=${FBCON%/name}
fbcon_bind() { [[ -n $FBCON ]] && echo "$1" >"$FBCON/bind" && log "fbcon $FBCON bind=$(cat $FBCON/bind)"; }
fbcon_bind 0
# iter75: display register dump (read-only BAR0) before / early / early2 / after, to compare good and stuck nvkms resumes
timeout 20 python3 <repo>/fix/autoloop/data/regs/rr.py 610000:1024 611000:1024 612000:256 616000:512 616800:64 61c000:256 61c800:64 640000:64 680000:64 >/var/log/hibtest-dispregs-before.txt 2>&1
timeout 60 bash <repo>/fix/gsplog-dump.sh sess-before >>"$LOG" 2>&1  # iter41: primes /run/gsplog-base
log "nvidia-sleep.sh hibernate (VT 63, VRAM save to /var)"
if ! timeout 120 /usr/bin/nvidia-sleep.sh hibernate >>"$LOG" 2>&1; then
  log "ABORT: nvidia-sleep.sh hibernate failed"; /usr/bin/nvidia-sleep.sh resume; hooks post; xhci bind; fbcon_bind 1
  grub-editenv - unset next_entry
  [[ $WIFI == wifi-unload ]] && modprobe mt7925e
  log "session done $RUNID RESULT=FAIL nvidia hibernate entry failed"; exit 1
fi
log "SESSION hibernate now $RUNID - machine should power off"
rm -f /run/hibtest-back
# iter73: when the resume itself ate the time (nvkms hang), give the post-resume checks 420 s from the return of echo disk
( sleep 600; while [ -e /run/hibtest-back ] && [ $(( $(date +%s) - $(stat -c %Y /run/hibtest-back) )) -lt 420 ]; do sleep 10; done; grep -q "session done $RUNID" "$LOG" || force_reboot "pre-hibernate watchdog: no result 600 s (monotonic) after hibernate start" ) &
# hibsess1/2/3: hang between "Filesystems sync" and "Freezing user space" (hibsess3 hung even with
# WFI-only cpuidle, so idle states are ruled out). Only the session runs hang: there nvidia is loaded,
# nvidia-sleep.sh has already suspended the GPU, and no_console_suspend + pm_debug_messages keep fbcon
# (on the nvidia framebuffer, VT 63) drawing every PM message -> MMIO to a suspended GPU stalls the CPU.
# Fix: keep messages in the log buffer only (console loglevel 1) and suspend the console.
PRINTK_OLD=$(tr '\t' ' ' </proc/sys/kernel/printk); CS_OLD=$(cat /sys/module/printk/parameters/console_suspend)
echo 1 >/proc/sys/kernel/printk; echo Y >/sys/module/printk/parameters/console_suspend
log "console: loglevel 1 (was $PRINTK_OLD), console_suspend Y (was $CS_OLD)"
( for i in $(seq 1 90); do
    echo "HIBTEST: hb $i up=$(cut -d' ' -f1 /proc/uptime)" >/dev/kmsg
    [[ $i -eq 10 || $i -eq 30 ]] && { echo w >/proc/sysrq-trigger; echo l >/proc/sysrq-trigger; }
    journalctl --sync >/dev/null 2>&1; sleep 2
    # iter52: hibsess51a = restored kernel + NVMe fine, but this script sat in the nvidia PM notifier
    # (45 s RPC timeouts) until hung_task panic, so no dmesg / GSP log reached the disk. Dump them from here.
    if [[ -z $EARLY ]] && dmesg | grep -q 'sbsa-gwdt: surface-hib: re-armed after restore'; then
      EARLY=1; sleep 3; TE=$(date +%Y%m%d-%H%M%S)
      timeout 60 bash <repo>/fix/gsplog-dump.sh sess-after-early >>"$LOG" 2>&1
      dmesg >/var/log/hibtest-dmesg-early-$TE.txt 2>&1; sync
      echo "HIBTEST: early dump done $TE" >/dev/kmsg
    fi
  done ) &
HB=$!
if [[ $PMTEST == test_resume ]]; then echo test_resume >/sys/power/disk; touch /run/hibtest-dryrun-done; log "TEST_RESUME: write image to swap, then restore it in the same boot (no power off)"
elif [[ $PMTEST != none ]]; then echo $PMTEST >/sys/power/pm_test; touch /run/hibtest-dryrun-done; log "DRY RUN pm_test=$PMTEST"; fi
# iter17: hardware watchdog (sbsa_gwdt keep_in_hibernate=1) covers entry, image write and the restored
# kernel: a wedge anywhere -> board reset -> fresh boot (no human needed). hibdbg logs to /hibdbg.img.
log "hibdbg loaded: $(lsmod | grep -c '^hibdbg'); $(<repo>/fix/hib-wdt.py arm 420 2>&1 | tr '\n' ' ')"
# iter37: the crashkernel region is not in the hibernation image, so a panic in the restored kernel
# would kexec into garbage (dark screen, no log: hibsess35a). Unload kdump, let an oops only kill its
# task (hibdbg keeps logging; hung_task_panic/pstore/watchdog still end the run), flush hibdbg faster.
POO=$(cat /proc/sys/kernel/panic_on_oops); KDL=$(cat /sys/kernel/kexec_crash_loaded)
kexec -p -u >/dev/null 2>&1; echo 0 >/proc/sys/kernel/panic_on_oops
echo 20 >/sys/module/hibdbg/parameters/poll_ms 2>/dev/null
log "iter37: kdump unloaded (was $KDL, now $(cat /sys/kernel/kexec_crash_loaded)), panic_on_oops 0 (was $POO), hibdbg poll_ms $(cat /sys/module/hibdbg/parameters/poll_ms 2>/dev/null)"; sync
# iter38: after hibsess37a the restored kernel ran but all NVMe I/O hung, so no log reached the disk.
# hibefilog (static, mlocked) copies the key kernel lines + NVMe/GPU state to EFI variables instead.
# The SoundWire storm flooded the pstore tail: unbind mtk-soundwire for the cycle.
bash <repo>/fix/hibefilog-read.sh --delete >/dev/null 2>&1
log "iter39: FACS hw signature $(xxd -s 8 -l 4 -p /sys/firmware/acpi/tables/FACS) (baseline 10c83c19 = 193cc810; resume boot must match), efi dump vars: $(ls /sys/firmware/efi/efivars | grep -c "^dump-type")"
# iter57: the firmware's FACS signature changes between boots for an unknown reason (38a, 56a: image refused).
# Clear the kernel's copy, so the image is written without SF_HW_SIG and the resume boot does not compare.
SIGA=$(awk '$3=="swsusp_hardware_signature"{print $1}' /proc/kallsyms); SIGV=$(xxd -s 8 -l 4 -e /sys/firmware/acpi/tables/FACS | awk '{print $2}')
insmod <repo>/fix/src/hibsig/hibsig.ko addr=0x$SIGA expect=0x$SIGV 2>/dev/null
log "iter57: hibsig addr=0x$SIGA expect=0x$SIGV: $(dmesg | grep 'hibsig:' | tail -1)"
echo NVDA9100:00 | timeout 20 tee /sys/bus/platform/drivers/mtk-soundwire/unbind >/dev/null 2>&1; log "iter38: sdw unbind rc=$?"
setsid <repo>/fix/hibefilog /sys/bus/pci/devices/0002:01:00.0 /sys/bus/pci/devices/000f:01:00.0 600 </dev/null >/dev/null 2>&1 &
log "iter38: hibefilog started pid $!"; sync; sleep 1
# iter62: hibsess61a: this script sat in the nvidia PM notifier (inside "echo disk") for 213 s after the resume,
# until the hardware watchdog reset the machine: no dmesg / GSP log on disk. A separate job waits for the
# restored kernel and saves them (plus the blocked-task stacks) while the main script is still stuck.
R0=$(dmesg | grep -c 'Restarting tasks: Done')
( while [ "$(dmesg | grep -c 'Restarting tasks: Done')" -le "$R0" ]; do sleep 1; done
  sleep 4; TE=$(date +%Y%m%d-%H%M%S)
  dmesg >/var/log/hibtest-dmesg-early-$TE.txt 2>&1; sync
  timeout 20 python3 <repo>/fix/autoloop/data/regs/rr.py 610000:1024 611000:1024 612000:256 616000:512 616800:64 61c000:256 61c800:64 640000:64 680000:64 >/var/log/hibtest-dispregs-early-$TE.txt 2>&1
  timeout 60 bash <repo>/fix/gsplog-dump.sh sess-early >>"$LOG" 2>&1; sync
  sleep 20; echo 1 >/proc/sys/kernel/sysrq; echo w >/proc/sysrq-trigger; sleep 1
  dmesg >/var/log/hibtest-dmesg-early2-$TE.txt 2>&1
  timeout 20 python3 <repo>/fix/autoloop/data/regs/rr.py 610000:1024 611000:1024 612000:256 616000:512 616800:64 61c000:256 61c800:64 640000:64 680000:64 >/var/log/hibtest-dispregs-early2-$TE.txt 2>&1
  log "iter62: early capture done: /var/log/hibtest-dmesg-early-$TE.txt + early2 (blocked tasks), gsplog-sess-early.txt"; sync
  # iter66: hibsess65a: session alive, but "echo disk" spins (state R, yield loop) in nvidia-modeset resume and the
  # hardware watchdog reset the board 95 s after the resume. Sample that task's stack, then disarm the hardware
  # watchdog and keep the machine up for live debugging while /run/hibtest-keepalive is fresh (touched by the
  # Claude session). No touch for 10 min (and the test not done) -> reboot.
  EP=$(pgrep -f 'echo disk >/sys/power/state' | head -1)
  if [ -n "$EP" ]; then
    { echo "== echo-disk task pid $EP state: $(awk '/^State/{print $2,$3}' /proc/$EP/status)"
      for i in 1 2 3 4 5 6 7 8; do echo "-- sample $i $(cut -d' ' -f1 /proc/uptime)"; cat /proc/$EP/stack; sleep 0.3; done
    } >/var/log/hibtest-stuck-$TE.txt 2>&1
    echo l >/proc/sysrq-trigger; sleep 1; dmesg | tail -400 >>/var/log/hibtest-stuck-$TE.txt; sync
    log "iter66: echo disk still running (pid $EP): stacks in /var/log/hibtest-stuck-$TE.txt"
    # iter70: hibsess69a: the stuck notifier keeps the nvidia-modeset kthread in D state -> hung_task_panic reset the
    # board ~220 s after the resume, before any live debugging. Turn the panic off while stuck.
    echo 0 >/proc/sys/kernel/hung_task_panic; log "iter70: hung_task_panic set to 0 (echo disk stuck)"
    <repo>/fix/hib-wdt.py disarm >/dev/null 2>&1; log "iter66: hardware watchdog disarmed by the early job: $(<repo>/fix/hib-wdt.py status 2>&1 | tr '\n' ' ')"; sync
  fi
  touch /run/hibtest-keepalive
  while ! grep -q "session done $RUNID" "$LOG"; do
    sleep 20
    AGE=$(( $(date +%s) - $(stat -c %Y /run/hibtest-keepalive 2>/dev/null || echo 0) ))
    [ "$AGE" -gt 600 ] && force_reboot "iter66: early-capture watchdog: test not done and no keepalive for $AGE s"
  done
) </dev/null >/dev/null 2>&1 &
# iter55: write from a child shell, so an Oops in a PM notifier (hibsess54a: nvidia-modeset) kills the child, not this script
bash -c "echo disk >/sys/power/state"; rc=$?
echo "$POO" >/proc/sys/kernel/panic_on_oops; echo 200 >/sys/module/hibdbg/parameters/poll_ms 2>/dev/null
[ "$KDL" = 1 ] && ( kdump-config load >/dev/null 2>&1 & )
<repo>/fix/hib-wdt.py disarm >/dev/null 2>&1; log "watchdog disarmed after echo disk (rc=$rc)"
echo none >/sys/power/pm_test; echo shutdown >/sys/power/disk
kill $HB 2>/dev/null
echo "$PRINTK_OLD" >/proc/sys/kernel/printk; echo "$CS_OLD" >/sys/module/printk/parameters/console_suspend
# watchdog: anything below hanging in D state -> reboot (sleep runs on monotonic time, after resume)
( sleep 330; grep -q "session done $RUNID" "$LOG" || force_reboot "session watchdog: not done 330 s after resume" ) &
T=$(date +%Y%m%d-%H%M%S); dmesg >/var/log/hibtest-dmesg-$T.txt 2>&1; sync
log "back from hibernate rc=$rc; dmesg: /var/log/hibtest-dmesg-$T.txt"
timeout 20 python3 <repo>/fix/autoloop/data/regs/rr.py 610000:1024 611000:1024 612000:256 616000:512 616800:64 61c000:256 61c800:64 640000:64 680000:64 >/var/log/hibtest-dispregs-after-$T.txt 2>&1
timeout 60 bash <repo>/fix/gsplog-dump.sh sess-after >>"$LOG" 2>&1  # iter41: GSP firmware log after the resume
[[ $rc -ne 0 ]] && grub-editenv - unset next_entry && log "aborted: cleared grub next_entry"
bad=$(since | grep -cE 'CMD_SYNC timeout|hib restore: reset failed')
log "smmu restore-after=$(since | grep -c 'hib restore-after') bad=$bad"
[[ $bad -gt 0 ]] && force_reboot "SMMU not healthy after resume"
xhci bind
hooks post        # includes nvidia post -> nvidia-sleep.sh resume, EC wake
touch /run/hibtest-back
fbcon_bind 1
log "iter71: step modprobe wifi"
[[ $WIFI == wifi-unload ]] && { timeout 60 modprobe mt7925e >>"$LOG" 2>&1 || log "WARN modprobe mt7925e failed"; }
log "iter71: step smi1"
usbstate after-resume
sleep 8
smi=$(timeout -s KILL 60 nvidia-smi -L 2>&1 | head -1)
log "iter71: smi1='$smi'"
SHELLNOW=$(pgrep -u "${SUDO_USER:-$(id -un 1000)}" -x gnome-shell | head -1)
nverr=$(since | grep -v ksec2DumpDebugState | grep -E 'FWSEC|RM cannot boot|GSP boot failed|Xid|badf4100' | head -3 | tr '\n' ';')
wifi=$(ip -br link | awk '/^wl/{print $1,$2}')
sdw=$(since | grep -c 'slave attached')
freezeerr=$(since | grep -E 'returns -|failed to (freeze|thaw|restore)|sleep failed' | head -6 | tr '\n' ';')
# iter66: hibsess66a said PASS 30 s after the resume, but from ~60 s on every GPU memory free stalled 27 s in the
# RM scrub channel ("Cannot get putIndex"). Check again later before the verdict.
sleep 70
smi2=$(timeout -s KILL 40 nvidia-smi -L 2>&1 | head -1)
log "iter71: smi2='$smi2'"
# iter73: nvkms control trace + everything since the resume, saved before the verdict
dmesg | grep -v "Modules linked in" | grep -E 'surface-hib: (ctl|step)|nvidia-modeset|NVRM|Xid' | tail -3000 >/var/log/hibtest-nvlate-$T.txt 2>&1; sync -f /var/log/hibtest-nvlate-$T.txt
log "iter73: nvlate saved: $(grep -c 'surface-hib: ctl' /var/log/hibtest-nvlate-$T.txt) ctl lines, steps: $(grep -c 'surface-hib: step' /var/log/hibtest-nvlate-$T.txt)"
late=$(since | grep -cE 'Cannot get putIndex|Xid|cediag')
log "iter66: late check: smi2='$smi2' late errors=$late: $(since | grep -E 'Cannot get putIndex|Xid|cediag' | head -2 | cut -c1-160 | tr '\n' ';')"
log "after: gnome-shell $SHELLPID -> ${SHELLNOW:-none}; smi='$smi'; nvidia errs='${nverr}'; wifi='$wifi'; sdw attach=$sdw; pm errs='${freezeerr}'"
lost=""; for p in $APPS_BEFORE; do [[ -d /proc/$p ]] || lost+="$p "; done
log "apps lost: '${lost}' (of $(wc -w <<<"$APPS_BEFORE") windows/processes)"
res=PASS
[[ -n $lost ]] && res=FAIL
[[ $rc -ne 0 ]] && res=FAIL
[[ -z $SHELLNOW || $SHELLNOW != "$SHELLPID" ]] && res=FAIL
[[ $smi != GPU* || -n $nverr ]] && res=FAIL
[[ $wifi != *UP* ]] && res=FAIL
[[ $smi2 != GPU* || $late -gt 0 ]] && res=FAIL
log "session done $RUNID RESULT=$res rc=$rc"
# iter31: audible result. PASS = 2 beeps. GPU dead after resume = the desktop cannot come back: reboot right away (3 beeps / 10 s).
<repo>/fix/hib-beep.sh stop
if [[ $res == PASS ]]; then <repo>/fix/hib-beep.sh once 2
elif [[ $smi != GPU* || -n $nverr ]]; then
  dmesg | grep -v "Modules linked in" | tail -8000 >/var/log/hibtest-dmesg-fail-$T.txt 2>&1; sync
  force_reboot "GPU dead after resume (smi='$smi' errs='$nverr')"
fi
# SoundWire storm recovery (not part of RESULT): rebind the SoundWire master if it is storming
if [[ $sdw -gt 200 ]]; then
  log "sdw storm ($sdw attach msgs): rebinding mtk-soundwire NVDA9100:00"
  echo NVDA9100:00 | timeout 30 tee /sys/bus/platform/drivers/mtk-soundwire/unbind >/dev/null 2>&1; log "sdw unbind rc=$?"
  sleep 2
  echo NVDA9100:00 | timeout 30 tee /sys/bus/platform/drivers/mtk-soundwire/bind >/dev/null 2>&1; log "sdw bind rc=$?"
  sleep 10
  n1=$(dmesg | grep -c 'slave attached'); sleep 10; n2=$(dmesg | grep -c 'slave attached')
  log "sdw after rebind: attach msgs in 10 s=$((n2-n1)); cards: $(awk '/^ *[0-9]/{print $2}' /proc/asound/cards | tr '\n' ' ')"
fi
# iter38: mtk-soundwire was unbound before the cycle: bind it again if it is not bound
if [[ ! -e /sys/bus/platform/drivers/mtk-soundwire/NVDA9100:00 ]]; then
  echo NVDA9100:00 | timeout 30 tee /sys/bus/platform/drivers/mtk-soundwire/bind >/dev/null 2>&1; log "iter38: sdw bind rc=$?"
  sleep 10; log "iter38: sdw cards: $(awk '/^ *[0-9]/{print $2}' /proc/asound/cards | tr '\n' ' ')"
  # iter71: wireplumber probed the card during the rebind (ASoC -22) and stays on "Dummy Output": restart it
  U=$(id -u "${SUDO_USER:-$(id -un 1000)}"); sudo -u "$USER" XDG_RUNTIME_DIR=/run/user/$U systemctl --user restart wireplumber >/dev/null 2>&1; sleep 6
  log "iter71: sinks after wireplumber restart: $(sudo -u "$USER" XDG_RUNTIME_DIR=/run/user/$U wpctl status 2>/dev/null | sed -n '/Sinks/,/Sources/p' | grep -E '[0-9]+\.' | head -3 | tr -s ' ' | tr '\n' ';')"
fi

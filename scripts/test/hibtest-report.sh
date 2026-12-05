#!/bin/bash
# hibtest-report.sh - collect everything about the last hibernate test into one
# file, whatever happened (resumed, auto-rebooted, panicked, powered off by hand).
#   sudo bash hibtest-report.sh            -> /var/log/hibtest-report-<time>.txt
set -u
[[ $EUID -eq 0 ]] || { echo "run as root (sudo)"; exit 1; }
OUT=/var/log/hibtest-report-$(date +%Y%m%d-%H%M%S).txt
sec() { printf '\n===== %s =====\n' "$*"; }
{
sec "now"; date; uname -a; cat /proc/cmdline
dpkg-query -W -f='kernel pkg ${Version}\n' "linux-image-$(uname -r)" 2>/dev/null
sec "boots"; journalctl --list-boots --no-pager | tail -6
sec "hibtest.log (last 80)"; tail -80 /var/log/hibtest.log 2>/dev/null
sec "saved dmesg files"; ls -la --time-style=+%F_%T /var/log/hibtest-dmesg-* /var/log/hibtest-lsmod-* 2>/dev/null | tail -8
for b in -1 0; do
  sec "boot $b: HIBTEST / PM / SMMU / resume lines"
  journalctl -b "$b" -k -o short-precise --no-pager 2>/dev/null \
    | grep -E 'HIBTEST|PM: |hibernat|Image|resume|signature|arm-smmu|hib (freeze|restore)|CMD_SYNC|FWSEC|RM cannot boot|GSP|Xid|mt7925e.*(timeout|fail)|sdw_pad_drive|slave (not )?attached|Kernel panic|BUG:|WARNING:|hung_task|soft lockup|Call trace' \
    | grep -vE 'slave (not )?attached' | head -250
  printf 'soundwire attach/detach messages in boot %s: ' "$b"
  journalctl -b "$b" -k --no-pager 2>/dev/null | grep -cE 'slave (not )?attached'
  printf 'missed kernel messages in boot %s: ' "$b"
  journalctl -b "$b" --no-pager 2>/dev/null | grep -oE 'Missed [0-9]+ kernel' | awk '{s+=$2} END {print s+0}'
done
sec "boot -1: last 60 non-flood lines"
journalctl -b -1 -o short-precise --no-pager 2>/dev/null | grep -vE 'slave (not )?attached|0x0000000000000000|badf4100|Missed [0-9]+' | tail -60
sec "pstore (panic logs saved by the firmware)"
ls -laR /sys/fs/pstore /var/lib/systemd/pstore 2>/dev/null | tail -20
for f in $(find /var/lib/systemd/pstore /sys/fs/pstore -type f -newer /var/log/hibtest.log 2>/dev/null | head -5); do
  sec "pstore file $f (tail 80)"; tail -80 "$f"
done
sec "kdump crash dumps"; ls -la /var/crash 2>/dev/null | tail -10
d=$(ls -td /var/crash/2* 2>/dev/null | head -1)
[[ -n $d ]] && { sec "newest crash dmesg ($d) tail 80"; tail -80 "$d"/dmesg.* 2>/dev/null; }
sec "current state"
printf 'smmu hib patch symbols: '; grep -c arm_smmu_pm_restore_noirq /proc/kallsyms
grep -E '^pin 6[67] ' /sys/kernel/debug/pinctrl/NVDA9221:00-pinctrl_paris/pinconf-pins 2>/dev/null
lsmod | grep -E '^(nvidia|nvidia_drm|mt7925e|soundwire_mtk|sdw_pad_drive) ' | awk '{print $1}' | tr '\n' ' '; echo
ip -br link 2>/dev/null | grep -E '^wl'
systemctl is-active display-manager surface-ultra-brightness surface-kbd-backlight surface-ultra-ec-wake 2>/dev/null | paste -sd' '
ls /sys/class/backlight/ 2>/dev/null
cat /sys/power/disk /sys/power/resume /sys/power/resume_offset 2>/dev/null | paste -sd' '
} >"$OUT" 2>&1
chmod 644 "$OUT"
echo "report: $OUT ($(wc -l <"$OUT") lines)"

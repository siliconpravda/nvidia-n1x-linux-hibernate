#!/usr/bin/env bash
# Surface Laptop Ultra / NVIDIA: lid-close suspend (and hibernate checks)
# Run as root:  sudo bash <repo>/fix/fix-lid-suspend.sh apply
# Modes: diagnose | apply | check-hibernate | undo
set -Eeuo pipefail

MODE="${1:-diagnose}"
PROG="$(basename "$0")"
KREL="$(uname -r)"
LOGIND_DROPIN=/etc/systemd/logind.conf.d/10-lid-suspend.conf
SLEEP_DROPIN=/etc/systemd/sleep.conf.d/10-suspend.conf
TMPFILES_DROPIN=/etc/tmpfiles.d/surface-mem-sleep.conf
NVIDIA_DROPIN=/etc/modprobe.d/nvidia-s0ix.conf
BACKUP_ROOT=/root/surface-lid-suspend-backups

say() { printf '%s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "$PROG: run as root: sudo bash $0 $MODE" >&2
    exit 1
  fi
}

read_file() { [[ -r "$1" ]] && cat "$1" 2>/dev/null || true; }

backup_file() {
  local f="$1" b="$BACKUP_DIR/${1#/}"
  [[ -e "$f" ]] || return 0
  mkdir -p "$(dirname "$b")"
  cp -a -- "$f" "$b"
}

show_power_state() {
  say "kernel=$KREL arch=$(uname -m)"
  say "mem_sleep=$(read_file /sys/power/mem_sleep)"
  say "state=$(read_file /sys/power/state)"
  say "disk=$(read_file /sys/power/disk)"
  say "resume=$(read_file /sys/power/resume)"
  say "resume_offset=$(read_file /sys/power/resume_offset)"
  say "wake_lock=$(read_file /sys/power/wake_lock)"
  say "pm_wakeup_irq=$(read_file /sys/power/pm_wakeup_irq)"
  if [[ -r /sys/power/suspend_stats/success ]]; then
    say "suspend success=$(read_file /sys/power/suspend_stats/success) fail=$(read_file /sys/power/suspend_stats/fail)"
    say "hw_sleep total=$(read_file /sys/power/suspend_stats/total_hw_sleep) last=$(read_file /sys/power/suspend_stats/last_hw_sleep) max=$(read_file /sys/power/suspend_stats/max_hw_sleep)"
  fi
  if [[ -r /sys/module/nvidia/parameters/NVreg_EnableS0ixPowerManagement ]]; then
    say "nvidia NVreg_EnableS0ixPowerManagement=$(read_file /sys/module/nvidia/parameters/NVreg_EnableS0ixPowerManagement)"
  fi
  say "mem_total_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo) swap_total_kb=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)"
  swapon --show 2>/dev/null || true
}

diagnose() {
  say "=== power state ==="
  show_power_state
  say ""
  say "=== logind effective lid/sleep config ==="
  systemd-analyze cat-config systemd/logind.conf 2>/dev/null | grep -E 'HandleLidSwitch|LidSwitchIgnoreInhibited|HoldoffTimeoutSec|SleepOperation' || true
  say ""
  say "=== sleep effective config ==="
  systemd-analyze cat-config systemd/sleep.conf 2>/dev/null | grep -E 'AllowSuspend|AllowHibernation|SuspendState|HibernateMode|HibernateDelaySec|AllowSuspendThenHibernate' || true
  say ""
  say "=== inhibitors ==="
  systemd-inhibit --list 2>/dev/null || true
  say ""
  say "=== recent lid/suspend events ==="
  journalctl -b -u systemd-logind --no-pager 2>/dev/null | grep -Ei 'lid|suspend|sleep' | tail -n 35 || true
  journalctl -b -k --no-pager 2>/dev/null | grep -Ei 'PM: suspend|wakeup|wakeup_count' | tail -n 35 || true
  say ""
  say "=== installed local patches ==="
  systemctl list-unit-files 2>/dev/null | grep -E 'surface-ultra|nvidia-suspend|nvidia-hibernate|nvidia-resume' || true
  say "cmdline=$(read_file /proc/cmdline)"
  if [[ $EUID -eq 0 ]]; then
    say ""
    say "=== root-only wakeup sources ==="
    if [[ -r /sys/kernel/debug/wakeup_sources ]]; then
      head -n 35 /sys/kernel/debug/wakeup_sources
    else
      say "wakeup_sources not available"
    fi
  else
    say "(run as root to print /sys/kernel/debug/wakeup_sources)"
  fi
}

check_hibernate() {
  local ok=0 kcfg="/boot/config-$KREL" memk swapk disk resume
  say "=== hibernate check ==="
  if [[ -r "$kcfg" ]]; then
    grep -E '^CONFIG_HIBERNATION|^CONFIG_ARCH_HIBERNATION_POSSIBLE|^CONFIG_SWAP' "$kcfg" || true
    if ! grep -q '^CONFIG_HIBERNATION=y' "$kcfg"; then
      say "UNSUPPORTED: this kernel has no CONFIG_HIBERNATION=y"
      ok=1
    fi
  else
    say "WARNING: cannot read $kcfg"
    ok=1
  fi

  memk=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
  swapk=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)
  say "MemTotal_kB=$memk SwapTotal_kB=$swapk"
  if (( swapk < memk + 1024*1024 )); then
    say "NOT READY: swap should be >= total RAM, preferably with margin. Current swapfile is too small for hibernation."
    ok=1
  fi

  disk=$(read_file /sys/power/disk)
  resume=$(read_file /sys/power/resume)
  say "sys_power_disk='$disk' sys_power_resume='$resume'"
  if [[ -z "$disk" || -z "$resume" ]]; then
    say "NOT READY: hibernation support / resume device is not exposed."
    ok=1
  fi

  if [[ "$(read_file /proc/cmdline)" != *resume=* ]]; then
    say "NOT READY: kernel cmdline has no resume=..."
    ok=1
  fi

  say "NVIDIA: nvidia-hibernate enabled=$(systemctl is-enabled nvidia-hibernate.service 2>/dev/null || echo unknown); nvidia-suspend-then-hibernate enabled=$(systemctl is-enabled nvidia-suspend-then-hibernate.service 2>/dev/null || echo unknown)"
  say "NOTE: a 128 GiB swapfile alone does NOT enable hibernation. You need CONFIG_HIBERNATION=y, resume=..., resume_offset=..., adequate swap, and working NVIDIA hibernate support."
  return "$ok"
}

apply_suspend_fix() {
  need_root
  BACKUP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BACKUP_DIR" /etc/systemd/logind.conf.d /etc/systemd/sleep.conf.d /etc/tmpfiles.d /etc/modprobe.d

  backup_file "$LOGIND_DROPIN"
  backup_file "$SLEEP_DROPIN"
  backup_file "$TMPFILES_DROPIN"
  backup_file "$NVIDIA_DROPIN"

  cat > "$LOGIND_DROPIN" <<'EOF'
[Login]
# Closing the lid must suspend, even on AC, with an external monitor, or "docked".
HandleLidSwitch=suspend
HandleLidSwitchExternalPower=suspend
HandleLidSwitchDocked=suspend
# Ignore random sleep inhibitors for lid-close suspend on this laptop.
LidSwitchIgnoreInhibited=yes
# Use suspend, not suspend-then-hibernate, unless hibernation is separately verified.
SleepOperation=suspend
EOF

  cat > "$SLEEP_DROPIN" <<'EOF'
[Sleep]
AllowSuspend=yes
# Suspend-to-RAM. We select s2idle separately; on NVIDIA test this instead of deep.
SuspendState=mem
EOF

  # On NVIDIA GB10/GB20B + Surface Laptop Ultra, prefer suspend-to-idle over deep STR.
  if [[ -r /sys/power/mem_sleep ]] && grep -qw s2idle /sys/power/mem_sleep; then
    printf 's2idle\n' > /sys/power/mem_sleep
  else
    say "WARNING: /sys/power/mem_sleep does not list s2idle; leaving current mem_sleep unchanged"
  fi
  cat > "$TMPFILES_DROPIN" <<'EOF'
# Persist suspend-to-idle. Do not remove your existing gpio_keys/acpi_osi/Surface patches.
w /sys/power/mem_sleep - - - - s2idle
EOF

  if [[ -d /sys/module/nvidia ]]; then
    cat > "$NVIDIA_DROPIN" <<'EOF'
# NVIDIA S0ix on supported systems. Keep existing nvidia suspend units and patches.
options nvidia NVreg_EnableS0ixPowerManagement=1
options nvidia NVreg_PreserveVideoMemoryAllocations=1
EOF
  else
    say "WARNING: /sys/module/nvidia not present; skipping NVIDIA S0ix option"
  fi

  systemctl daemon-reload
  systemd-tmpfiles --create "$TMPFILES_DROPIN" 2>/dev/null || systemd-tmpfiles --create || true
  if have update-initramfs; then
    update-initramfs -u -k all
  fi

  # Reload logind without removing user sessions.
  systemctl reload systemd-logind.service 2>/dev/null || systemctl restart systemd-logind.service

  say "Created:"
  say "  $LOGIND_DROPIN"
  say "  $SLEEP_DROPIN"
  say "  $TMPFILES_DROPIN"
  [[ -e "$NVIDIA_DROPIN" ]] && say "  $NVIDIA_DROPIN"
  say "Backups: $BACKUP_DIR"
  say ""
  say "Current state after reload (NVIDIA module parameter needs reboot to be fully reliable):"
  show_power_state
  say ""
  say "Next: reboot, then test 'systemctl suspend', then close lid. Check 'PM: suspend entry' has no immediate 'PM: suspend exit'."
  say "Run '$PROG check-hibernate' as root for hibernate readiness."
}

undo() {
  need_root
  rm -f "$LOGIND_DROPIN" "$SLEEP_DROPIN" "$TMPFILES_DROPIN" "$NVIDIA_DROPIN"
  systemctl daemon-reload
  systemctl reload systemd-logind.service 2>/dev/null || systemctl restart systemd-logind.service || true
  if have update-initramfs; then update-initramfs -u -k all; fi
  say "Removed drop-ins created by this script. Backups remain under $BACKUP_ROOT."
}

case "$MODE" in
  diagnose|status) diagnose ;;
  apply|fix|all) apply_suspend_fix ;;
  check-hibernate|hibernate-check) check_hibernate ;;
  undo) undo ;;
  *) echo "Usage: $0 {diagnose|apply|check-hibernate|undo}" >&2; exit 2 ;;
esac

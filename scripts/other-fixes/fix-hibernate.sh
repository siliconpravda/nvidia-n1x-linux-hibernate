#!/usr/bin/env bash
#===============================================================================
#  fix-hibernate.sh  -  Surface Laptop Ultra: hibernation (suspend to disk)
#
#  WHY IT IS MISSING
#    Ubuntu builds linux-nvidia (and -generic) with CONFIG_HIBERNATION off, so
#    /sys/power/disk does not exist and GNOME offers no Hibernate entry.
#
#  WHAT THIS SCRIPT DOES
#    --install
#      1. installs the self-built kernel 7.0.14-1025-nvidia-hib (same Ubuntu
#         7.0.0-1025.26 source, + CONFIG_HIBERNATION) from
#         ../hibernate-kernel/*.deb; DKMS then builds nvidia, audio, camera and
#         the keyboard-LED module for it, and the surface-ultra-fixes hook its
#         own modules
#      2. a swap file /swap-hibernate.img the size of RAM (lower priority than
#         /swap.img, so it is only used for the hibernation image)
#      3. dracut: always include its "resume" module
#      4. a separate boot entry "Ubuntu - Surface hibernate kernel" with the
#         same parameters as the confirmed "Surface input fix" entry plus
#         resume=UUID=... resume_offset=...  (/etc/grub.d/12_surface_hibernate)
#      5. selects that entry for the NEXT BOOT ONLY (grub-reboot). The default
#         entry is not changed: a plain restart returns to the old kernel.
#    --make-default   after a successful test: boot the hibernate kernel by
#                     default and allow Hibernate for the desktop user (polkit)
#    --status         report (root optional)
#    --uninstall      undo all of it (run it from the OLD kernel)
#===============================================================================
set -Eeuo pipefail

PROG=$(basename "$0")
HERE=$(dirname "$(readlink -f "$0")")
DEB_DIR=$(readlink -f "$HERE/../hibernate-kernel")
HIB_KREL=7.0.14-1025-nvidia-hib
SWAPFILE=/swap-hibernate.img
CONF=/etc/default/surface-hibernate
GRUBD=/etc/grub.d/12_surface_hibernate
SUIF_CONF=/etc/default/surface-ultra-input-fix
SUIF_GRUBD=/etc/grub.d/11_surface_ultra_input_fix
DRACUT_CONF=/etc/dracut.conf.d/50-surface-hibernate.conf
POLKIT=/etc/polkit-1/rules.d/50-surface-hibernate.rules
ENTRY_ID=surface-hibernate
STATE=/var/lib/surface-fix/hibernate
BACKUP=/var/backups/surface-fix/hibernate-$(date +%Y%m%d-%H%M%S)

ok()   { printf '  [ OK ] %s\n' "$*"; }
bad()  { printf '  [FAIL] %s\n' "$*"; }
info() { printf '  [INFO] %s\n' "$*"; }
die()  { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
need_root() { [[ $EUID -eq 0 ]] || die "run as root: sudo bash $0 ${1:-}"; }
backup() { [[ -e $1 ]] || return 0; mkdir -p "$BACKUP"; cp -a -- "$1" "$BACKUP/"; info "backed up $1 -> $BACKUP/"; }

root_uuid() { findmnt -no UUID /; }
# physical offset of the swap file's first block, in pages (resume_offset)
swap_offset() {
  local blk ps bs
  ps=$(getconf PAGESIZE); bs=$(stat -f -c %S "$SWAPFILE")
  blk=$(filefrag -v "$SWAPFILE" | awk '$1 == "0:" { sub(/\.\..*/, "", $4); print $4; exit }')
  [[ $blk =~ ^[0-9]+$ ]] || return 1
  echo $(( blk * bs / ps ))
}

do_status() {
  echo "== hibernation =="
  echo "  running kernel: $(uname -r)"
  if [[ -e /sys/power/disk ]]; then ok "kernel supports hibernation (/sys/power/disk: $(cat /sys/power/disk))"
  else info "running kernel has no hibernation support"; fi
  if [[ -e /boot/vmlinuz-$HIB_KREL ]]; then ok "hibernate kernel installed: /boot/vmlinuz-$HIB_KREL"
  else bad "hibernate kernel not installed"; fi
  if command -v dkms >/dev/null; then
    dkms status -k "$HIB_KREL" 2>/dev/null | sed 's/^/  dkms: /'
  fi
  [[ -d /var/lib/surface-ultra-fixes/kmod/$HIB_KREL ]] && ok "surface-ultra-fixes modules built for $HIB_KREL" \
    || info "surface-ultra-fixes modules not built for $HIB_KREL yet"
  if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SWAPFILE"; then
    ok "swap $SWAPFILE active ($(du -h --apparent-size "$SWAPFILE" | cut -f1)); RAM $(awk '/MemTotal/ {printf "%.1fG", $2/1048576}' /proc/meminfo)"
  else bad "swap $SWAPFILE not active"; fi
  [[ -f $CONF ]] && { ok "$CONF"; sed -n 's/^SUIF_MAIN_ARGS=/  args: /p' "$CONF"; } || bad "$CONF missing"
  [[ -x $GRUBD ]] && ok "$GRUBD" || bad "$GRUBD missing"
  [[ -f $DRACUT_CONF ]] && ok "$DRACUT_CONF" || bad "$DRACUT_CONF missing"
  if [[ -r /boot/grub/grub.cfg ]]; then
    grep -q "\$menuentry_id_option '$ENTRY_ID'" /boot/grub/grub.cfg && ok "boot entry '$ENTRY_ID' in grub.cfg" || bad "boot entry '$ENTRY_ID' not in grub.cfg"
  fi
  [[ -r /boot/grub/grubenv ]] && info "grubenv: $(grep -E '^(next_entry|saved_entry)=' /boot/grub/grubenv | tr '\n' ' ')"
  if [[ -e /sys/power/disk ]]; then
    echo "  /sys/power/resume=$(cat /sys/power/resume 2>/dev/null) resume_offset=$(cat /sys/power/resume_offset 2>/dev/null)"
    echo "  logind CanHibernate: $(busctl call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager CanHibernate 2>&1)"
  fi
  [[ -f $POLKIT ]] && ok "polkit rule $POLKIT (desktop Hibernate allowed)" || info "polkit rule not installed (run --make-default after a test)"
}

write_grubd() {
  # same generator as the Surface input fix entry, reading our own config and
  # writing our own entry id/title
  [[ -r $SUIF_GRUBD ]] || die "missing $SUIF_GRUBD (surface-ultra-input-fix): cannot build the boot entry"
  local tmp; tmp=$(mktemp)
  sed -e "s|conf='$SUIF_CONF'|conf='$CONF'|" \
      -e "s|'surface-ultra-input-fix-trial'|'$ENTRY_ID-trial'|" \
      -e "s|'surface-ultra-input-fix' 'Ubuntu - Surface input fix'|'$ENTRY_ID' 'Ubuntu - Surface hibernate kernel'|" \
      -e "s|^# Generated by surface-ultra-input-fix. Do not edit.|# Generated by $HERE/$PROG from $SUIF_GRUBD. Do not edit.|" \
      "$SUIF_GRUBD" > "$tmp"
  grep -q "conf='$CONF'" "$tmp" && grep -q "'$ENTRY_ID' 'Ubuntu - Surface hibernate kernel'" "$tmp" \
    || { rm -f "$tmp"; die "could not adapt $SUIF_GRUBD (its format changed)"; }
  install -m 0755 "$tmp" "$GRUBD"; rm -f "$tmp"
  ok "installed $GRUBD"
}

do_install() {
  need_root --install
  # shellcheck disable=SC1090
  . "$SUIF_CONF" 2>/dev/null || die "cannot read $SUIF_CONF"
  [[ -n ${SUIF_MAIN_ARGS:-} ]] || die "$SUIF_CONF has no SUIF_MAIN_ARGS"
  mkdir -p "$STATE"

  echo "== 1/5 kernel $HIB_KREL"
  local img hdr
  # (no pipelines here: with pipefail a missing file would end the script silently)
  local debs=( "$DEB_DIR"/linux-image-"$HIB_KREL"_*.deb ); img=${debs[0]}
  debs=( "$DEB_DIR"/linux-headers-"$HIB_KREL"_*.deb ); hdr=${debs[0]}
  if [[ -e /boot/vmlinuz-$HIB_KREL && -d /usr/src/linux-headers-$HIB_KREL ]]; then
    info "already installed"
  else
    [[ -f $img && -f $hdr ]] || die "kernel packages not found in $DEB_DIR (not built yet?)"
    # headers first, so the image's DKMS hook finds them
    dpkg -i "$hdr" "$img"
  fi
  dkms autoinstall -k "$HIB_KREL" || true
  local m miss=0
  for m in nvidia n1x-surface-audio surface-ultra-camera surface-kbd-led; do
    if dkms status -m "$m" -k "$HIB_KREL" 2>/dev/null | grep -q installed; then ok "dkms $m built for $HIB_KREL"
    elif dkms status -m "$m" 2>/dev/null | grep -q .; then bad "dkms $m NOT built for $HIB_KREL"; miss=1
    fi
  done
  /usr/local/sbin/surface-ultra-fixes --build-for "$HIB_KREL" >/dev/null 2>&1 || true
  [[ -d /var/lib/surface-ultra-fixes/kmod/$HIB_KREL ]] && ok "surface-ultra-fixes modules built" || { bad "surface-ultra-fixes modules not built"; miss=1; }
  ((miss)) && info "something did not build for $HIB_KREL: the trial boot may lack that function"

  echo "== 2/5 swap file $SWAPFILE"
  local want_g; want_g=$(awk '/MemTotal/ { print int($2/1048576) + 2 }' /proc/meminfo)
  if [[ -f $SWAPFILE ]] && (( $(stat -c %s "$SWAPFILE") >= want_g * 1073741824 )); then
    info "exists ($(du -h --apparent-size "$SWAPFILE" | cut -f1))"
  else
    (( $(df --output=avail -B1G / | tail -1) > want_g + 20 )) || die "not enough free space for ${want_g}G swap"
    swapoff "$SWAPFILE" 2>/dev/null || true; rm -f "$SWAPFILE"
    fallocate -l "${want_g}G" "$SWAPFILE"; chmod 600 "$SWAPFILE"
    mkswap -L hibernate "$SWAPFILE" >/dev/null
    ok "created ${want_g}G $SWAPFILE"
  fi
  if ! grep -qE "^$SWAPFILE[[:space:]]" /etc/fstab; then
    backup /etc/fstab
    printf '%s\tnone\tswap\tsw,pri=-10\t0\t0\n' "$SWAPFILE" >> /etc/fstab
    ok "added $SWAPFILE to /etc/fstab (priority -10: used after /swap.img)"
  fi
  swapon --show=NAME --noheadings | grep -qx "$SWAPFILE" || swapon -p -10 "$SWAPFILE"
  local off uuid
  off=$(swap_offset) || die "could not read the physical offset of $SWAPFILE"
  uuid=$(root_uuid)
  ok "resume device UUID=$uuid, resume_offset=$off"

  echo "== 3/5 initramfs (dracut resume module)"
  # force_add: in hostonly mode dracut's resume module refuses itself while the
  # RUNNING kernel cannot hibernate (no /sys/power/resume, no resume= on its
  # command line), and plain add_dracutmodules respects that refusal
  local dconf
  dconf=$(printf '# %s: hibernation needs the resume module in every initramfs\nforce_add_dracutmodules+=" resume "\n' "$PROG")
  if [[ ! -f $DRACUT_CONF ]] || [[ $(cat "$DRACUT_CONF") != "$dconf" ]]; then
    printf '%s\n' "$dconf" > "$DRACUT_CONF"
    ok "installed $DRACUT_CONF"
  fi
  dracut --force --kver "$HIB_KREL" >/dev/null 2>&1 && ok "initramfs of $HIB_KREL rebuilt" || bad "dracut failed for $HIB_KREL"
  # list once into a variable: "lsinitrd | grep -q" fails under pipefail when
  # grep stops early (lsinitrd then dies of SIGPIPE)
  local irlist; irlist=$(lsinitrd "/boot/initrd.img-$HIB_KREL" 2>/dev/null || true)
  # same rule as surface-ultra-gpu-fix: the NVIDIA driver in the initramfs is
  # only safe if its load guard (modprobe.d/00-surface-ultra-gpu-fix.conf) is in there too
  if grep -qE '/nvidia([-_](drm|modeset|uvm|peermem))?\.ko' <<<"$irlist"; then
    if grep -qF 'modprobe.d/00-surface-ultra-gpu-fix.conf' <<<"$irlist"; then
      ok "initramfs has the NVIDIA driver together with the GPU fix's load guard (safe)"
    else
      bad "the initramfs of $HIB_KREL has the NVIDIA driver but not the GPU fix's load guard: do not boot it"
    fi
  fi
  if grep -q 'systemd-hibernate-resume' <<<"$irlist"; then ok "initramfs has the resume code (systemd-hibernate-resume)"
  else bad "no systemd-hibernate-resume in the initramfs of $HIB_KREL"; fi

  echo "== 4/5 boot entry"
  backup "$CONF"
  cat > "$CONF" <<EOF
# Generated by $HERE/$PROG. Read by $GRUBD.
# Same parameters as the confirmed "Surface input fix" entry, plus resume.
SUIF_MAIN_KERNEL='/boot/vmlinuz-$HIB_KREL'
SUIF_MAIN_ARGS='$SUIF_MAIN_ARGS resume=UUID=$uuid resume_offset=$off'
SUIF_MAIN_STRIP='${SUIF_MAIN_STRIP:-}'
SUIF_TRIAL_KERNEL=''
SUIF_TRIAL_ARGS=''
SUIF_TRIAL_STRIP=''
EOF
  ok "wrote $CONF"
  write_grubd
  update-grub >/dev/null 2>&1 || die "update-grub failed"
  grep -q "\$menuentry_id_option '$ENTRY_ID'" /boot/grub/grub.cfg || die "the boot entry did not appear in grub.cfg"
  ok "boot entry '$ENTRY_ID' present"

  echo "== 5/5 one-time boot"
  grub-reboot "$ENTRY_ID" && ok "the NEXT boot (only) starts 'Ubuntu - Surface hibernate kernel'"
  echo
  echo "Next:"
  echo "  1. Save your work and restart. If the trial does not come up, hold the power"
  echo "     button to switch off and on: it boots your old kernel again."
  echo "  2. When the desktop is back:  bash $HERE/$PROG --status"
  echo "  3. Test (save work first!):  systemctl hibernate"
  echo "     It writes memory to disk and powers off. Press power: the menu shows the"
  echo "     OLD kernel as default -> pick 'Ubuntu - Surface hibernate kernel' to resume."
  echo "  4. If everything came back:   sudo bash $HERE/$PROG --make-default"
}

do_make_default() {
  need_root --make-default
  [[ -f $CONF ]] || die "run --install first"
  [[ $(uname -r) == "$HIB_KREL" ]] || die "boot the hibernate kernel and test 'systemctl hibernate' first"
  # shellcheck disable=SC1090
  local hargs; hargs=$(. "$CONF"; printf '%s' "$SUIF_MAIN_ARGS")
  # make the confirmed "Surface input fix" entry use the hibernate kernel
  backup "$SUIF_CONF"
  cp -a "$SUIF_CONF" "$STATE/surface-ultra-input-fix.before-make-default"
  sed -i -e "s|^SUIF_MAIN_KERNEL=.*|SUIF_MAIN_KERNEL='/boot/vmlinuz-$HIB_KREL'|" \
         -e "s|^SUIF_MAIN_ARGS=.*|SUIF_MAIN_ARGS='$hargs'|" "$SUIF_CONF"
  ok "the default 'Ubuntu - Surface input fix' entry now boots $HIB_KREL with resume"
  cat > "$POLKIT" <<'EOF'
// surface-fix (fix-hibernate.sh): let the local active desktop user hibernate
polkit.addRule(function(action, subject) {
    if ((action.id == "org.freedesktop.login1.hibernate" ||
         action.id == "org.freedesktop.login1.hibernate-multiple-sessions") &&
        subject.local && subject.active) {
        return polkit.Result.YES;
    }
});
EOF
  ok "installed $POLKIT"
  update-grub >/dev/null 2>&1 && ok "update-grub"
  info "the old kernel stays in the boot menu ('Advanced options', and the input-fix fallback)"
}

do_uninstall() {
  need_root --uninstall
  [[ $(uname -r) != "$HIB_KREL" ]] || die "boot the old kernel (7.0.0-1025-nvidia) first"
  if [[ -f $STATE/surface-ultra-input-fix.before-make-default ]]; then
    cp -a "$STATE/surface-ultra-input-fix.before-make-default" "$SUIF_CONF"; ok "restored $SUIF_CONF"
  fi
  rm -f "$GRUBD" "$CONF" "$DRACUT_CONF" "$POLKIT"
  swapoff "$SWAPFILE" 2>/dev/null || true
  if grep -qE "^$SWAPFILE[[:space:]]" /etc/fstab; then backup /etc/fstab; sed -i "\|^$SWAPFILE[[:space:]]|d" /etc/fstab; fi
  rm -f "$SWAPFILE"
  dpkg -r "linux-image-$HIB_KREL" "linux-headers-$HIB_KREL" 2>/dev/null || true
  rm -rf "$STATE"
  update-grub >/dev/null 2>&1 || true
  ok "removed the hibernate kernel, swap file, boot entry and settings"
}

case "${1:---status}" in
  --install|install) do_install ;;
  --make-default) do_make_default ;;
  --status|status) do_status ;;
  --uninstall|uninstall) do_uninstall ;;
  -h|--help) sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//' ;;
  *) die "unknown option $1 (see --help)" ;;
esac

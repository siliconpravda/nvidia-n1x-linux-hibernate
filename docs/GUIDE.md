# Guide: how the pieces fit together

This describes the set-up as it runs on the laptop, and the order in which to rebuild it. It is a
description of one working system, not an installer. Paths under `system/` and `scripts/` are the
files in this repository; the target path on the machine is given next to each.

## 1. What happens during one hibernate

1. logind (menu item, `systemctl hibernate`, or lid close) starts `systemd-hibernate.service`.
   A drop-in replaces its `ExecStart` with `/usr/local/sbin/surface-hibernate`
   (`scripts/production/surface-hibernate.sh`).
2. The script checks that the patched kernel and driver are running and refuses otherwise, so a
   wrong boot does not cost the session.
3. One long beep. Then, in a tested order: set the driver's hibernate mode parameters
   (`surface_hib_mode=1`, `surface_hib_bootmode=4`), unload the Wi-Fi driver, tell GRUB to boot the
   hibernate entry next, unbind the framebuffer console, arm the hardware watchdog (420 s), unload
   the kdump kernel, clear the kernel's ACPI FACS hardware signature (`modules/hibsig`), three short
   beeps, unbind the SoundWire controller.
4. `echo disk > /sys/power/state` with `/sys/power/disk = shutdown`. The kernel freezes user space,
   the patched nvidia driver saves what the firmware will lose (RPC record is already in memory;
   channel state, graphics context buffers, display carveout), the image is written and flushed,
   the machine powers off.
5. Power button. Firmware, GRUB, the same kernel. The kernel finds the image and restores it.
6. In the restored kernel: SMMU, GIC ITS and redistributor tables are re-programmed; the nvidia
   driver cold-boots a fresh GSP-RM firmware, sends `GSP_INIT`, replays the recorded RPCs minus the
   skip list, writes the saved GPU state back; nvidia-modeset resumes the display.
7. The script continues after `echo disk` returns: watchdog off, kdump back, Wi-Fi driver back,
   SoundWire re-bound and the session's audio manager restarted, system clock stepped from NTP.
   Result line in `/var/log/surface-hibernate.log`.

Beeps: one long = starting, three short = preparation done. Sound is not possible after the three
short beeps (the speaker bus is unbound and user space is frozen), and the machine is really off
about 40 s later.

## 2. Components and where they go

| Component | Source here | Installed as |
|---|---|---|
| Kernel with the platform fixes | `patches/linux-…-cumulative.patch` | a separate kernel flavour (`7.0.14-1025-nvidia-hib`) next to the stock one |
| `nvidia.ko`, `nvidia-modeset.ko` | `patches/nvidia-open-620.85.02-…-cumulative.patch` (current; 615.71.09 patch kept) | `/lib/modules/<ver>/updates/dkms/` (copied by hand over the DKMS build) |
| `snd-sof-mt8901.ko`, `xhci-plat-hcd.ko` | part of the kernel patch | module files of the patched kernel (xhci also in the initramfs) |
| `sbsa_gwdt.ko` | `modules/sbsa-keep` | replaces the stock watchdog module |
| `hibsig.ko` | `modules/hibsig` | `/usr/local/lib/surface-hibernate/hibsig.ko` |
| Entry script | `scripts/production/surface-hibernate.sh` | `/usr/local/sbin/surface-hibernate` |
| Beep helper, watchdog guard | `scripts/production/surface-hib-beep.sh`, `hib-wdt.py` | `/usr/local/lib/surface-hibernate/` |
| systemd drop-ins | `system/systemd-hibernate.service.d-…`, `system/nvidia-hibernate.service.d-…` | `/etc/systemd/system/<unit>.d/surface-hibernate.conf` |
| Driver parameters | `system/modprobe.d-surface-hib.conf` | `/etc/modprobe.d/surface-hib.conf` |
| polkit rule (Ubuntu hides hibernate by default) | `system/polkit-10-surface-hibernate.rules` | `/etc/polkit-1/rules.d/` |
| Lid close = hibernate | `system/logind.conf.d-10-lid-suspend.conf` | `/etc/systemd/logind.conf.d/` |
| GRUB entry `surface-hibernate` with `resume=` | `system/grub.d-12_surface_hibernate`, `system/etc-default-surface-hibernate` | `/etc/grub.d/`, `/etc/default/` |
| GNOME power-menu item | `system/gnome-shell-extension-surface-hibernate@local/` | `~/.local/share/gnome-shell/extensions/` |
| Beep switch | (empty file) | `/etc/surface-hibernate-beep`; delete it to silence the beeps |

## 3. Rebuilding it, in order

1. **Swap.** A swap file at least as large as RAM (62 GiB here), and `resume=UUID=<fs>` plus
   `resume_offset=<first physical block of the file>` on the kernel command line.
2. **Kernel.** Get the Ubuntu `linux-nvidia` source for 7.0.0-1025.26, apply the cumulative kernel
   patch, build it as its own flavour, install it next to the stock kernel, keep the stock GRUB
   entry.
3. **NVIDIA modules.** Unpack `open-gpu-kernel-modules-620.85.02`, apply the 620 cumulative patch
   (`patch -p1`), build against the new kernel (`make modules SYSSRC=/lib/modules/<ver>/build`),
   install all five modules (`nvidia`, `nvidia-modeset`, `nvidia-drm`, `nvidia-uvm`,
   `nvidia-peermem`) into `/lib/modules/<ver>/updates/dkms/` and run `depmod`. The user-space
   driver must be the matching 620.85.02. Ubuntu has no 620 packages yet, so it comes from NVIDIA's
   `.run`: purge the old `nvidia-*` packages, then run
   `nvidia-installer --silent --no-kernel-modules --no-install-libglvnd --systemd --no-x-check`.
   The `.run` does not ship Ubuntu's `modeset=1` / nouveau blacklist / udev rules /
   `nvidia-suspend-nofreeze` drop-ins; copy those over from the old packages before purging them.
   The 615.71.09 patch is still here for anyone on that driver.
4. **Helper modules.** `make -C /lib/modules/$(uname -r)/build M=$PWD modules` in `modules/hibsig`
   and `modules/sbsa-keep`.
5. **Configuration.** Install the files of section 2. Run `update-grub`, reload logind.
6. **First tests.** Use `scripts/test/hibernate-test-session.sh`, not the production path: it arms
   the watchdog, collects logs before and after, and prints `RESULT=PASS` or the reason. Start with
   Wi-Fi unloaded and no external devices. Move to `systemctl hibernate` only after several passes.

The exact commands used on the day are in `docs/raw/LOOP-lab-notebook.md`; search for the
iteration named in the patch file.

## 4. Driver parameters

Set in `/etc/modprobe.d/surface-hib.conf` or at run time under `/sys/module/nvidia/parameters/`.

| Parameter | Use |
|---|---|
| `surface_hib_mode` | 1 while a hibernate is in progress (set by the script, reset after) |
| `surface_hib_bootmode` | 4 = cold-boot a fresh GSP-RM with normal arguments at resume (set by the script) |
| `surface_hib_rpcrec` | record RM RPCs since boot for the replay |
| `surface_hib_recpm` | 1 = do not record controls sent on the suspend path |
| `surface_hib_chanstate` | save/restore channel RAMFC + USERD and graphics context buffers around the replay |
| `surface_hib_replayskip` | list of control commands left out of the replay (display modeset transactions) |
| `surface_hib_nocompr` | 1 = no GPU memory compression (load time) |
| `surface_hib_replaywatch`, `surface_hib_disptrace`, `surface_hib_widetrace`, `surface_hib_boottrace`, `surface_hib_dispregs`, `surface_hib_kickphase` | diagnostics |

## 5. When a resume fails

The machine either resets (watchdog) or boots fresh. Nothing on disk is damaged by that, but the
session is gone. Where to look, in this order:

1. `/var/log/surface-hibernate.log`: did the script refuse, abort, or reach `hibernate now`?
2. `journalctl -b | grep -i "PM: "`: was the image found (`Image not found`, signature mismatch)?
3. `scripts/debug/hibdbg-read.py --list`: kernel log of the failed cycle, kept in slots on disk by
   `modules/hibdbg` (it survives a reset).
4. `scripts/debug/hibefilog-read.sh`: the last kernel lines of the restored kernel, kept in EFI
   variables for the case where the disk is not reachable after restore.
5. `dmesg | grep -A45 BERT`: the firmware's error record after a hardware reset.
6. `scripts/debug/gsplog-dump.sh` and `gsplog-decode.py`: the GSP firmware's own log buffers.

## 6. Going back

Boot the stock GRUB entry. Remove the drop-ins, the polkit rule, the logind file and the modprobe
file, run `update-grub`, and let DKMS rebuild the stock NVIDIA modules. The hibernate kernel can
stay installed; nothing uses it unless its GRUB entry is chosen.

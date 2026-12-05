# Notice

## Licences

- `patches/linux-*` and the kernel parts of `patches/incremental/` modify files of the Linux kernel
  and are under GPL-2.0, like those files.
- `patches/nvidia-open-*` and the NVIDIA parts of `patches/incremental/` modify files of NVIDIA's
  `open-gpu-kernel-modules`, published by NVIDIA under a dual MIT/GPL-2.0 licence. The patches keep
  that licence.
- `modules/` are Linux kernel modules and carry `SPDX-License-Identifier: GPL-2.0`.
  `modules/sbsa-keep/sbsa_gwdt.c` is the upstream kernel driver with the change in
  `patches/sbsa_gwdt-keep-running-across-hibernation.patch`.
- `scripts/` and `system/` are under the MIT licence (file `LICENSE`), except
  `scripts/other-fixes/`, which keeps whatever licence notes its files carry.
- `docs/` and the `README.md` files are under Creative Commons Attribution 4.0 International
  (CC-BY-4.0, https://creativecommons.org/licenses/by/4.0/).

## Reverse engineering

The firmware analysis was done for interoperability: to make hardware the owner bought work under
Linux with the vendor's own firmware. This repository contains no vendor binaries, no disassembly
listings and no files taken from the Windows installation. Function offsets, register addresses and
status codes are quoted where they are needed to make a finding checkable.

## Trademarks

Microsoft, Surface, NVIDIA, MediaTek, Ubuntu and GNOME are trademarks of their owners. This project
is not affiliated with or endorsed by any of them.

## No warranty

Everything here is provided as is. Kernel and driver patches of this kind can lose data. Test on a
machine you can afford to reinstall.

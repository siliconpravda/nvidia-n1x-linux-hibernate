# Fable 5.2 reverse engineering the NVIDIA driver to fix Linux hibernate on the Microsoft Surface Laptop Ultra (NVIDIA RTX Spark N1X): DONE

**Waking a GPU that forgets everything.** The real record of an AI agent (Claude Fable 5.2
in Claude Code) reverse engineering the NVIDIA GPU firmware's resume path and patching the open
NVIDIA driver and the Linux kernel until hibernate worked on an ARM64 Surface laptop: 100 autonomous
iterations over three days, directed by the laptop's owner.

This repository documents how hibernate (suspend to disk) was made to work on Linux on an ARM64
Surface laptop with the NVIDIA N1X SoC and its integrated GB20B GPU, a machine on which it did not
work at all.

## The goal

The laptop's only working sleep mode under Linux was suspend-to-idle. In that mode the machine
stays powered, drains the battery and gets hot in a closed bag. The owner wanted what Windows on
the same hardware has: close the lid, the machine writes its memory to disk and **switches off
completely**, and when it is switched on again everything is exactly where it was.

"Works" was defined strictly, as a test that either passes or fails:

1. **The whole desktop session survives.** Same GNOME Shell process, same windows, terminals and
   running programs, including programs that use the GPU. A fresh login after resume does not count.
2. **The hardware works afterwards**: GPU (no driver errors), internal display, Wi-Fi, USB, audio,
   NVMe.
3. **It can be repeated**: several hibernate cycles in one boot, and two passes in a row before
   anything is called done.
4. **It is usable by a normal user**: `systemctl hibernate`, an item in the GNOME power menu, and
   lid close, with a real power-off and no test scaffolding.

## Where it started

Out of the box none of this worked. Ubuntu hides hibernate by default, and forcing it failed
in a different way at every layer: at first no image could be written with the desktop running;
then the restored kernel could not reach its own disk; then the GPU, whose firmware keeps no state
across a power cycle, was dead in a kernel that still believed it had thousands of live objects in
it. At one point (iteration 24) the work was stopped with the conclusion "blocked by the GPU
firmware, cannot be fixed from Linux". That conclusion was wrong, and it was the owner who refused
to accept it.

## What was achieved

- **All four goals are met.** Closing the lid, the power-menu item and `systemctl hibernate` each
  write the image and switch the machine off. The power button brings back the same session.
- **Verified on the real use case**: the last test was a lid close followed by about 2.5 hours
  powered off; the same desktop, the same terminals and the still-running AI agent session came
  back.
- **The causes are understood, not just worked around.** More than ten separate defects were found and
  fixed or bypassed, in the kernel's SMMU and interrupt-controller code, the USB and audio platform
  drivers, and above all the NVIDIA driver, which now boots a fresh GPU firmware from the restored
  kernel and replays into it everything the old firmware had been told.
- **The firmware side is documented.** What the GPU firmware does and does not preserve across S4,
  why a cold `GSP_INIT` from a restored kernel failed, and a partial comparison with the Windows
  driver package are written down with their evidence, so that driver and kernel developers can
  check and reuse them.
- **The tooling is included**: a firmware log decoder, kernel log capture that survives a failed
  resume, display register tracing, and the test harness.

What was *not* achieved is listed under [Known limits](#known-limits). The main ones: it is one
machine and one driver version, GPU memory compression had to be switched off, and the patches are
research code.

## The reverse engineering

NVIDIA's kernel driver is open source, so most of the fix is ordinary patches to it. The GPU
firmware (GSP-RM) is not, and the driver's hibernate failure was decided inside it. So the parts
of the firmware that matter for hibernate were reverse engineered, and the hardware was traced
live where code could not be read.

What was worked out, with the evidence in [docs/REVERSE-ENGINEERING.md](docs/REVERSE-ENGINEERING.md):

- **Suspend saves nothing on this chip.** The firmware's save/restore buffer stays empty and the
  resume command never succeeds, with two driver generations and after a real power cycle.
- **After the power cycle a fresh firmware is waiting for a cold start**, at a known place in its
  init loop, while the restored kernel waits for a resume that will never come.
- **Why a cold start from a restored kernel was refused** (status `0x40`): the kernel had freed a
  microcode image the firmware asks for again. Found by following the status code back through
  the firmware to two missing stores.
- **What the firmware must be told again, and what it must not**: the full RPC record minus
  suspend-path controls, minus display modeset transactions, plus state that is in no RPC at all.
- **Why the display hung in half the resumes**: two replayed modeset transactions left the display
  state machine between two supervisor stages. Found by tracing which replayed RPC changed which
  register.
- **Windows, partially**: the Windows driver package on the same machine uses the same boot code
  byte for byte and does resume from S4. How it does so was not determined.

So that others can check and continue this work, the repository includes:

| | |
|---|---|
| [tools/firmware-analysis/](tools/firmware-analysis/) | the scripts and a step-by-step recipe to rebuild the firmware disassembly from NVIDIA's public driver package, so the addresses in the report can be looked up directly |
| [data/display-traces/](data/display-traces/) | display register traces of good and hung resumes and of normal boots |
| [scripts/debug/](scripts/debug/) | firmware log dump and decoder, and kernel log capture that survives a reset |

Honest scope: this is **not** a full reverse engineering of the firmware. It covers the unload,
boot, init and display paths that hibernate touches. The chip's early boot code is encrypted and
was not read. The firmware itself, disassembly listings and Windows files are not in this
repository, because they are not ours to publish; the recipe above produces them from files you
already have.

## How it was done

The work ran as an autonomous loop between 2026-12-03 and 2026-12-05. An AI coding agent (Claude
Code) changed kernel and driver code, started a hibernate test, and after each reboot a new session
read the notes of the previous one and continued. Most tests ended in a reset, so the notes and the
logs that survive a reset were the only memory. The owner was mostly not at the keyboard, but
steered the loop with a small number of instructions that changed its course (see
[docs/HISTORY.md](docs/HISTORY.md), "The owner's guidance").

In numbers: 100 loop iterations in about 44 hours of calendar time, 67 full hibernate test cycles
(32 passed, 35 did not; the first 20 all failed), 33 patches (about half of them diagnostics or
later replaced), six kernel rebuilds. The counting rules are in docs/HISTORY.md.

> **Status: research result, not a product.** It works on one machine with one software stack.
> The patches contain debug code and one machine-specific workaround. Nothing here has been reviewed
> by NVIDIA, Microsoft, MediaTek or kernel maintainers. If you try it, expect to lose a session or
> two, and keep a way to boot your stock kernel.

## Result at a glance

| | |
|---|---|
| Machine | Microsoft Surface Laptop Ultra (SKU `Surface_Laptop_Ultra_2115`), ARM64, 20 CPU cores, 64 GB RAM class (60 GiB visible), NVIDIA N1X SoC |
| GPU | NVIDIA RTX Spark N1X (6144-core Blackwell RTX GPU), chip name GB20B, PCI ID `10de:2e03`, integrated ("zero framebuffer": no dedicated video memory) |
| Software | Ubuntu, kernel 7.0.14 (`linux-nvidia` 7.0.0-1025.26), NVIDIA open kernel modules 620.85.02 (earlier 615.71.09), GNOME on Wayland |
| What works | `systemctl hibernate`, GNOME power-menu item, lid close; real power-off; resume with the same desktop session, GPU clients (3D, compositor), Wi-Fi, USB, audio; several cycles in one boot |
| Measured | image write about 6 s for 6.7 GB (1.9 GB after compression); a 2.5 hour power-off resumed correctly |
| Known limits | see [Known limits](#known-limits) |

## Why it did not work before (short version)

Hibernate on this machine fails for a stack of independent reasons. Each one hid the next.

1. **Platform state is lost over the power cycle and Linux did not put it back**: the SMMUv3
   configuration, the GICv3 ITS tables and the per-CPU redistributor LPI table pointers (so NVMe
   lost its MSIs after restore and all disk I/O hung), the audio DSP power controller's knowledge
   of its devices, the USB PHY set-up.
2. **The GPU firmware keeps nothing across S4.** The GSP-RM firmware has no state-preserving
   suspend for this chip: after the power cycle there is a fresh firmware waiting for a cold
   `GSP_INIT`, while the restored kernel driver believes it has thousands of live objects in it.
3. **Cold-booting a fresh GSP-RM from a restored kernel needs things the driver had thrown away**
   (the `GSP_INIT` input buffer, the external ucode image) and must not take the firmware's own
   power-management resume path.
4. **The firmware then has to be told everything again.** The driver now records every RM RPC since
   boot and replays the record into the fresh firmware (about 1700 RPCs in 0.4 s). Some things must
   not be replayed (controls sent on the suspend path, display modeset transactions), and some
   state is not in any RPC and has to be saved and restored by the kernel (channel RAMFC/USERD,
   graphics context buffers, the display carveout).
5. **Details that only show in a live desktop**: a display state machine left half-way by replayed
   modeset controls (a hang in about half the resumes until the cause was found), textures damaged
   in 8x8 blocks because the firmware zeroes the memory-compression tag store.

The long version, with the evidence and the wrong turns, is in [docs/HISTORY.md](docs/HISTORY.md)
and [docs/REVERSE-ENGINEERING.md](docs/REVERSE-ENGINEERING.md).

## What is in this repository

| Path | Content |
|---|---|
| [docs/HISTORY.md](docs/HISTORY.md) | the 100 iterations as a narrative: symptom, hypothesis, test, finding, fix, and what was wrong; how the autonomous loop worked; the owner's guidance; open items |
| [docs/REVERSE-ENGINEERING.md](docs/REVERSE-ENGINEERING.md) | what was learned about the GSP-RM firmware, the display engine and the platform, how it was learned, the partial look at the Windows driver package, and open questions |
| [docs/GUIDE.md](docs/GUIDE.md) | how the pieces fit together on the running system and how to reproduce the set-up |
| [docs/raw/](docs/raw/) | the unedited lab notebook (`LOOP-lab-notebook.md`, 350 KB) and the short firmware findings note, with personal identifiers removed |
| [patches/](patches/) | cumulative patches for the kernel and the NVIDIA open modules, plus the 33 incremental patches as written |
| [modules/](modules/) | small out-of-tree helper modules: `hibsig`, `hibdbg`, `offdiag`, `sbsa-keep` |
| [scripts/production/](scripts/production/) | the hibernate entry script used by systemd, the beep helper, the watchdog guard |
| [scripts/test/](scripts/test/) | the test harness used by the loop |
| [scripts/debug/](scripts/debug/) | GSP firmware log dump + decoder, on-disk and EFI-variable kernel log readers, register reader |
| [scripts/autoloop/](scripts/autoloop/) | the launcher and prompt of the autonomous loop |
| [scripts/other-fixes/](scripts/other-fixes/) | earlier, separate fixes for the same laptop (audio, camera, keyboard backlight, mic-mute key, lid); included as they are, not documented here |
| [tools/firmware-analysis/](tools/firmware-analysis/) | scripts and recipe to reproduce the firmware disassembly; helper scripts for the Windows driver |
| [data/display-traces/](data/display-traces/) | display register traces (our own measurements) |
| [system/](system/) | the configuration files installed on the system (systemd drop-ins, logind, polkit, modprobe, GRUB generator, GNOME Shell extension) |

## What is deliberately not here

- No firmware binaries, no firmware disassembly, no files from the Windows partition, no keys.
  The reverse-engineering document describes findings and methods only.
- No built kernel or module binaries.
- No personal data. User name, host name, MAC address, file-system and GPU UUIDs were replaced by
  placeholders such as `<repo>`, `$HOME`, `<ROOT-FS-UUID>`.

## Known limits

- One machine, one kernel. The work was done on driver 615.71.09; on 2026-12-07 the patches
  were ported to 620.85.02 (`patches/nvidia-open-620.85.02-…-cumulative.patch`), which is the
  driver installed now. 620 has passed two real power-off cycles so far, fewer than 615.
- Driver 620 registers its own backlight device (`nvidia_0`, PWM) and puts the internal panel back
  in PWM mode (DPCD 0x721 bit 7 cleared). A brightness tool that drives the panel through its
  luminance registers then has no effect and the screen stays at full brightness. Our brightness
  daemon (`scripts/other-fixes/brightd.py`) now checks that bit every 5 s and sets it again (the small backlight-class module it loads, `suf_backlight`, is not included).
- The replay skip list (`system/modprobe.d-surface-hib.conf`) names display controls seen on this
  laptop's internal panel. Other display set-ups will need their own list or a general rule.
- GPU memory compression is switched off (`surface_hib_nocompr=1`) to avoid damaged textures after
  resume. That the firmware zeroes the compression tag store is an inference from the driver source;
  the workaround was checked with one partial screenshot and the owner's own observation. The proper fix (saving and restoring the compression tag store, or re-uploading) is open.
- The modules are installed by hand. A DKMS rebuild or a driver or kernel update replaces them.
- The laptop stays busy for about 40 s between the "preparation done" beeps and the real
  power-off. About 15 s of that are the image write; the rest is in the device shutdown / firmware
  power-off phase and was not analysed (`modules/offdiag` was written to measure it).
- One unexplained early-restore death in about a dozen cycles with USB kept bound (iteration 95),
  never reproduced.
- The system clock does not advance while powered off (no usable RTC under Linux here); the
  hibernate script steps it from NTP after resume.

## Credits and licence

The work was directed and tested by the owner of the laptop and carried out by Claude Code
(Anthropic). Patches keep the licence of the files they modify (Linux: GPL-2.0; NVIDIA
open-gpu-kernel-modules: MIT/GPL-2.0). Kernel modules in `modules/` are GPL-2.0. Scripts and
configuration are MIT ([LICENSE](LICENSE)); documents are CC-BY-4.0. Details in
[NOTICE.md](NOTICE.md).

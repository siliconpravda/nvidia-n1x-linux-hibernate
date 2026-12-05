# Reverse-engineering notes: hibernate (S4) on the Surface Laptop with the NVIDIA N1X SoC

This document collects what was learned about firmware and hardware behaviour while
making Linux hibernate work on a Microsoft Surface Laptop (ARM64, NVIDIA "N1X" SoC,
integrated Blackwell-class GPU "GB20B", Ubuntu kernel 7.0.14-1025-nvidia, NVIDIA open
kernel modules 615.71.09, with 620.85.02 used for comparison).

The work was done by the owner of the machine and an AI coding agent in 100 logged
iterations between 2026-12-03 and 2026-12-05. The source of every statement below is
the lab notebook of that work (`fix/autoloop/LOOP.md`), the firmware notes
(`fix/src/fwre/*.md`, `fix/src/winfw/*.md`) and the patch files (`fix/00NN-*.patch`).

How to read the confidence labels:

- **Proven** means the notebook has a direct observation for it (a log line, a
  register value, a disassembled code path, a test that passed or failed).
- **Likely**, **guess**, **inference**, **unproven**, **not determined** are used
  exactly where the notebook uses them. They were not upgraded for this write-up.
- Where the notebook corrected itself, both the first reading and the correction are
  given. Some early conclusions were wrong, and the corrections are part of the result.

Addresses are those of the 615.71.09 GSP-RM image (text loaded at virtual address
`0x1000000`, data at `0x4000000`) unless marked otherwise. Status codes are NVIDIA RM
status values as they appear in kernel logs (for example `0x65` = timeout,
`0x40`, `0x57` = object not found, `0x1f` = invalid argument, `0x55` = not ready).

---

## 1. Scope, method and ground rules

### 1.1 What was analysed

| Object | Version | How |
|---|---|---|
| GSP firmware image shipped with the Linux driver (`gsp_ga10x.bin`) | 615.71.09, 620.73.04, 620.85.02 | static: carved into parts, RISC-V disassembly of the GSP-RM task and the libos init task |
| GSP-FMC for GB20B (inside `nvidia.ko` as a bindata archive) | 615.71.09, 615.78.08, 620.73.04, 620.85.02 | only size, entropy and SHA-1: it is encrypted |
| NVIDIA open kernel module source | 615.71.09, 615.78.08, 620.85.02 | reading and patching |
| Windows display driver package found on the machine | 32.0.16.1630 and 32.0.16.1742 | static, partial: the ARM64 kernel driver and its GSP image |
| Windows event log, registry hive, INF files | as found | read-only parsing |
| Running GSP firmware | 615.71.09 | reading its log buffers from RAM |
| GPU display engine | live | read-only BAR0 register dumps and high-rate change traces |
| Platform (GIC, SMMU, power controller, xHCI, ACPI tables) | live | kernel logs, small patches with diagnostics |

### 1.2 Tools

- `riscv64-linux-gnu-objdump -D -b binary -m riscv:rv64 --adjust-vma=0x1000000` for
  the firmware tasks, plain `objdump` for the ARM64 Windows driver.
- Small Python scripts (described in section 2.1 and 3.1) to carve the image, split
  it, find tables and search for constants.
- Small read-only kernel modules and user-space programs written for the purpose
  (section 8).
- `dislocker` in read-only mode plus a read-only loop mount for the Windows volume
  (`fix/win-mount-ro.sh`). The owner unlocked the volume and authorized read-only
  access. Nothing was written to, repaired on, or resized on the Windows partitions.
- `python-evtx` and `python-registry` for the Windows event log and the SYSTEM hive.

### 1.3 What is deliberately not included

- No firmware binaries, no carved ELF files, no extracted images.
- No disassembly listings. Function addresses, offsets, constants and short
  descriptions of what a code path does are given so that others can find the same
  place in their own copy.
- No Windows files (driver, INF, catalog, string dumps, registry exports).
- No key material. The volume recovery key was stored by the owner in a root-only
  file; neither the key nor that file is part of this release.
- No machine identifiers (serial numbers, UUIDs, MAC addresses, host name).

### 1.4 Limits of the method

- The GSP-FMC (the first-stage firmware that contains the ACR partition) is
  encrypted. Everything that happens inside it is known only from its effects.
- No log format strings ship with the driver (no `gsp_log_*.bin` on the system), so
  firmware log records are mapped to code by address, not by text.
- Most numbers come from one machine and often from one or two runs. Sample sizes are
  given where the notebook has them.

---

## 2. GSP-RM firmware findings

### 2.1 Image layout and how it was carved

`gsp_ga10x.bin` is an ELF64 file. The firmware is in its section `.fwimage`.

1. `carve.py` parses the ELF section headers, writes the `.fwimage` section to a
   file, then searches that file for embedded ELF headers and prints the entry point
   and program headers of each one.
2. `split.py` cuts the image at every embedded ELF header into a head part and one
   file per embedded ELF.
3. `ptrtab.py` scans a file for runs of 64-bit values that fall into the libos kernel
   address range (`0xffffffff92fff000`..`0xffffffff93020000`). A run of at least 12
   such pointers is a table. This is how the libos system-call table was found.
4. `findexp.py` searches for a 32-bit constant (for example an RM control command
   number) at 4-byte alignment and prints the surrounding 64-bit words. This is how
   the handler of a given RM control was located through the NVOC export table.
5. `bindata.py` rebuilds a bindata blob from the generated C source of the open
   driver (the arrays of 64-bit literals), prints its SHA-1 and the byte entropy of
   every 16 KiB block. This is how the GSP-FMC blobs were compared and found to be
   encrypted.

Layout of the 615.71.09 image (notebook label: verified):

| Offset in `.fwimage` | Content |
|---|---|
| `0x0` | libos v3.1.0 bootloader, file table at `0x69000` |
| `0x6a000` .. `0x192000` | seven libos kernels, one per chip family (order: ga10x, gh100, gb10x, gb10y, gb20x, gb20y, gr10x), text at `0xffffffff92fff000` |
| `0x1c6000`, `0x1d1000` | two small tasks; the one at `0x1d1000` is the libos init task |
| `0x1dd000` | GSP-RM task, text at `0x1000000`, data file offset `0xed2000`, data at `0x4000000` |
| `0x125f000`, `0x1314000` | two more tasks |

`.fwimage` is file range `0x40`..`0x19be040` in 615.71.09. In 620.85.02 the GSP-RM
task is at image offset `0x1e5000`.

Facts about the parts:

- **The GSP-RM task is plain RV64 code, not encrypted** (proven: it disassembles and
  the code matches the open source structure).
- **The GSP-FMC for GB20B is encrypted** (284232 bytes, entropy 8.0). Its SHA-1 is
  the same in 615.71.09 and 615.78.08, and a different value that is the same in
  620.73.04 and 620.85.02.
- The libos system-call table has 36 entries. Entry 31 is the "processor suspend"
  hand-over: it quiesces, then makes an SBI vendor call (extension `0x090001EB`,
  function 0) that switches partition. No address travels in registers and there is
  no chip or mode check in it. Mode 1 and mode 4 (see below) are not distinguished by
  libos at all.

Firmware log call sites carry a constant of the form `0x20xxxxxx` (an offset into the
logging metadata section). That constant is the key that links a log record read from
RAM to a call site in the disassembly (section 8.1).

### 2.2 The suspend path inside GSP-RM

All of this is static analysis, cross-checked against runtime logs where noted.

- `GSP_SUSPEND` handler (`0x1ac1540`): decodes the RPC flags word into GPU property
  bytes. Bit 0 sets "in PM code path" (property byte 1731). A level of 7 sets "in
  hibernate" (byte 1730); any other level sets "in standby" (byte 1729).
  The two notes differ on which bits give level 7: the notebook entry of iteration 28
  says flag bit 2 (hibernate), the later note `re32_findings.md` says bits 1 and 2
  together (which also set property bytes 1804 and 1826). Not reconciled.
- `FBSR_INIT` handler (`0x1364d90`, control `0x20800ac2`): only records the system
  memory handle and the SR meta address. It copies no data. On GB20B it requires a
  valid client and memory handle; without one it returns `0x57`.
- Unload mode function (`0x1ba19b4`): returns, from property bytes only,
  mode 0 (not a PM transition), mode 2, mode 1 (`SR_SUSPEND`, state is expected to be
  saved through the SR meta and a radix3 buffer) or mode 4 (WPR stays in system
  memory, nothing exported). Hibernate (level 7) gives mode 1; standby gives mode 4.
  Note on numbering: the kernel-side notes call the same standby mode
  `SR_WITH_WPR_IN_SYSMEM` with value 3. The notes do not reconcile the two numbers.
- The task main function (`0x1add492`) calls the mode function at `0x1add628`, then at
  `0x1add6a4` writes a small record `{command 4, mode, SR meta address (only for
  mode 1)}` into a buffer shared with the layer below, then calls libos system call 31.
  (An early note called `0x1add492` "the unload function". The notebook later
  corrected this: it is the task main, which runs init, the RPC loop and the unload.)
- The magic number of the SR meta structure does not occur anywhere in the 615 or
  620.85 images. GSP-RM never writes or checks the "internal" part of the SR meta.
- No registry key or property in GSP-RM gates "save state on hibernate". The keys on
  this path (`RmFbsrPagedDMA`, `RmFbsrFileMode`, `RmFbsrWDDMMode`) only choose a save
  method.
- 620.85.02 is the same on every one of these points (global object base `0x41843e0`
  instead of `0x4194810`).

Open detail: property byte 1760 forces mode 1 and is also tested in the `FBSR_INIT`
handler. The iteration 28 notebook entry reads it as `SC7_SUPPORTED`. The later notes
`re32_findings.md` and `re34_findings.md` say its identity is **not determined**
(set in an init path, not by an RPC flag). These two statements contradict each other.

### 2.3 "SR saves nothing"

**Finding (proven by measurement, cause not visible):** on this chip a hibernate-type
GSP unload leaves the save buffer empty.

Evidence, same result in every run:

| Driver and firmware | `FBSR_INIT` | Unload | SR meta "internal" words | SR buffer | WPR readable by CPU | `SR_RESUME` boot |
|---|---|---|---|---|---|---|
| 615.71.09 | `0x0` | mode 1, 0.38 s | 0 of 32 nonzero | 84 of 41844 pages nonzero (page tables only) | no, all zero | lockdown never released, `0x65` |
| 620.85.02 | `0x0` | mode 1, 0.05 s | 0 of 32 nonzero | 100 of 49956 pages nonzero (page tables only) | no, all zero | lockdown never released, `0x65` |

- The suspend takes the same time in standby mode (389 ms) and hibernate mode
  (405 ms). No copy of the roughly 163 MiB of state happens.
- The stock driver does not send `FBSR_INIT` at all on this chip (zero-FB chips
  return early). The patched driver sends it with a system memory object and gets
  `0x0`; the first attempt without that object got `0x57`. Sending it changes nothing
  in the result above.
- At the failed `SR_RESUME` boot: RISC-V core active, FMC error register 0, both
  mailboxes 0. The FMC runs, reports no error and never releases lockdown.
- The same happens after a real power cycle with UEFI re-initialisation (first real
  hibernate with this code: SR buffer identical before and after the image restore,
  still empty; lockdown timeout `0x65`).
- During the `SR_RESUME` attempt no firmware log buffer receives a single new record
  (put counters unchanged 8 s and 13 s after the timeout). Notebook reading: the
  FMC/ACR never starts GSP-RM on `SR_RESUME`.

Where the decision is made: the firmware log shows the unload reaching its hand-over
cleanly. The record logged right before the shared-buffer block and the record logged
at the partition hand-over are 72 µs apart, with no error record between them. So the
"save nothing" behaviour is **not a fault in the readable GSP-RM task**; it is decided
by the inputs from the host driver or inside the encrypted FMC/ACR partition.

Correction history worth knowing:

- `re32_findings.md` concluded that no code in GSP-RM writes the pointer to the shared
  command buffer (object field +504), so the ACR might never be told about the mode.
  This was **wrong as a conclusion**. The whole 656-byte object is received in one
  message from the libos init task at task start (`0x1afac58`), and the init task maps
  the two buffers when the FMC gives nonzero sizes. The running firmware's init log
  shows both mappings. So the pointer is valid on GB20B and the ACR does get
  `{command 4, mode, SR meta address}`.
- Bit 0 of object field +608 gates two extra commands (9 and 5) before the hand-over.
  These are libos port messages inside the partition (system calls 0 and 1), not the
  partition switch. Whether that bit is set at run time is **not determined**: the log
  is consistent with "skipped" and with "ran without error". The meaning of the bit is
  **not determined** (the note's structural reading: "a cooperating security/ACR
  service is present").
- An early notebook status said "the signed firmware does not support `SR_RESUME` on
  this chip, cannot be patched" and stopped the work as a firmware blocker. That stop
  was later called wrong in the notebook: Windows resumes from S4 with the same FMC
  (section 3).

What NVIDIA's own source says (620.85.02), as recorded in the notes:

- For zero-FB chips with SC7 support (GB10B/GB10C only) the WPR stays in protected
  system memory and no radix3 save buffer is needed.
- `gpuRequiresCbcSrScrub_GB20B` has the comment "Hibernate (S4) resume: full
  power-off, GPU state not preserved" and sets a scrub flag in the FMC boot
  parameters. So the source does expect a hibernate resume to happen on GB20B.
- The notebook calls this an **open contradiction**: the source says a hibernate
  resume boots GSP through `SR_RESUME` after a full power-off, but nothing readable
  puts the GSP-RM state anywhere that survives a power-off.

### 2.4 Standby mode after a real reset = cold GSP-RM waiting for `GSP_INIT`

The standby path (unload with WPR kept in system memory, boot in the matching mode)
works live, without power loss. The state stays in the WPR carveout (362 MiB), which
the CPU reads as all zeros before, during and after the unload (22 samples in one
test), and which is not in the UEFI memory map, so no OS saves it.

**Finding (proven, one decisive run plus one repeat):** after a real reset, a boot in
the standby resume mode does get lockdown release and a running GSP-RM. But the kernel
then times out waiting for "resume done" (`0x65` after 46 s).

The core dump printed at the timeout shows the GSP program counter at
`0x1ad29b4`/`0x1ad29b8`, called through `0x1add5b2`. That is the GSP-RM init function
(`0x1ad11b8`) in its loop at `0x1ad193e`: it polls the command queue, gets "nothing to
do", waits and retries. The message it wants has id `0x10001`, which is `GSP_INIT`.

So after a real reset the FMC boots GSP-RM **cold**, whatever boot mode was asked for.
GSP-RM waits for `GSP_INIT` from the kernel while the kernel waits for "resume done"
from GSP-RM. It is a deadlock, not a dead chip.

Summary sentence from the notebook: no GSP state survives S4 on this chip in any mode
(the SR path saves nothing; the standby state lives in the unreadable WPR), but the
chip and firmware are bootable from inside the restored kernel.

Other reset experiments that did not help:

- A PCI function-level reset before the resume makes all GPU MMIO read `0xffffffff`.
  It is not a usable reset on this integrated GPU.
- The ACPI power resource of the GPU device is not GPU power. The device has no
  `_PS0`/`_PS3`, and its only `_PR0` is the rail of the touch and LCD panel. A module
  that used it to "simulate a power cut" (`fix/src/gpucut`) produced nothing like a
  real resume and was retired.

### 2.5 Boot modes tried from the restored kernel

The patched driver has a parameter `surface_hib_bootmode` for the GSP boot on a
hibernate resume:

| Value | Meaning | Result |
|---|---|---|
| 0 | vendor behaviour: `SR_RESUME` | lockdown never released, `0x65` |
| 1 | boot as "WPR in system memory" after a hibernate-type unload (live test only) | lockdown released, no "resume done", `0x65` |
| 2 | `SR_RESUME`, then one retry as mode 1 | fallback not reached in the test |
| 3 | after the non-normal boot do not wait for "resume done": re-create the command queue, link the status queue, send `GSP_INIT` | see 2.6 |
| 4 | "cold-normal": normal GSP arguments, normal boot mode, then the mode 3 steps | works, with the fix of 2.7 |

### 2.6 The PM-transition argument flag and the first `0x40`

With boot mode 3, `GSP_INIT` reached the cold GSP-RM and it answered `0x40` after
0.9 s. Then the core was dead.

Two driver bugs had to be removed first, both in the new code and not in firmware:

- `GSP_INIT` was at first never sent (kernel status `0x9e`): the driver frees the
  `GSP_INIT` input (encoded system info and packed registry) at the end of the first
  boot. Patch 0008 builds it again.
- The restored kernel's NVMe had lost its interrupts, so no log reached the disk
  (section 7.1).

The firmware log then showed a chain of nine asserts 0.67 s after start. The first is
at `0x100df12` in function `0x100ddac`, which returns `0x40`. The call chain goes
through the engine state-init loop back to the `GSP_INIT` function.

The notebook's reading at that point (iteration 46): the cold GSP-RM does not run like
a first boot. The init task logs a different stack mapping, and the `GSP_INIT` handler
is called from the task main instead of the RPC loop. On the kernel side the resume
code fills the GSP arguments with the "in PM transition" flag plus old level and
flags, and without the "stack in dmem" flag. The FMC arguments are identical for a
normal boot and for the standby resume mode. So the argument flag is the only thing
that tells a fresh GSP-RM "this is a resume", and with it GSP-RM takes its restore
path on data that is not there.

Patch 0010 (boot mode 4) therefore fills the arguments as for a first boot and uses
the normal boot mode.

**Important:** boot mode 4 alone did **not** fix the `0x40`. Four more runs with
boot mode 4 still returned `0x40` (after 0.41 s where the time was logged; three of them
left no firmware log). In the run that did leave one, the cold boot looked like a
first boot (handler called from the RPC loop, normal stack mapping),
and the first assert was the same one. The real cause is in 2.7. So the PM-transition
flag is a real difference between the two boots, but the notebook's first statement
that the `0x40` came "only because" of it was not confirmed by the test.

### 2.7 External bindata: the root cause of `GSP_INIT` = `0x40`

**Finding (proven: code path, kernel source and a passing test).**

- Function `0x100ddac` is the firmware's bindata acquire. For an entry whose flags
  have bit 2 set, the data must be loaded through a callback (function pointer at
  global `0x41ae418`, context at `0x41ae410`). If the callback is NULL, it logs,
  asserts and returns `0x40`.
- Both globals are zero in the image. They are set at `0x1ad1530`/`0x1ad1540` inside
  the `GSP_INIT` function (`0x1ad11b8`). (An earlier note said there was no store to
  them; that note was wrong.)
- The stores only run when two fields of the GSP arguments structure (magic
  `0x20505347`, 184 bytes) are nonzero: offsets +152 and +160, the radix3 address and
  size of the external bindata. If they are zero, the code jumps past the registration
  without any message.
- When they are nonzero, a radix3 walker (`0x1addc30`) checks a header (version 1,
  1293 entries of 24 bytes) and registers the reader `0x1ad6d2e`.
- On the kernel side the external bindata is a radix3 copy of `ucodes_ga10x.bin`
  (about 58 MB). The driver frees it right after the first `GSP_INIT`. At resume the
  arguments therefore carry address 0 and size 0, and the fresh GSP-RM cannot load any
  external microcode.

Fix (patch 0013): on zero-FB chips the driver keeps that buffer. It is normal RAM, so
it travels in the hibernation image at the same physical address. Result in the next
run: `GSP_INIT` status `0x0`.

### 2.8 Why a fresh GSP-RM must be cold-initialised and then refilled

After `GSP_INIT` returned `0x0`, the fresh GSP-RM had none of the kernel RM's objects:
the PM state load failed with `0x40`, display allocations failed with `0x33`, and the
modeset resume code crashed. The kernel RM, the display driver and every user-space
client still held handles for objects that no longer existed in the firmware.

This is the reason for the record and replay design in section 4.

---

## 3. Windows side (partial)

**This part is partial.** The analysis was time-boxed and stopped early. The main
question (which path Windows really takes at S4 on this machine) is not answered.

### 3.1 What was looked at

- Two display driver packages from the driver store: 32.0.16.1630 (GSP 615.53) and
  32.0.16.1742 (GSP 615.78.05), each with the kernel driver, GSP image, microcode
  file, INF and catalog.
- The ARM64 kernel driver of 1742, statically, with a small helper script
  (`re32w_tool.py`: PE section parsing, function lookup through the exception table,
  cross-references, constant search, caller search; `re34w_tool.py` adds scans for
  byte loads and stores at a given structure offset). Functions were matched to the
  open source 615.78.08 by code shape and constants.
- The GSP image of 1742, carved with the same tools as the Linux one, and the unload
  path of its GSP-RM task disassembled.
- The INF and the GPU class key in the SYSTEM registry hive.
- The System event log.
- SoC platform driver packages (power engine plug-in, power controller, mailbox,
  memory allocator and others): strings only.
- `hiberfil.sys`: sampled only. Every sample was incompressible noise. Dead end.

### 3.2 What it showed

**Windows does real S4 with the same first-stage firmware (proven).**

- The 1742 kernel driver contains a GB20B GSP-FMC that is byte-identical to the one
  in Linux 615.71.09 (full 284232-byte match). The older 1630 package has a
  different FMC.
- The event log shows two full hibernates with driver 1742: power transition to
  target state 5, later a boot with boot type 2 (resume from hibernate), the same
  Windows session continuing, and no display driver error after either.
  (Fast Startup is enabled on the machine, and the notebook first asked whether
  these could be kernel-only hibernates at shutdown. The later event log reading
  calls them full hibernates. Either way the display driver goes through S4.)
- In the 1742 GSP image the bootloader, the seven libos kernels and the two small
  tasks are byte-identical to Linux 615.71.09. Only the GSP-RM task differs.

**No difference was found in the code that was compared (proven for the listed
functions only).**

- The GSP-RM unload sequence and the unload mode function are logically identical in
  the Windows and Linux images. Only three property offsets are shifted by one.
- In the kernel driver, the RM power management entry and resume functions, the SR
  data preparation, the GSP unload, the FMC argument setup and the GSP bootstrap for
  GB20B match the open source. There is no fallback from `SR_RESUME` to a cold boot
  in the RM core, and no extra register writes.
- Windows sends no `FBSR_INIT` at suspend on GB20B either.
- The only FMC parameter with a Windows-only source: the init regkeys word is OR-ed
  from two objects instead of one.

**Windows-only logic above the RM core (proven to exist, not proven to be used).**

- The WDDM power handler maps hibernate to RM state `0x200` (enter hibernate) by
  default.
- An override can replace any non-D0 state, hibernate included, by RM state `0x400`,
  which goes through the standby path. Another branch makes no RM call at all.
- The override depends on a runtime power management object and a mode byte. One of
  the two override conditions (mode byte = 1) is excluded on this machine, given the
  registry value `EnableRuntimePowerManagement=1`. The other conditions depend on
  the run-time state of that object and were **not** resolved.
- The first Windows note said the mode byte is set to 1 from a configuration bit.
  The second note corrected this: that code works on a different object.

**Registry and INF (as found):** for this GPU the INF sets `RmFbsrPagedDMA=1`,
`EnableRuntimePowerManagement=1`, `PCIEPowerControl=0x35`, and some display
workaround keys. No key that enables S4 or SR saving was seen in the list of about
1000 key names. Two workaround keys are read by GSP-RM but sit in the display key
block.

**Memory map:** the WPR range and the display carveout are not in the UEFI memory
map at all (neither reserved nor ACPI NVS). Windows builds its hibernation page set
from that map, so Windows does not carry the WPR or the carveout through S4 in its
hibernation file either (notebook conclusion; the hypothesis "the OS saves the WPR"
was refuted this way).

**Retracted lead:** strings named like "setup/save/restore hibernation data" in the
Windows driver were first taken as a lead. They are vGPU RPC names that also exist
in the open source.

### 3.3 What remains unknown

- Whether Windows uses RM state `0x200`, `0x400`, or no RM call at S4 on this
  machine. The notes suggest settling this with a run-time fact from Windows (is the
  GPU already in D3cold when S4 starts?) instead of more static work. Not done.
- If Windows takes the `0x200` path: why that path would save state there when the
  same GSP-RM code and the same FMC save nothing under Linux.
- Whether a platform driver does something for the GPU at S4 through a secure
  monitor call. None of the SoC drivers has GPU, WPR or GSP strings; the power engine
  plug-in was not disassembled. Not excluded.
- Whether Windows passes extra init regkey bits to the FMC.
- Whether Windows recovers from a failed resume at the WDDM level (adapter reset
  ending in a cold GSP boot). Not examined.
- Per-engine state unload and load bodies were not compared.

The Linux solution in this project does not copy Windows. It treats the GPU firmware
as freshly booted and rebuilds its state (section 4). The notebook's note on the
Windows result says the same: if Windows cold-boots through a runtime-D3 exit, Linux
can mimic that by cold-booting after the restore.

---

## 4. The RM RPC record and replay design

### 4.1 Idea

The fresh GSP-RM accepts `GSP_INIT` but knows nothing. The kernel side and all
clients still hold their handles. So the driver keeps a copy of every RM RPC it sent
since `GSP_INIT`, minus those for objects that were freed since, and sends them again
to the fresh GSP-RM at resume, right after the cold `GSP_INIT`. After that the normal
PM state load runs (patch 0014, parameter `surface_hib_rpcrec`).

Numbers from the first full run: 2057 RPCs sent since boot, 1767 still live,
373210 bytes recorded, 146 pruned (object freed), 68 de-duplicated. Replay of 1767
RPCs took 415 ms. With the display skip list of 4.3 the replay sends about 1490.

The replay compares each answer with the answer of the first boot and prints the
ones that differ. That comparison was the main debugging tool.

### 4.2 Recorder bugs found (all in the new code, not in firmware)

1. **Alloc RPCs were recorded without their parameters.** The alloc RPC writes a
   header length that excludes the parameters and copies the parameters behind it.
   This works on a first boot only because the queue code always sends whole 4 KiB
   queue elements. The recorder copied `length` bytes, so each replayed alloc carried
   leftover bytes. Root allocs passed by luck, every device alloc answered `0x1f`,
   and everything under them answered `0x57`. A probe with hand-made allocs proved
   the fresh GSP-RM accepts devices. Fix: record whole queue elements (patch 0016).
   Mismatches dropped from 1530 to 35.
2. **A control whose effect outlives its handle was pruned.** The page directory of
   the device's default VA space is given to GSP-RM through a temporary VA space
   handle: alloc, control `0x90f10106`, free. The recorder pruned all three at the
   free, so two RM-internal channels (copy engine utilities, RC watchdog) failed with
   `0x40`. Fix: keep that trio (patch 0018). The notebook warns to watch for more
   controls of this kind.

### 4.3 What must be skipped

| What | Why | Evidence | Patch |
|---|---|---|---|
| Controls sent inside the RM suspend/resume code path | The record contains the suspend-time controls (for example "disable channel scheduling"). Replaying them leaves the fresh GSP-RM with scheduling off. | From about 30 s after resume an RM-internal channel executed nothing and the desktop stalled. With the skip the stall is gone. | 0019 (`surface_hib_recpm=1`) |
| FIFO "toggle active channel scheduling" in the cold state load | The fresh GSP-RM answers `0x40`, which aborted the whole GPU state load. | Run with the abort; run without it. | 0017 (log failing engines and continue), 0018 (skip the toggle) |
| Display modeset controls (the skip list) | See section 5.4. This was the cause of the resume hang. | 4 passes of 4 with the list, 8 good / 10 hang without it. | 0029 (`surface_hib_replayskip`) |

The skip list used (15 control commands, all on the display-common object):
`0x7302a4` display change, `0x731152` assign SOR, `0x731383` DP2x link training,
`0x731343` DP control, `0x731356` main link control, `0x731362` configure stream,
`0x730157` allocate display bandwidth, `0x73135a` ASSR, `0x731341` AUX channel,
`0x731378` stereo MSA, `0x731144` ELD, `0x731381` MSA v2, `0x73137a` FEC,
`0x73138f` notify link training, `0x730282` HDCP control.
The display driver sends all of these again by itself during its own resume.

### 4.4 What the kernel must save itself

Replayed allocations make the fresh GSP-RM initialise memory that the restored
system still depends on. That memory is ordinary system RAM and came back with the
image, so the driver copies it before the replay and writes it back after.

| State | What the replay does to it | Symptom without the fix | Patch |
|---|---|---|---|
| Channel RAMFC (first `0x200` bytes of the instance block) and USERD | A replayed channel alloc resets the GPFIFO get/put pointers while user space keeps its old put index. | Xid 31 (fault on a stale GPFIFO entry) 0.9 s after thaw | 0018 (`surface_hib_chanstate`) |
| Per-context GR context buffers | The fresh GSP-RM writes its golden image into every context buffer. | Xid 13 (instruction RAM access out of bounds) on the 3D channels 1 s after thaw | 0020 |
| Display carveout (framebuffer memory outside system RAM) | Not touched by the replay; simply not part of the hibernation image, because the range is not system RAM. | Video artifacts after resume | 0005/0006 (save and restore), 0023 (also in the standby-style mode) |

Numbers: 16 context buffers, 8 changed by the replay and written back. The display
carveout save was 29738 to 36257 pages in different runs, restore mismatch 0, also
after RM resume. The carveout regions are read from GSP-RM with the control
`FB_GET_CARVEOUT_REGION_INFO` (`fix/src/coquery` is a user-space query for it).

Known gap the notebook still lists: channel instance blocks beyond the saved RAMFC
part are re-initialised by the replay.

---

## 5. Display engine tracing

### 5.1 The symptom

In about half of the resumes (8 good, 10 hang over 18 fresh-boot runs) the display
driver's resume took about 336 s (logged as 213 s + 120 s) instead of under 1 s. Kernel
side: "Lost display notification" 3 s after the first core channel update. The core
channel had consumed all methods (get = put) but the update never completed. After
that every RM control on the internal panel took exactly 30 s.

Firmware side (from the GSP log): one assert every 30 s at `0x12413f8`, the timeout
of one wait function, `0x1241278`, "wait for modeset done". It loops while a flag in
the display object is set. The flag is set in supervisor stage 1 (`0x123f7a0`) and
cleared in a later stage (`0x123f7f4`). So the fresh GSP-RM handled supervisor 1 of
the first update, and the later stage never arrived.

A first fix attempt bounded a loop in the display driver that waits for the connect
state (patch 0021). The bound never fired: it was the wrong loop.

### 5.2 Registers that mattered

The published headers in the driver tree define few of these. Names marked (n) follow
the nouveau gv100 layout and are the notebook's assumption; names marked (h) are from
the published display header.

| Register | Meaning used | Good | Stuck |
|---|---|---|---|
| `0x610630` | core channel status (h) | `0x200b0000` idle | `0xa20c0007` busy |
| `0x6107a8` | supervisor status (n) | `0x0` | `0x10` |
| `0x6107ac` | per-head supervisor mask (n) | `0x03400039` | `0x03451139` |
| `0x610050` | not named | `0x0` | `0x407` |
| `0x611860` bits 0..2 | supervisor 1/2/3 raised (from the trace) | all three seen in order | only bit 0 |
| `0x611c30` | display interrupt status (n) | `0x80` | `0x80` (so this value is normal) |
| `0x611848` bit 18 | error status | see note | see note |
| `0x612070` | head stop sequence state | 0 -> 3 -> 5 -> `0xa` -> 0 | stays at `0xa` |
| `0x612074` | frame tick toggle | runs until supervisor 2 | stopped early |
| `0x612078` | core head state (h): bits 9:8 = 2 awake, 1 snooze, 0 sleep | `0x200` -> `0x100` -> 0 | 0 |
| `0x616534` | bits 1:0 follow the head state, bit 31 "busy" (notebook's reading) | `0x00000110` at the end | `0x80000110` |
| `0x680000`, `0x680004` | core channel put, get | equal at the end | equal, update not complete |

Note on `0x611848` bit 18: it was first listed as a stuck-only value. A later bad run
showed it is not stuck-only, and the replay trace then showed which replayed control
sets it.

Many values first listed as "stuck-only" turned out to be plain UEFI state that a
completed modeset would have changed. Only `0x610630` busy, `0x6107a8` = `0x10`,
`0x610050` = `0x407` and the extra bits in `0x6107ac` come with the hang.

In the stuck state the registers are static (two full dumps 5 minutes apart were
identical). A single write test to `0x616534` in an already-stuck display was
ignored by the hardware. No further blind writes were made.

### 5.3 The stuck sequence and the disproven timing models

The first update after resume is the shutdown of the head that UEFI lit. In a good
run the trace shows: update written, supervisor 1 raised and cleared, the firmware
restarts the sequence (`0x6107a8` -> `0x10`, `0x612070` 0 -> 3), then a hardware
sequence steps on frame ticks (3 -> 5 -> `0xa` -> 0, head awake -> snooze -> sleep),
then supervisor 2, supervisor 3, done.

In a bad run the sequence reaches `0x612070` = `0xa` and never does the last step.
Supervisor 2 is **never raised**. The frame tick has already stopped.

Three models were built on this and all three were disproven by later runs:

1. **Vblank phase of the update ("knife-edge", the notebook's own model, labelled
   unproven from the start).** The update always landed 1.0 ms after the end of
   vblank. Patches 0026 and 0027 made the display driver wait for a fixed phase
   (2000 µs after vblank end) before each core kickoff inside the resume. The sync
   worked exactly. A bad run then happened with the same synced phase as a good run,
   event by event equal within 0.1 ms. **The kick phase is not the cause.**
2. **Number of frames spent in state 5 (1 or 3 good, 2 bad).** Disproven by a bad
   run with 3 frames.
3. **Odd or even number of frames to the final tick.** Disproven by the same run.

Notebook conclusion at that point: in the 37 traced registers a good and a bad run
are the same until the final tick itself. No timing pattern predicts the result.

Note for readers of the project's short status notes: one summary line there still
says "1 or 3 frames = good, 2 = hang". The detailed notebook entry for the later run
supersedes it.

### 5.4 The actual cause, found by `replaywatch`

A wider trace (all display register blocks, also at every normal boot) gave the lead:
at a normal boot the UEFI-lit head registers stay untouched until the display driver
takes over, and a boot never hangs. At resume, the RPC replay changes them before the
display driver starts.

Patch 0029 added `replaywatch`: after every replayed RPC it reads a few head
registers and logs which RPC changed them. Result:

| Replayed control | Effect on the UEFI-lit head |
|---|---|
| `0x731343` DP control | `0x616544` -> `0x04806033`, `0x616664` -> `0x10030003`, `0x611848` bit 18 |
| `0x731341` DP AUX channel (answers `0x55` in the replay) | `0x61651c` stops counting |
| `0x731378` DP stereo MSA (answers `0x65`) | `0x6165d8` -> `0x80000001`, `0x6165dc` -> `0x600` |
| `0x731144` ELD | `0x616528` |

Meaning (notebook): the replay re-runs two complete modeset transactions of the
display driver from the first boot (display change begin, SOR assignment, link
training, DP control, stream configuration, MSA, ELD, bandwidth, display change end,
plus 111 AUX transactions) on the UEFI-lit head, **without the core channel updates
that belonged to them**. The fresh GSP-RM is left with a half-done modeset before the
display driver starts its own.

Test: leave those controls out of the replay (the list in 4.3). Result: display
resume 0.7 s, no watched head register changed by the replay, 258 controls skipped,
replay mismatches down from 28 to 1. Four passes in a row with the list, against a
coin flip before.

Confidence: the fix is proven by the pass rate. The same half-done state was also
present in the good runs without the list, so why it hung only about half the time is
**not explained**.

---

## 6. Memory compression tag store (CBC)

**Symptom (proven):** after a resume, every GPU texture that was uploaded before the
hibernate and not redrawn since (wallpaper, dock icons, top-bar icons, glyphs) was
damaged in aligned 8x8-pixel blocks.

**Cause as the notebook states it:** the driver source says that on cold boot and on
hibernate resume the firmware zeroes the CBC (compression tag) backing store
(`gpuRequiresCbcSrScrub_GB20B`, and the invalidation of the L2/CBC cache "on
coldboot, FLR, hibernate-resume, and driver reload"). Compressed surfaces then read
back as garbage. The notebook labels this: **"That this is THE cause is an
inference"**, to be proven or killed by the test.

**Workaround (patch 0033):** load-time parameter `surface_hib_nocompr=1`. Every
mapping gets the uncompressed page kind. Two counters show how many mappings were
forced uncompressed and how many compressed ones exist (must stay 0).

**Test result:** one cycle with a clean before/after screenshot comparison, but only
the top bar and terminal glyphs were on screen in it; wallpaper and dock were not
checked by screenshot. A second comparison was invalid (the screen was locked, the
screenshot was black). After that the owner reported the artifacts as fixed. So the
workaround is confirmed by one partial measurement plus the owner's observation. The
causal claim keeps its "inference" label.

Not measured: the cost of running without memory compression.

---

## 7. Platform (non-GPU) findings

### 7.1 GIC ITS and redistributor LPI tables after restore

**Symptom:** the restored kernel ran and thawed user space, but all NVMe I/O hung
(admin queue "completion polled", card reader restore `-110`). No log reached the
disk. The device had lost its MSIs.

Three steps, each a kernel patch:

1. **ITS replay (patch 0009).** After a restore the ITS was last programmed by the
   boot (loader) kernel. The tables in memory are the restored kernel's again, but
   what the hardware caches is still the loader's. The patch replays every device and
   event mapping (10 devices, 18 events on this machine). The next run had working
   NVMe. The notebook later calls that a match **by luck** (see step 2).
2. **Redistributor tables (patch 0011).** The real cause: every redistributor keeps
   the loader kernel's `PROPBASER`/`PENDBASER` with LPIs enabled. The early
   allocations of the two kernels do not always land on the same pages (seen:
   `0x100540000` against `0x100550000`). When they differ, no LPI is enabled as far
   as the hardware can tell. The patch reprograms them. Result: `PENDBASER` took the
   new value on all 20 CPUs, `PROPBASER` did not.
3. **Disable LPIs everywhere first (patch 0012).** Notebook reading, labelled "not
   proven yet": `PROPBASER` is common to all redistributors here and ignores writes
   while any redistributor still has LPIs enabled. The patch clears the enable bit on
   every other redistributor from the boot CPU before reprogramming; each secondary
   CPU reprograms and re-enables itself when it comes online.

Status: with patch 0012 NVMe and MSIs work in every later run and `PENDBASER` was
seen fixed on all CPUs. In the runs that were checked, `PROPBASER` matched by luck,
so **the `PROPBASER` write itself is still unproven**.

### 7.2 SMMU (patch 0001)

On resume the loader kernel probes the SMMUs and programs them with its own stream
table and queues. It then jumps into the hibernated kernel, whose memory overwrites
those tables. Without a restore step the SMMU keeps walking garbage: command sync
timeouts, bogus events, failing DMA for every device behind it (seen as a GPU FWSEC
boot error and Wi-Fi firmware timeouts).

The patch adds a `restore_noirq` callback that resets the device from the restored
kernel's own structures, with the queues started empty. A freeze hook was tried and
dropped: issuing commands from `freeze_noirq` hung the hibernation entry. The restore
works on all five SMMUs of the machine in every logged run.

### 7.3 Audio DSP power controller (patch 0030)

**Symptom:** a second hibernate in the same boot failed. The freeze of the three
audio DSP devices sent a "D0" request to the SSPM power controller; the first request
was taken and never acknowledged (10 s SCMI timeout each), the device freeze was
aborted, the GPU driver then did its cold resume on a live GPU, and the board reset.

**Cause (confirmed after one wrong turn):** after a restore the SSPM firmware is a
fresh instance. It only knows the devices that the loader kernel registered (the
power wrap "device probe" message) before it loaded the image. Every other consumer
registers within about 2.3 s, so also in the loader kernel. The audio driver is a
module that probes at about 13.6 s, after the loader has already loaded the image. So
the DSPs are unknown to the fresh SSPM, and the first D0 for one of them hangs it.

History: the guess was made, then called **wrong** after a live test in which a DSP
powered up without a re-probe; then reopened, because that control test was not clean
(another DSP had been re-probed first, and one probe may cover all three); then
**confirmed** by a clean control (D0 with no probe: 10.85 s timeout).

**Fix:** the audio driver's `.restore` callback sends the device probe message again
before anything else. Three cycles in one boot passed afterwards.

Open point from the notebook: an aborted freeze also runs `.restore`, so the probe is
then sent twice to the same SSPM instance. The effect is unknown.

### 7.4 xHCI and the shared USB PHY (patches 0031, 0032)

**Symptom:** after any freeze (dry run or real), every xHCI controller failed at
re-bind with a clock timeout, and the next freeze failed.

**Facts:** the controller's IPPC status register shows only one missing bit, bit 16
of STS1 (USB3 MAC clock from the PHY). Healthy value `0x01013f0f`; failing
`0x00003d0f`. Sending the power controller's probe and D0 messages by hand does not
bring it back. A live unbind and bind with no PM cycle works.

**Model (the notebook's wording is "model"):** a power-wrap D3 of the USB
controllers powers the shared USB3/USB4 PHY down, and nothing in Linux can set it up
again; the boot firmware does that.

**Fix:** for a hibernation freeze the controller is stopped but left powered (no
IPPC power-down, no D3). `.restore` does D0, local setup and a resume with "power
lost". Result: USB alive after resume with the controllers kept bound, register
values identical to the healthy reference.

### 7.5 ACPI FACS hardware signature

The kernel refuses a hibernation image when the FACS hardware signature differs
between the hibernating boot and the resume boot. On this machine the signature
changed between boots twice with no known reason (baseline `10c83c19`, odd values
`185d925c` and `9745391f`), and the image was refused ("hardware signature
mismatch", then "Image not found").

A first theory (the odd value appears on a boot after a panic) was **not confirmed**:
a later boot after a panic had the baseline value. The second occurrence had no panic
before it, AC power, lid open, no external display, no USB device. **Cause unknown**
(the notebook suspects firmware).

Workaround: a tiny module (`fix/src/hibsig`) writes 0 to the kernel's stored
signature before each cycle. The image is then written without the signature flag and
the resume boot does not compare.

### 7.6 Firmware BERT record after a silent death

One cycle (second cycle in a boot, xHCI kept bound) died in the restored kernel with
no log at all, after the loader had read 100 % of the image. The board reset.

At the next boot the firmware reported an ACPI BERT record about the previous boot:
a vendor section with a type field of `0x2` and a second section with a register dump
(many words read as an "unreadable" pattern). The same type `0x2` plus a dump was
seen after one display hang that ended in a reset; a type `0x10` with no dump was
seen after two other resets.

The meaning of the types is **not decoded** (the notebook's guess: `0x2` = watchdog
or bus-hang reset, `0x10` = other reset). The death itself was one sample in 11
cycles with xHCI bound, never reproduced, **cause unknown**. A diagnostic build
(patch 0032) serialises the xHCI restore with step markers and an optional delay; it
passed with and without the delay.

### 7.7 RTC and clock

- The EFI RTC driver has no wake alarm, so a machine that really powered off cannot
  wake itself for an unattended test. Tests used the hibernate disk mode `reboot`
  (the machine restarts by itself and resumes) until the owner asked for real
  power-off.
- The firmware is PSCI v1.1; there is no "system off 2" hibernate call.
- After a real power-off the system clock does not count the off time (the RTC is
  reported as unusable), and the time daemon only slews, so the clock stayed about
  2.5 hours slow after a 2.5 hour off period. The production script now steps the
  clock after resume.
- The wall clock also does not jump after a reboot-mode restore, which broke a tool
  that detected the resume by such a jump (section 8.3).

### 7.8 Hardware watchdog and power-off

- Patch 0004 adds `keep_in_hibernate=1` to the SBSA watchdog driver: an armed
  watchdog keeps running through hibernation entry, image write and the restored
  kernel, and is re-armed early in the restore (after a real power cycle the block is
  disabled again). A wedged hibernate or resume then resets the board instead of
  hanging.
- Worry: the watchdog is left armed into the power-off ("watchdog did not stop").
  Could it switch on a machine that should stay off? Test: lid closed for about
  2 h 28 min with a 420 s watchdog armed. **It stays off.**
- The power-off itself hung with the stock driver: the GPU driver's PCI shutdown
  callback hangs the SoC when the GPU is already suspended. Patch 0002 skips named
  drivers' shutdown on the power-off after an image was written, and flushes the
  image to disk first (the NVMe has a volatile write cache).
- Open: the owner saw about 40 s between the last user-space signal and the machine
  being really off. About 15 s of that is the image write; the other roughly 25 s
  come after "image flushed" and are **not measured** (a diagnostic module for this
  was loaded but its result is not in the notebook).

---

## 8. Debug tooling built along the way

All tools are read-only unless stated. Paths are relative to the working tree.

### 8.1 GSP firmware log dump and decoder

- `fix/src/logfind/logfind.c`: a kernel module that scans a physical RAM range for
  pages that look like libos log buffers (many 64-bit words with the record header
  shape), prints the hits and optionally the page words, and then fails its init on
  purpose so that it never stays loaded.
- `fix/gsplog-dump.sh TAG`: on the first call of a boot it scans all system RAM
  (about 10 s), takes the lowest hit page with a small put counter as the init log
  buffer, and caches the window base. Then it dumps a 3 MiB window to
  `/var/log/gsplog-TAG.txt`. The buffer addresses change every boot.
- `fix/gsplog-decode.py FILE OFFSET SIZE [MIN_TIMESTAMP]`: walks one buffer backwards
  from its put counter and prints the records.

Record format (libos v3, as found):

```
word 0 of a buffer          put counter
record:  arg ... arg | header | timestamp (ns)
header:  0x0L NN 0000 OOOOOOOO
           L        = small value in the top byte (the decoder prints it as a level;
                      its meaning is not documented in the notes)
           NN       = number of words in the record, header and timestamp included
           OOOOOOOO = offset of the log call's metadata in the 0x20000000 section
```

No format strings are available. To find the code that wrote a record, search the
disassembly for the constant `0x20000000 + OOOOOOOO`; it is loaded at the call site.

What it was used for: proving that the init task maps the ACR buffers, timing the
unload hand-over, showing that nothing is logged during `SR_RESUME`, and finding the
first assert of the failed `GSP_INIT` (which led to the bindata root cause).

### 8.2 `hibdbg`: kernel log in on-disk slots

- `fix/src/hibdbg/hibdbg.c` copies every printk record, independent of the console
  log level, to the raw sectors of a preallocated file. It bypasses the filesystem
  the same way a swap file is used, so it is safe across hibernate and restore and
  survives a cold power-off. Writes use FUA.
- The file has 8 slots. Each kernel instance (normal boot, resume loader) gets its
  own slot with an epoch number. A restored kernel continues the slot of the kernel
  that hibernated. Each slot has a header with a magic, the slot index, epoch, write
  position, restore count, kernel release and a state string. The module refuses to
  write if magic and slot index do not match.
- `fix/hibdbg-setup.sh` creates the file (256 MiB), writes the slot headers, makes it
  immutable, reads its extents and writes them into the module options, and adds the
  module to the initramfs. Re-run it after a kernel update or if the file moved.
- `fix/hibdbg-read.py --list` shows the slots with a classification (boot, resume
  loader, hibernated, image flushed, restored). `--epoch N --out DIR` extracts one.
  It reads the file with direct I/O to bypass a stale page cache.

Limit seen in practice: a log storm (here: an audio bus interrupt storm) wraps a slot.

### 8.3 `hibefilog`: log to EFI variables

For the phase when the restored kernel ran but the disk did not.

- `fix/hibefilog.c` is a static program locked in RAM. It reads `/dev/kmsg` from
  "now", keeps lines that match a keyword list, drops known noise, and writes them in
  chunks of about 900 bytes to EFI variables (at most 44). It needs no disk I/O after
  start. After it detects the resume it also records NVMe and GPU sysfs state at a
  few time points (`#SNAP` records).
- `fix/hibefilog-read.sh [--delete]` prints the variables in order and can delete
  them to free the NVRAM space.
- Two lessons: the per-device PM timing lines filled all variables before the freeze
  ended, so a per-prefix cap and a deny list were added; and the resume cannot be
  detected by a wall clock jump on this machine, so it is detected from a kernel line.

### 8.4 Register reader and traces

- `fix/autoloop/data/regs/rr.py ADDR[:NWORDS] ...`: read-only dump of GPU BAR0
  registers through the PCI resource file.
- `mr.py BASE NWORDS`: read-only dump of other MMIO through `/dev/mem` (used for the
  xHCI IPPC status).
- `wr.py ADDR VALUE`: a BAR0 **write**, kept only for experiments on an already-stuck
  display. It was used once.
- In-driver traces (parameters of the patched `nvidia.ko`), all written to the kernel
  log:
  - `surface_hib_dispregs` (patch 0024): dumps of the display register blocks at four
    fixed points of the resume, 8 words per line; all-zero and all-unreadable lines
    are skipped.
  - `surface_hib_disptrace` (patch 0025): a kernel thread polls 37 display registers
    about every 30 µs for 8 s after RM resume and logs each change as
    `disptrace +<µs> us ADDR: old -> new`.
  - `surface_hib_widetrace`, `surface_hib_boottrace` (patch 0028): the same idea over
    all four display register blocks (about one scan per ms), at resume and at every
    normal boot, with a per-register cap.
  - `surface_hib_replaywatch`, `surface_hib_replayskip` (patch 0029): section 5.4.
- The display driver got step markers and a trace of every RM control that fails or
  takes more than 100 ms during its resume (patch 0022).

Reference traces of good and bad runs are kept in `fix/autoloop/data/regs/` in the
working tree. They are raw kernel log lines from one machine.

### 8.5 Watchdog guard

`fix/hib-wdt.py arm SECONDS | disarm | status` uses the hardware watchdog device.
`arm` sets the timeout, pings once and closes without the magic character, so the
watchdog keeps running; the kernel keeps it fed until the timeout, then the board
resets. With the `keep_in_hibernate` patch this covers the hibernate entry, the image
write and the restored kernel. The test script arms it right before the hibernate and
disarms it right after the return, so a wedged cycle ends in a reset and the next
automated step can run.

### 8.6 Small probes

- `fix/src/carvepeek`: counts nonzero pages in a physical range (used to show the WPR
  reads as all zero). Never stays loaded.
- `fix/src/carvedump`: exposes a physical range read-only through a proc file.
- `fix/src/coquery`: asks the RM for the carveout regions from user space.
- `fix/src/hibsig`: section 7.5.
- Live RM cycle: a write-only module parameter (`surface_hib_cycle`) runs the
  driver's hibernate-type suspend and resume without any power transition. It
  reproduced the `SR_RESUME` failure in minutes instead of a full hibernate, and the
  first real hibernate confirmed it was a faithful model.

---

## 9. Open questions for people who know the hardware

GSP firmware and FMC:

1. On GB20B, is `SR_SUSPEND`/`SR_RESUME` meant to work? The ACR partition gets
   `{command 4, mode 1, SR meta address}` and leaves the SR buffer empty; the FMC then
   never releases lockdown on `SR_RESUME` and reports no error. Is something else
   expected from the host first?
2. What is bit 0 of the init object field +608, which gates the two extra port
   commands (9 and 5) before the hand-over, and was it set at run time?
3. What is GPU property byte 1760 in the 615.71.09 GSP-RM (it forces unload mode 1)?
   The notes disagree on whether it is `SC7_SUPPORTED`.
4. Which flag bits give `GSP_SUSPEND` level 7? The notes disagree (bit 2, or bits 1
   and 2).
5. After a real reset, a boot in the standby resume mode starts GSP-RM cold. Is that
   the intended behaviour of the FMC when the WPR content is gone?
6. Is cold `GSP_INIT` plus RPC replay safe in general, or are there more controls
   whose effect outlives their handle, like the VA space page directory copy? Are
   there values that GSP-RM returned at first boot which the kernel RM kept and which
   differ after a cold start?
7. Channel instance blocks beyond RAMFC are re-initialised by the replay. Is anything
   else in them needed?

Windows:

8. Which RM state does the Windows driver use at S4 on this machine: hibernate
   (`0x200`), the standby-style override (`0x400`), or no RM call because the GPU is
   already in D3cold?
9. If it is the hibernate path: what makes state survive there, given identical
   GSP-RM unload code and an identical FMC?
10. Does a platform driver make a secure monitor call for the GPU at S4?

Display engine:

11. Why does a half-done modeset left on the UEFI-lit head (section 5.4) make the
    later head shutdown hang only about half the time? What decides whether the last
    step of the head stop sequence (`0x612070` from `0xa` to 0) happens?
12. What are `0x610050`, `0x612070`, `0x612200`, `0x616534`, `0x6165d8` exactly? The
    names used here are guesses from traces and from the nouveau gv100 layout.
13. A second cycle in one boot once ended in a crash in the display driver's
    vblank-sync teardown. It was parked and not analysed.

Compression:

14. Is zeroing the CBC tag store on hibernate resume really the cause of the 8x8
    block damage (the notebook's inference)? Is there a way to keep compression, for
    example by decompressing or re-uploading surfaces before the hibernate?

Platform:

15. Why does the FACS hardware signature change between some boots?
16. Is `GICR_PROPBASER` really shared by all redistributors on this SoC and
    write-ignored while any of them has LPIs enabled? The write has not been seen to
    take effect, because the addresses matched by luck in the runs that were checked.
17. What do the BERT vendor record types `0x2` and `0x10` mean, and what does the
    register dump in the type `0x2` record describe?
18. What killed the restored kernel in the one silent death (no log, board reset)?
19. Does the SSPM firmware tolerate a second device probe message for the same
    device (the aborted-freeze case)?
20. Is "D3 powers down the shared USB PHY and only boot firmware can set it up" the
    right model for the lost USB3 MAC clock, and is there a Linux-side sequence that
    restores it?
21. Where do the roughly 25 s between "image flushed" and real power-off go?
22. How does UEFI type the WPR and carveout ranges, given that they do not appear in
    the memory map at all?

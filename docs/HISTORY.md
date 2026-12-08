# Project history: full-session hibernate on an ARM64 Surface Laptop with an NVIDIA N1X SoC

This document is the history of a three-day debugging effort (2026-12-03 to 2026-12-05).
It was written from the project's lab notebook (`fix/autoloop/LOOP.md`), the loop's run log
(`fix/autoloop/runs.log`), the loop scripts, and the agent's saved notes about the owner's
instructions. Every number and claim below comes from those files. Where the notebook marks
something as a guess or as unproven, this document keeps that label. Sentences that are the
history writer's own reading are marked "(interpretation)".

Paths are relative to the repository. The machine's owner is called "the owner".

---

## 1. Summary

### Goal

Make suspend-to-disk (hibernate, ACPI S4) work on Linux on a Microsoft Surface Laptop
(ARM64, NVIDIA "N1X" SoC with an integrated Blackwell-class GPU, chip name GB20B in the
driver, PCI ID 10DE:2E03, MediaTek-style platform devices), running Ubuntu with kernel
7.0.14-1025-nvidia and the NVIDIA open kernel modules 615.71.09.

"Work" meant the full desktop session survives: the same GNOME Shell process, the same
terminals and applications, a working GPU, Wi-Fi, USB and audio after resume, and more
than one cycle per boot. The notebook's formal goal was:

1. The session test script logs `RESULT=PASS` (GNOME Shell PID unchanged, `nvidia-smi`
   OK, no firmware/GSP/Xid error, Wi-Fi up) on 2 consecutive runs.
2. No SoundWire interrupt storm after resume, audio card present.
3. Stretch: `systemctl hibernate` works through logind, a Hibernate menu item exists,
   debug kernel flags removed.

### Final result

All goals were met. On 2026-12-05 at 03:42 the notebook records "DONE" after two
consecutive passes on the production path with a clean kernel command line. The work was
then re-opened the same morning for two follow-ups (texture corruption after resume, and
hibernate with a real power-off instead of an automatic restart). At the end of the
notebook:

- `systemctl hibernate`, a GNOME power-menu item, and closing the lid all hibernate the
  machine with a real power-off.
- The longest recorded off time is about 2 h 28 min (cycle `lidA100b`); the same desktop
  session, including the running AI agent session, came back.
- A few small items are still open (section 6).

### Numbers

| Item | Value | How it was counted |
|---|---|---|
| Loop iterations | counter reached 100 | `runs.log` has 99 "autoloop iteration" lines; number 6 does not exist in the run log or the notebook; iteration 72 ran but wrote no notebook entry |
| Iteration limit | 15, then 30, 60, 120 | raised by the owner's decisions (section 5) |
| Calendar time of the loop | about 44 hours | first loop entry 2026-12-03 18:55, last entry 2026-12-05 15:10 (notebook clock); the loop was idle from 03:42 to about 09:10 on 12-05 |
| Numbered patches | 33 (`0001` to `0033`) | files `fix/00*.patch`; about half are diagnostics or were replaced later (section 3.2) |
| Kernel builds | hib2 to hib7 | hib1 was the build before the first patch |
| `hibsessNNx` cycles (real hibernate, full session, automatic restart) | 59 run, 24 script PASS, 35 not PASS | names 31a to 96e in the notebook; `hibsess25a` was planned and never run |
| `prodNN` cycles (production script) | 6 run, 6 PASS | prod97a, prod97b, prod98a, prod98b, prodA99a, prodA99b |
| `lidA100x` cycles (lid close, real power-off) | 2 run, 2 PASS | lidA100a, lidA100b; `lidA99c` was a lid close on which nothing happened (no cycle started) |
| Total in these three families | 67 cycles, 32 PASS, 35 not PASS | sum of the three rows above |
| Earlier full-session attempts | 8, all failed | hibsess1 to hibsess5, hibsessreal1 to hibsessreal3 (2026-12-03/04) |
| Other tests | 7 live GPU cycles, 6 partial dry runs, several probes | gpucycle1/2/3/25a/26a/27a/33a; pm_test and test_resume runs; gpusleep, gpusim, wprprobe, nv620trial |

Notes on the pass counts:

- The first 20 `hibsess` cycles (31a to 65a) all failed. The first script PASS was 66a,
  and the notebook says it was "not a real pass". The first real pass was 71a.
- Of the 35 non-passing cycles, 2 gave no data because the boot firmware refused the
  image (38a, 56a), and 1 (63a) failed only because of a false alarm in the test script.
- 74a is counted as PASS by the script, but the owner saw video artifacts in it.
- Between 66a and 87a the result was close to a coin flip because of one display bug
  (8 good, 10 hangs in the notebook's score; see 2.9). After the fix (88a onward) there
  were 16 passes and 3 failures: two from the audio DSP bug (2.11) and one unexplained
  death (2.12).

### What was wrong, at the highest level

There was no single bug. Hibernate failed because of a stack of independent problems,
and each one hid the next:

1. **Kernel.** The IOMMU (SMMU) driver had no restore code. The hibernation image was
   not flushed to disk before power-off, and the NVIDIA driver's shutdown hook hung the
   power-off. After a restore, the interrupt controller (GIC ITS and redistributors) kept
   the tables of the small "loader" kernel, so MSI interrupts were lost and the NVMe disk
   hung.
2. **GPU.** On this chip no GPU firmware state survives S4 in any mode. The only way
   forward was to boot a fresh copy of the GPU firmware (GSP-RM) from inside the restored
   kernel and then teach it everything the old one knew: all driver objects (by recording
   and replaying every RPC since boot), channel state, graphics context buffers, and the
   display memory carveout. Parts of the replay had to be left out (display modeset
   controls), and memory compression had to be turned off.
3. **Platform devices.** After a restore the SoC's power controller did not know the
   audio DSPs, the USB controllers lost their PHY clock, and SoundWire produced an
   interrupt storm.
4. **Integration.** systemd, polkit, the GNOME menu, the lid switch, the system clock,
   crash-report dialogs and user feedback (beeps) each needed their own small fix.

---

## 2. Chronological narrative

Each phase lists the symptom, the hypothesis, the test, the finding, the fix, and what
turned out to be wrong.

### 2.0 Before the loop (2026-12-03, daytime)

*Source: the agent's saved project notes.*

- **Symptom.** Two plain `systemctl hibernate` tests wrote an image but the machine never
  powered off; it hung with a black screen. A partial dry run (`pm_test=devices`) showed
  the GPU firmware could not restart on device thaw ("Timeout waiting for lockdown
  release").
- **First approach.** A test script that stops the display manager and unloads the NVIDIA
  and Wi-Fi drivers first (`hibernate-test-nodrivers.sh`). This loses the session by design.
- **Finding 1 (patch 0001).** The `arm-smmu-v3` driver in this kernel has no power
  management code. After a restore the SMMUs keep the loader kernel's tables: command
  timeouts, DMA dead, GPU firmware boot error. Patch `0001` adds a restore hook that
  resets the SMMU. The first version (kernel build hib2) also added a freeze hook, and the
  next test hung. Build hib3 dropped the freeze hook and kept restore only.
- **Finding 2.** Any `pm_test` dry run breaks the four USB xHCI controllers for the rest
  of the boot ("xHCI sleep failed", -110). So every real test needs a fresh boot.
- **Result.** Test `hibtest6` (drivers unloaded, clean boot, kernel hib3): image written,
  power-off, restore OK. Hibernate worked at kernel level, without the session. A
  SoundWire interrupt storm appeared after resume.
- **Owner's requests in this phase:** see section 5.

### 2.1 Getting an image written with the full session (iterations 0 to 12)

- **Symptom.** With the desktop and the NVIDIA driver kept loaded (`hibsess1` to
  `hibsess5`), every test hung. The journal always ended near "Filesystems sync". The
  next boot said "Image not found". The owner had to hold the power button each time.
- **Hypotheses that were wrong:**
  - *Idle CPUs not woken* (timers stop once interrupts go quiet). Test: restrict CPUs to
    the shallowest idle state. It did not help. Dropped (iteration 4).
  - *Framebuffer console draws on a suspended GPU.* The first half was real (a "hogged
    CPU" message from the console code disappeared after unbinding the console), but the
    hang stayed.
  - *GPU suspend alone freezes the SoC.* Two live tests (`gpusleep1`, `gpusleep2`) kept
    the machine in the full pre-hibernate state for 45 to 60 s with steady timers. Refuted.
  - *The hang is "right after Filesystems sync".* This was a **logging artifact**: the
    journal daemon is frozen at "Freezing user space", so nothing later reaches the disk
    (iteration 7, `hibfreezer1`). The notebook calls this the key insight of the phase.
- **Method that worked.** Bisect the kernel's hibernate path with `pm_test` levels in
  session mode (freezer, devices, platform, core), then `test_resume` (real snapshot,
  write and restore in one boot). All stages up to and including the image write passed.
  Side finding: every dry run uses the *restore* device callbacks, which reboot the GPU
  firmware on a GPU that never lost power, so a dry run with the NVIDIA driver loaded
  always kills the GPU.
- **Finding.** The real runs hung in the final power-off, inside the NVIDIA driver's PCI
  shutdown hook. "Image not found" appeared because the kernel wrote the image and its
  signature without a cache flush, and the NVMe disk has a volatile write cache.
- **Fix: patch 0002, kernel hib4.** (1) Flush the block device after the image signature
  is written. (2) Skip the shutdown hook of listed drivers (default: `nvidia`) while
  entering hibernation. The notebook notes that an upstream pull request for the NVIDIA
  modules does the same as part (2).
- **Result (`hibsessreal1`, iteration 13).** Image written, machine powered off, kernel
  restored. Then the GPU firmware failed to resume ("Timeout waiting for lockdown
  release", boot mode SR_RESUME), and SoundWire stormed again.

### 2.2 The GPU does not come back: first attempts and the wrong "firmware blocker" (iterations 13 to 24)

- **Analysis.** GB20B is a "zero framebuffer" chip: it has no video memory of its own.
  The firmware gives it two memory carveouts (about 64 GB and 362 MiB) that are not normal
  system RAM, so the hibernation image does not contain them. The driver's power
  management code saves nothing for zero-FB chips.
- **Attempt: patch 0003.** Treat hibernate as standby for zero-FB chips. A dry run
  passed (`hibcorep1`), which was the first time the restore path survived with the driver
  loaded. But the real runs failed: `hibsessreal2` hung on entry, and in `hibsessreal3`
  the restored kernel never logged a line.
  - *Wrong reading, corrected by the owner:* the agent first wrote that `hibsessreal2` had
    powered off and failed on resume. The owner corrected this: the machine had hung
    *during* hibernate and never powered off.
- **New tools (iteration 17 to 18).**
  - `hibdbg`: every kernel log record is written to raw disk sectors with forced unit
    access, one slot per kernel instance, so the log of a kernel that dies is still readable.
  - Patch `0004`: the hardware watchdog keeps running through hibernate and is re-armed
    after restore, so a wedged kernel resets the board without the owner.
- **Attempts to test without a power-off:**
  - `gpucut` (simulate GPU power loss through an ACPI power resource). **Invalid:** the
    resource turned out to be the display panel and touch rail, not GPU power. The "pass"
    of its baseline step was also meaningless, because the user-space suspend interface
    never calls the driver's core on a zero-FB chip. Retired.
  - A module parameter that runs the driver's real hibernate suspend and resume on the
    live GPU (`surface_hib_cycle`, script `gpu-rm-cycle.sh`). This reproduced the lockdown
    timeout without any power loss (`gpucycle2`).
  - PCI function-level reset before resume (`gpucycle3`): the GPU's registers all read
    `0xffffffff` afterwards. Not a usable reset.
- **The wrong conclusion (iteration 24, 2026-12-04 12:40).** The loop stopped with the
  summary "blocked by NVIDIA GPU firmware, no viable next idea": the hibernate resume path
  never completes even live, the standby state lives in a protected carveout that reads
  as zeros, and reset does not work. The agent removed the debug flags and disabled the loop.
- **Why it was wrong.** The owner rejected the stop (section 5). A re-audit of the whole
  code path one hour later found that the earlier "proofs" were not proofs:
  1. The driver never tells the firmware where to save its state on a GB20B hibernate.
     The message that carries that address (`FBSR_INIT`) is sent on other chips and is
     skipped for this one.
  2. The display carveout is not in the hibernation image at all.
  3. A real hibernate needs no power button: `/sys/power/disk` has a `reboot` mode. The
     image is written, the machine restarts by itself, the boot firmware re-initialises
     the SoC, and the image is restored.
  4. The resume function returns "OK" even when the firmware boot fails, so the live
     test's status values had meant nothing. Some error messages in the live tests came
     from the compositor freeing buffers into a suspended driver, which cannot happen in a
     real hibernate where user space is frozen.

  The notebook header of the old summary now reads "SUPERSEDED - this conclusion was WRONG".

### 2.3 Does any firmware state survive S4? (iterations 25 to 34)

- **Patch 0005 (iteration 24/25).** Send `FBSR_INIT` on the zero-FB hibernate path; save
  every non-zero page of the display carveout at freeze and write it back at restore;
  skip the shutdown hook when frozen; resume the GPU if hibernation fails after the snapshot.
- **Live tests.**
  - `gpucycle25a`: `FBSR_INIT` returned `0x57` (object not found). Reading the firmware
    showed the GB20B firmware runs the discrete-GPU handler, which needs a system memory
    handle. Fixed in the next module.
  - `gpucycle26a`: status `0x0`, but nothing was saved (the save buffer held only its own
    page tables). Resume still timed out.
  - `gpucycle27a`: the protected region is not readable by the CPU after unload either,
    so the driver cannot save it itself.
- **Driver 620.85.02.** At the owner's direction the work was ported to 620.85.02 (patch
  `0006` is the full 615 patch that was ported). The live test `nv620trial1` failed in
  exactly the same way. The notebook's conclusion: "620 firmware = 615 firmware for this problem".
- **First real cycle with the new code (`hibsess31a`).** Entry, automatic restart and
  image restore worked without a power button. The carveout save and restore worked
  (36257 pages, mismatch 0). The save buffer survived the image and was empty. The
  firmware did not complete the resume from a freshly reset chip either.
- **Windows as the reference.** The owner authorized read-only access to the Windows
  partition (section 5). Findings:
  - The Windows driver contains the same low-level GPU boot firmware (FMC), byte for
    byte, as Linux 615.71.09. The Windows event log shows two full hibernates and resumes
    with it. So the firmware was *not* the blocker.
  - Hypothesis "Windows uses the standby path and the OS or platform carries the protected
    memory through S4" (called H32): **refuted** twice. The protected region never becomes
    CPU-readable (`wprprobe1`), and the UEFI memory map does not list the carveouts at
    all, so Windows cannot be saving them in its hibernation file.
  - The Windows hibernation file itself was unusable (only noise). Dead end.
  - Disassembly of the Windows driver found no visible difference from the open source on
    this path. Which driver state Windows really uses at S4 was **never determined**.
- **New tool: GSP firmware logs.** The firmware's log buffers can be read from kernel RAM
  (`gsplog-dump.sh`, decoder `gsplog-decode.py`). No format strings ship with the driver,
  so each record is matched to its call site in the firmware disassembly.
- **Finding (iteration 34).** During a hibernate-mode resume nothing at all is logged by
  the firmware: the low-level boot code never starts GSP-RM. An earlier theory, "a pointer
  is NULL, so the lower layer is never told to save", was disproved by the firmware log.

### 2.4 The turning point: boot the firmware cold (iterations 35 to 42)

- **Test `hibsess34a`:** hibernate through the standby path, real cycle, automatic restart.
- **Finding.** After the real reset the low-level firmware released lockdown and started
  GSP-RM, but **cold**: the firmware sat in its init loop waiting for the `GSP_INIT`
  message, while the kernel waited for "resume done". A deadlock, not a dead chip.
- **Meaning (notebook).** No GSP state survives S4 on this chip in any mode, but the chip
  and firmware are perfectly bootable from inside the restored kernel. This matched a
  question the owner asked at that moment: can the driver be treated as a fresh boot
  instead of a wake-up?
- **Patch 0007 (cold-init probe).** After a non-normal boot on a zero-FB chip, do not
  wait for "resume done": re-create the command queue and send `GSP_INIT`.
- **Three cycles with little or no data:**
  - `35a`: dark screen, no log at all. Probable cause (not proven): a crash in the
    restored kernel jumped into the crash-dump kernel, whose memory is not in the image.
    The test script now unloads the crash-dump kernel before each cycle.
  - `37a`, `39a`: the restored kernel ran and thawed user space, but all NVMe I/O hung,
    so nothing reached the disk (see 2.5).
  - `38a`: the boot refused the image, "hardware signature mismatch" (see 2.6).
- **New tool: `hibefilog`.** A small static program that copies selected kernel lines and
  NVMe state into EFI variables. It needs no disk. Its first version filled up with
  power-management timing noise before the interesting lines arrived, and it never
  detected the resume because the wall clock does not jump after a restore on this
  machine. Both were fixed.
- **`40a`:** the cold-init code never sent `GSP_INIT`. The driver frees the input buffers
  after the first boot (error `0x9e`). A bug in the new branch, not in the firmware.
  **Patch 0008** rebuilds the input.

### 2.5 NVMe hangs after restore: lost MSIs (iterations 38 to 52)

- **Symptom.** In some runs the restored kernel ran but the NVMe queue never restarted;
  after about 120 s the hung-task detector panicked. In other runs with the same module
  and parameters the disk was fine.
- **Clue (`42a`).** "completion polled" for an NVMe admin command, and a card reader
  returning -110 on restore. Both devices use MSIs through the GIC ITS.
- **Hypothesis 1 and patch 0009 (kernel hib5).** The ITS registers are restored, but what
  the ITS caches (device and event mappings) still belongs to the loader kernel. Fix:
  replay all device and event mappings in the restored kernel.
  `45a` passed the NVMe part, and the notebook first wrote "The NVMe hang is solved".
- **It was not solved.** `47a` hung again. The real cause: the GIC **redistributors**
  keep the loader kernel's LPI table addresses. These early allocations do not land at the
  same address in every boot. `45a` had worked because the addresses matched by luck.
- **Patch 0011 (hib6).** Reprogram the redistributor table registers on resume.
  `49a` failed in the same way: the pending-table register took the new value on all 20
  CPUs, but the property-table register did not. The agent's reading (not proven): that
  register ignores writes while any redistributor still has LPIs enabled.
- **Patch 0012 (hib7).** Disable LPIs on all other redistributors first, then reprogram.
  From `51a` on the NVMe hang did not come back.
- **Still unproven.** In the recorded runs after hib7 the property-table address matched
  by luck, so the notebook says the property-table write "is still unproven".

### 2.6 The FACS signature rule (iterations 39 to 57)

- **Symptom.** Twice (`38a`, `56a`) the boot kernel refused a good image: "hardware
  signature mismatch". The ACPI FACS hardware signature had a different value on that boot.
- **Hypothesis (wrong).** The signature changes on a boot after a panic or while crash
  variables exist in NVRAM. The very next iteration disproved it (a boot after a panic
  had the normal value).
- **Interim rule.** "Only test when the FACS signature has the baseline value". This cost
  attention on each boot and did not prevent `56a`.
- **Fix.** A tiny module (`hibsig`) zeroes the kernel's copy of the signature before
  each cycle, so the image is written without a signature check. The rule became obsolete.
  The cause of the changing signature is still unknown ("firmware").

### 2.7 Why the fresh firmware answered GSP_INIT with 0x40 (iterations 43 to 54)

- **Symptom.** `GSP_INIT` was sent, and the cold firmware answered `0x40` (invalid state)
  after 0.4 to 0.9 s. Then the GPU core was dead.
- **Cause 1 (`45a`, with the firmware log).** The kernel marks the boot as a
  power-management transition in the firmware's arguments. The fresh firmware then takes
  its restore path on data that is not there. **Patch 0010** adds a "cold-normal" boot
  mode: normal arguments, normal boot mode, then `GSP_INIT`.
- **Still 0x40.** `47a`, `49a` and `51a` gave no firmware log (NVMe hang, or the test
  script was stuck inside a driver notifier). `52a` was the first run with all logs on disk.
- **Cause 2, the root cause (`52a`).** The kernel frees its copy of the external
  microcode archive (about 58 MB) right after the first `GSP_INIT`. On the second init the
  firmware gets "no archive" and silently skips registering its loader; the first
  component that needs a microcode image then asserts. An earlier note that "no code
  stores to that pointer" was **wrong**; the stores were found in the init function.
- **Fix: patch 0013.** Keep the archive allocated on zero-FB chips. It is normal RAM, so
  it travels in the hibernation image.
- **Result (`54a`).** `GSP_INIT status=0x0`. A fresh GSP-RM was initialised from a
  restored kernel. It had none of the kernel's objects, and the display driver crashed.

### 2.8 Record and replay (iterations 55 to 71)

- **Design.** In this driver every normal RPC to the firmware goes through one function.
  So "all RPCs since boot, minus those for objects that were freed since" is what a fresh
  firmware needs to end up with the same objects.
- **Patch 0014.** Record every RPC from boot; drop the records of an object and its
  children when it is freed; after the cold `GSP_INIT`, send everything again and compare
  each answer with the first boot. About 1700 RPCs, replayed in about 0.4 s.
- **The bug that looked like a firmware refusal (`57a`, `59a`).** The fresh firmware
  refused every device allocation with `0x1f` (invalid argument); 1590 of 1767 replayed
  RPCs did not match. The notebook asked "why does the fresh GSP-RM refuse devices?" and
  listed firmware-side theories. A diagnostic module (patch `0015`) sent a hand-made
  device allocation, and the firmware accepted it. The cause was a **recorder bug**: the
  length field in an allocation's header does not include its parameters, and the recorder
  copied only that many bytes. **Patch 0016** records whole queue elements. Mismatches
  dropped from 1530 to 35.
- **The loop hit its limit here** (iteration 60 of 60) with this fix installed and
  untested. The owner raised the limit (section 5).
- **Second recorder bug (`63a`).** Two internal channel allocations failed. The driver
  gives the firmware a page directory through a temporary handle: allocate, one control
  call, free. The recorder had pruned all three at the free. The notebook: "a control
  whose effect outlives its handle (watch for more)". **Patch 0018** keeps that trio.
- **State load.** One resume-time control (re-enable channel scheduling) fails on a
  firmware that never had scheduling disabled. **Patch 0017** makes the cold state load
  log failing engines and continue; patch `0018` skips that one control.
- **Third replay problem (`66a`).** The first script PASS, but about 30 s later the
  desktop stalled in 27.7 s steps: an internal channel executed nothing. Suspect: the
  recorder had also recorded the controls of the *suspend itself*, and the replay re-sent
  them. **Patch 0019** stops recording controls sent on the power-management path. In
  `67a` the stall was gone.
- **Channel and graphics context state.**
  - The replayed channel allocations make the fresh firmware rewrite each channel's
    control block. Patch `0018` saves and restores it around the replay (15 of 18 channels
    needed it).
  - `67a`: a graphics exception (Xid 13) on the 3D channels one second after thaw. The
    agent's reading: the fresh firmware overwrites every graphics context buffer with its
    default image. **Patch 0020** copies all per-context buffers before the replay and
    writes them back (8 of 16 changed).
- **Result (`71a`, 2026-12-04 about 20:54).** First real pass: session, applications and
  the agent's own session survived, no GPU error, audio back after a sound-server restart.

### 2.9 The display resume hang (iterations 65 to 91)

This was the longest single problem: about 25 iterations.

- **Symptom.** In about half of the fresh-boot runs, the write to `/sys/power/state`
  did not return. The display driver's resume printed "Lost display notification" and
  then took 336 s (213 s + 120 s). Afterwards `nvidia-smi` hung. The notebook's score
  without the final fix: 8 good, 10 hangs. (That score list starts at 69a and leaves out
  65a, the first run with this hang.)
- **Wrong model 1: an endless loop in the display driver (patch 0021).** A retry loop
  with no timeout was bounded to 4 s. In the next hanging run the new message never
  printed: wrong loop.
- **Diagnostics.**
  - Patch `0022`: step markers and a trace of slow or failed controls during display resume.
  - A read-only GPU register tool (`rr.py`) and saved register dumps of the stuck state.
  - Patch `0024`: register dumps at four points before the display driver starts.
    Result: good and bad runs are **identical** until the display driver's first update.
    Several "stuck-only" register values from the iteration before turned out to be
    normal (a recorded correction).
  - Patch `0025`: a kernel thread that polls 37 display registers every 30 microseconds
    for 8 s and logs each change.
- **What the traces showed.** The first update after resume shuts down the display head
  that the boot firmware had lit. The firmware handles the first stage of the modeset
  sequence; in bad runs the second stage is never raised and the head's frame counter stops.
  Every later panel control then waits 30 s inside the firmware. 11 controls of 30 s
  explain the 336 s.
- **Wrong model 2: vblank phase (patches 0026, 0027).** With two samples, the agent
  modelled the hang as a race between the update and the vertical blanking phase, and
  built a mechanism to issue the update exactly 2.0 ms after the end of vblank.
  - `82a` passed, but the sync had fired on the wrong kickoff, and its timing contradicted
    the model. Notebook: "my iter81 model ... is WRONG".
  - `83a` passed with the sync working. `84a` hung with the *same* synced timing, event
    for event. Notebook: "the KICK PHASE IS NOT THE CAUSE".
- **Wrong model 3: frame count parity.** "Good = even number of frames, bad = odd"
  (5 of 5 samples). `85a` disproved it. Notebook: "WRONG too".
- **Wrong model 4: order of two register events.** Disproved by `86a`.
- **The question that led to the answer.** A normal boot does the same takeover of the
  firmware-lit head and had never hung in about 85 boots. What is different?
  Patch `0028` traces every boot. Difference found: at boot, four head registers are
  running during the takeover; in a resume they have already been changed, and the
  register dumps from earlier iterations showed they were changed **by the RPC replay**.
- **Root cause (`87a`, patch 0029).** A watch on those registers during the replay named
  the RPCs. The replay re-runs two complete display modeset transactions from the first
  boot (link training, stream configuration and so on, plus 111 AUX transactions) on the
  firmware-lit head, without the display channel updates that belonged to them. The fresh
  firmware is left with a half-done modeset before the display driver starts. The display
  driver redoes all of this itself during its resume anyway.
- **Fix.** A list of 15 display control commands that the replay leaves out
  (`surface_hib_replayskip`, set through a `modprobe.d` file; no rebuild was needed).
- **Result.** `88a` to `91a`: four passes in a row, display resume about 0.7 s each
  time. With the old coin flip, four by luck would be about 6 % (notebook's figure).
  Goals 1 and 2 were declared met for automatic-restart mode at iteration 91.
- **Kept but not needed.** The vblank sync code stays in the installed modules. The
  notebook calls it "harmless but ... no fix".

### 2.10 Display carveout and the first artifacts (iterations 74 to 75)

- **Symptom.** In the passing run `74a` the owner saw video artifacts.
- **Cause.** The carveout save from patch `0005` had never run since the switch to the
  standby-style path: the query for the carveout regions sat inside a block that only
  runs in the other mode. The log line "no carveout regions, nothing saved" had been in
  every run and had been noted twice as "to check later".
- **Fix: patch 0023.** Move the query; also verify the carveout after the driver resume.
  `75a`: 29738 pages saved, mismatch 0 before and after the cold firmware init.
- The "Ubuntu error" the owner saw in the same run was a crash-report dialog for old
  crash files, not a new crash (see 2.14).

### 2.11 Second cycle in the same boot: the audio DSP power controller (iterations 71 to 94)

- **Symptom.** `71b` (second cycle in one boot) crashed in the display driver during
  suspend and was parked. `91b` and `92c` showed the real chain:
  1. During the freeze, powering up the three audio DSP devices timed out in the SoC's
     power controller (SSPM): 10 s per command, then the freeze was aborted.
  2. An aborted freeze is followed by the *restore* callbacks, so the NVIDIA driver ran
     its cold resume on a GPU that had never been power-cycled. The GPU firmware panicked.
  3. The display driver crashed on the dead driver core. This was the `71b` crash.
- **Hypothesis.** After a restore the power controller is fresh and only knows the
  devices that the loader kernel registered. The audio driver is a module that loads after
  the loader kernel has already read the image, so the three DSPs are unknown to it.
- **A test that seemed to refute it, then did not.** In iteration 92 the agent powered a
  DSP without re-registering it and it worked, so it wrote "my guess is WRONG". But it had
  re-registered a *different* DSP first. Re-reading its own test, it reopened the guess:
  "the control test there was NOT clean". A clean control in `93a` confirmed it
  (10.85 s timeout).
- **Fix: patch 0030.** The audio DSP driver's restore callback re-registers its device
  with the power controller. `94a`, `94b`, `94c`: three cycles in one boot, all pass.
- **Left open.** The NVIDIA driver still does a cold resume after an aborted freeze, and
  the display driver still crashes when the driver core resume fails.

### 2.12 USB dead after resume (iterations 94 to 97)

- **Symptom.** From the start, the four xHCI controllers could not be re-bound after a
  resume ("wait clocks timeout", -110). The test script had always unbound them before
  the cycle. USB stayed dead until the next reboot.
- **Finding.** Only one status bit was missing: the USB3 MAC clock from the PHY.
- **Model.** The driver's freeze callback puts the controller into its lowest power
  state. That powers down a shared PHY which only the boot firmware knows how to set up.
  In an automatic-restart hibernate the *loader* kernel does this just before it hands over.
- **Fix: patch 0031.** Hibernate freeze only stops the controller, with no low-power
  entry. The initramfs was rebuilt because the loader kernel must run the new module.
  `95a`: USB alive after resume with the controllers left bound. Notebook: "the D3 model
  was right".
- **A new one-off failure (`95b`).** Second cycle with the controllers bound: the loader
  read the image completely, then the restored kernel died with no log line, and the board
  reset. The firmware's error record (ACPI BERT) was found as a new data source, but its
  record types were not decoded. **Patch 0032** (diagnostic) serialises the four restores
  with step markers. The death did not repeat: `96a` to `96e` passed with and without
  the delay. The notebook's status: "OPEN rare failure (or a one-off)", cause unknown.

### 2.13 Production integration (iterations 97 to 98)

- **Script.** `surface-hibernate.sh` is the test script without diagnostics. It checks
  that the patched modules and the skip list are present, sets the two module parameters
  for the cycle and puts them back, unloads Wi-Fi, unbinds the console and SoundWire, arms
  the hardware watchdog, unloads the crash-dump kernel, zeroes the signature, hibernates,
  and afterwards rebinds SoundWire and restarts the sound server.
- **systemd.** Drop-ins make the script the `ExecStart` of `systemd-hibernate.service`
  and remove the stock NVIDIA sleep hook from `nvidia-hibernate.service`.
  - First try: the script refused to run, safely. Its own check looked for a file that
    does not exist on this machine (the driver uses kernel notifiers here).
- **polkit.** logind reported `CanHibernate=no` only because of a distribution polkit
  rule. A local rule allows it for local active users in the admin group.
- **Tests.** `prod97a` (direct unit start) and `prod97b` (through logind) passed.
- **Debug flags removed.** The panic and watchdog kernel flags were taken off the command
  line. `prod98a` and `prod98b`, two cycles in one fresh boot on the clean command line,
  passed. **DONE, 2026-12-05 03:42.** The loop disabled itself.

### 2.14 Re-opened: texture corruption, real power-off, lid, beeps (iterations 98b to 100)

- **Texture corruption.**
  - *Symptom (owner, 12-05 morning):* artifacts on the lock screen after resume. A
    screenshot through the desktop portal showed that every texture uploaded before the
    hibernate and not redrawn since (wallpaper, icons, glyphs) was damaged in aligned
    8x8-pixel blocks.
  - *Cause in the source:* on a hibernate resume the firmware zeroes the backing store
    of the compression tags, so compressed surfaces read back as garbage. The notebook
    labels the link between this and the symptom as "an inference" to be tested.
  - *Fix: patch 0033.* A parameter (`surface_hib_nocompr=1`) makes every GPU mapping
    use the uncompressed kind.
  - *Test:* `prodA99a` gave a clean screenshot comparison, but only the top bar and
    terminal glyphs were on screen. The check for `prodA99b` was not done (the screen was
    locked, the screenshot was black). Wallpaper and dock were never checked by
    screenshot. The owner later said "all was fixed" and asked for no more screenshots.
- **Earlier screenshot dead end (iteration 74 to 75).** `gnome-screenshot` hung and the
  shell's D-Bus screenshot interface was denied. The agent first suspected the resume,
  then found it did not work on a fresh session either. The desktop portal worked.
- **Real power-off.**
  - Until then every cycle used automatic-restart mode. The owner asked for no more such
    cycles, a real power-off, and hibernate on lid close (section 5).
  - The default was switched to power-off and the lid configuration installed **before**
    a single power-off cycle had been tested, at the owner's "install". The notebook says
    so plainly: "SHUTDOWN MODE IS STILL UNTESTED".
  - `lidA99c`: the owner closed the lid and nothing happened. Cause: the loop's own
    `systemd-inhibit` block included the lid switch. The same block had earlier made the
    new menu item "do nothing". `start.sh` was changed to inhibit only idle; the session
    had to hand over to a new one to drop the lock.
  - `lidA100a` (first power-off cycle, started by the lid): pass.
    - *A wrong doubt, recorded and corrected:* the cycle took 18 s by the system clock,
      so the agent wrote that the machine was off "at most ~10 s" and might have restarted
      by itself. The time daemon then reported the clock wrong by 72.5 s: the system
      clock does not count the off time. Notebook: "my ... doubt above was WRONG".
  - *Worry:* the hardware watchdog stays armed into the power-off; could it switch the
    machine on in a bag? `lidA100b`: off for about 2 h 28 min, stayed off, resumed. The
    notebook: "bag risk closed".
- **Clock not stepped after resume.** After `lidA100b` the clock stayed 2.5 h slow: the
  system clock does not count off time, the RTC is unusable on this machine, and the time
  daemon only slews. Fix: the script starts a one-shot unit after resume that waits for
  time sync and then steps the clock. Tested by hand; "not yet seen inside a real cycle".
- **Crash-report dialogs.** The owner reported an "error report ... kernel crash" dialog
  many times after each hibernate. Cause: the script reloads the crash-dump kernel after
  resume, which touches the crash directory, which makes the desktop offer every *old*
  crash report again (5 kernel crash reports from the debugging days). No new crash had
  happened. Fix: the old reports were moved to an archive directory (nothing deleted).
  `lidA100b`: no dialog.
- **Beeps.** One long beep when hibernate starts, three short ones before power-off, at
  the owner's request (so they can tell with the lid closed that the laptop really
  hibernates). The three short beeps come about 15 s before the image is on disk, and the
  owner measured about 40 s until the machine was really off. Sound needs user space and
  the SoundWire amplifier, and both are gone before the image is written. Where the last
  ~25 s go was not measured; a diagnostic module (`offdiag`) was loaded for the next
  cycle. This is where the notebook ends.

---

### 2.15 Re-opened: frozen desktop after a long uptime (iteration 101)

On 2026-12-07 a hibernate (lid close) on a boot that had been up about two days
resumed the kernel, but the desktop froze: nvidia-modeset failed to allocate
its display object (`0x33`) and oopsed in `DisableRemainingVblankSyncObjects`.

- *Cause.* The resume rebuilds the GPU state by replaying every RM RPC recorded
  since boot (patch 0014). The record had a fixed 192 MiB cap, and every record
  took a whole 4 KiB queue element (patch 0016). Normal desktop use adds about
  0.7 records a second on long-lived objects, so the record filled up after about
  20 hours (`rpcrec: over 201326592 bytes, recording stopped`), and the resume
  logged `record incomplete, no replay`. All earlier tests ran on boots only a few
  hours old, so none of them came near the cap.
- *Fix: patch 0034.* A control RPC carries all its parameters inside the header
  length (only `GSP_RM_ALLOC` needs the whole element), so control records now
  keep just those bytes, and the replay sends the rest of the element as zeros.
  The cap is now 1 GiB. Recorder state is readable in
  `/sys/module/nvidia/parameters/surface_hib_rec_{broken,kb,live}`, and a
  `rpcrec[grow]` statistics line every 16384 records shows what accumulates.
  `surface-hibernate` now refuses to hibernate, with a critical desktop
  notification, when the record is broken, instead of freezing the session.
- *Status.* Installed; the zero-padded replay has not run in a real cycle yet.
  The record still grows with uptime; pruning what really accumulates is open.

## 3. Tables

### 3.1 Iterations

Times are from the notebook. Abbreviations: FAIL = no pass; "hang" = display resume hang (2.9).

| Iteration | Date | Topic | Outcome |
|---|---|---|---|
| 0 (manual) | 12-03 evening | `hibtest6` without drivers; first session test launched | kernel hibernate works without the session |
| 1 | 12-03 | no log; the owner suspended the machine | - |
| 2 | 12-03 | `hibsess1` | FAIL: xHCI freeze error on a 2nd PM cycle; xHCI unbind added |
| 3 to 5 | 12-03 | `hibsess2` to `hibsess4`; idle and console theories | FAIL x3; idle theory dropped; console unbind added |
| 6 | - | does not exist in the run log or notebook | - |
| 7 | 12-03 | `hibsess5`; live GPU sleep tests; `pm_test=freezer` | FAIL; "hang after sync" found to be a journal artifact |
| 8 to 10 | 12-03 | `pm_test` devices, platform, core | all stages OK; dry runs kill the GPU on the restore path |
| 11 to 12 | 12-03 night | `test_resume`; kernel hib4 (patch 0002) | image write works; hang located in power-off |
| 13 | 12-04 00:30 | `hibsessreal1` | image, power-off, restore OK; GPU firmware does not resume; patch 0003 |
| 14 to 16 | 12-04 | dry run of 0003; `hibsessreal2` | dry run PASS; real run hung on entry |
| 17 to 18 | 12-04 | `hibdbg`, watchdog (0004); `hibsessreal3` | restored kernel silent |
| 19 to 23 | 12-04 | live simulations: `gpusim1`, `gpucycle1` to `3` | gpusim invalid; live repro of the lockdown timeout; FLR kills the GPU |
| 24 | 12-04 12:40 | "blocked by firmware" stop; then re-audit (0005) | conclusion overturned one hour later |
| 25 to 29 | 12-04 | `gpucycle25a/26a/27a`: FBSR_INIT | accepted after a fix, but nothing is saved; protected region unreadable |
| 30 to 31 | 12-04 | driver 620.85.02 built and tried live (0006) | same failure as 615 |
| 31 to 32 | 12-04 | `hibsess31a`: first real cycle in restart mode | entry and restore hands-free; carveout OK; firmware resume fails |
| 32 to 34 | 12-04 | Windows driver and firmware comparison; firmware log tool | same FMC as Windows; two hypotheses refuted |
| 35 | 12-04 | `hibsess34a` result | firmware boots cold and waits for GSP_INIT; patch 0007 |
| 36 to 40 | 12-04 | `35a`, `37a`, `38a`, `39a`: little or no data | NVMe hang; signature refusal; `hibefilog` built and fixed |
| 41 to 42 | 12-04 | `40a` | GSP_INIT never sent (freed input); patch 0008 |
| 43 to 44 | 12-04 | `42a`; ITS replay (0009, hib5); disk partition side task | GSP_INIT 0x40; MSI loss identified |
| 45 to 46 | 12-04 | `45a` | NVMe OK (by luck); 0x40 cause 1 (PM flag); patch 0010 |
| 47 to 50 | 12-04 | `47a`, `49a`; redistributor tables (0011 hib6, 0012 hib7) | NVMe hang twice more; real cause found |
| 51 to 53 | 12-04 | `51a`, `52a` | NVMe OK; 0x40 root cause (freed microcode archive); patch 0013 |
| 54 to 55 | 12-04 | `54a` | GSP_INIT 0x0; fresh firmware has no objects; record/replay (0014) |
| 56 to 57 | 12-04 | `56a`; `hibsig` | signature refusal again; workaround module |
| 58 to 60 | 12-04 | `57a`, `59a`; diagnostics (0015); recorder fix (0016) | "firmware refuses devices" was a recorder bug; loop hit limit 60 |
| 61 to 64 | 12-04 | `61a`, `63a`; patches 0017, 0018 | mismatches 1530 to 35; second recorder bug found |
| 65 to 66 | 12-04 | `65a`, `66a`; patch 0019 | session survives; first script PASS (not real); first display hang |
| 67 to 68 | 12-04 | `67a`; patch 0020 | Xid 13; graphics context buffers restored |
| 69 to 71 | 12-04 | `69a`, `70a`, `71a`; patch 0021 | 2 hangs; first real PASS (71a) |
| 72 to 73 | 12-04 | `71b`, `72a`; patch 0022 | 2nd-cycle crash parked; hang; bound was on the wrong loop |
| 74 to 75 | 12-04 | `74a`, `75a`; carveout fix (0023) | PASS with artifacts; carveout fixed; hang analysed in firmware |
| 76 to 80 | 12-04 | `76a` to `80a`; patches 0024, 0025 | 3 PASS, 2 hangs; good and bad register traces captured |
| 81 to 85 | 12-04 night | `82a` to `85a`; vblank sync (0026, 0027); wide trace (0028) | 2 PASS, 2 hangs; three timing models disproved |
| 86 to 87 | 12-05 00:20 | `86a`, `87a`; replay watch (0029) | 2 hangs; replay found to redo two modesets |
| 88 to 91 | 12-05 01:00 | `88a` to `91a` with the skip list | 4 PASS in a row; goals 1+2 met; `91b` FAIL |
| 92 to 94 | 12-05 | `92a/b/c`, `93a`, `94a/b/c`; audio DSP re-probe (0030) | multi-cycle bug found and fixed |
| 94 to 95 | 12-05 | xHCI freeze without D3 (0031); `95a`, `95b` | USB works after resume; one unexplained death |
| 96 to 97 | 12-05 | diagnostic (0032); `96a` to `96e`; production path; `prod97a/b` | 7 PASS; death not reproduced; debug flags removed |
| 98 | 12-05 03:33 | `prod98a`, `prod98b` on a clean command line | PASS x2; DONE 03:42; loop disabled |
| 98b | 12-05 morning | owner reports artifacts; patch 0033; menu extension | loop re-enabled by the owner |
| 99 | 12-05 | `prodA99a/b`; lid and power-off settings installed; `lidA99c`; beeps | 2 PASS; lid blocked by the loop's own inhibitor |
| 100 | 12-05 12:00 to 15:10 | `lidA100a`, `lidA100b`; crash dialogs; clock; `offdiag` | 2 PASS in power-off mode; beep timing open |
| 101 | 12-07 | owner report: frozen desktop after resume on a 2-day-old boot; patch 0034 | RPC record overflow found and fixed; new module not yet tested in a cycle |

### 3.2 Patches

| Patch | Target | What it does | Status at the end |
|---|---|---|---|
| 0001 | kernel, arm-smmu-v3 | reset the SMMUs on hibernation restore | in use (restore-only version) |
| 0002 | kernel, hibernate + PCI | flush the image; skip the `nvidia` shutdown hook when hibernating | in use |
| 0003 | nvidia | zero-FB hibernate through the standby path | replaced by a module parameter (`surface_hib_mode`) |
| 0004 | kernel, sbsa_gwdt | hardware watchdog keeps running through hibernate, re-armed after restore | in use |
| 0005 | nvidia | FBSR_INIT on zero-FB hibernate; display carveout save/restore; frozen-shutdown skip | carveout part in use; FBSR path not used by the final mode |
| 0006 | nvidia | full 615 patch at iteration 27 (also ported to 620.85.02) | base for later patches |
| 0007 | nvidia | cold-init probe: send GSP_INIT after a non-normal boot | in use (extended) |
| 0008 | nvidia | rebuild the GSP_INIT input buffers | in use |
| 0009 | kernel, GIC ITS | replay device and event mappings after restore | in use |
| 0010 | nvidia | "cold-normal" boot mode (normal firmware arguments) | in use (`surface_hib_bootmode=4`) |
| 0011 | kernel, GIC | reprogram redistributor LPI tables after restore | in use |
| 0012 | kernel, GIC | disable LPIs on all redistributors first | in use |
| 0013 | nvidia | keep the external microcode archive on zero-FB chips | in use |
| 0014 | nvidia | record and replay all RPCs | in use |
| 0015 | nvidia | replay diagnostics | diagnostic |
| 0016 | nvidia | record whole queue elements (recorder bug fix) | in use |
| 0017 | nvidia | cold state load logs failing engines and continues | in use |
| 0018 | nvidia | keep the page-directory copy; skip the scheduling toggle; save/restore channel state | in use |
| 0019 | nvidia | do not record PM-path controls; channel diagnostics | in use |
| 0020 | nvidia | save and restore graphics context buffers around the replay | in use |
| 0021 | nvidia-modeset | bound a connect-state retry loop to 4 s | wrong loop; never fired |
| 0022 | nvidia-modeset | step markers and control trace during display resume | diagnostic |
| 0023 | nvidia | carveout save also in the standby-style mode | in use |
| 0024 | nvidia | display register dumps at four points | diagnostic |
| 0025 | nvidia | display register change trace | diagnostic |
| 0026 | nvidia + nvidia-modeset | sync the first display update to a vblank phase | model disproved; still installed |
| 0027 | nvidia-modeset | sync every display kickoff during resume | model disproved; still installed |
| 0028 | nvidia + nvidia-modeset | boot trace and wide register trace | diagnostic; still installed |
| 0029 | nvidia | replay watch; runtime replay skip list | skip list is the fix for 2.9 |
| 0030 | snd-sof-mt8901 | re-register the DSP with the power controller on restore | in use |
| 0031 | xhci-plat | hibernate freeze without low-power entry | in use (through the 0032 build) |
| 0032 | xhci-plat | serialised restore with step markers | diagnostic; installed build |
| 0033 | nvidia | no GPU memory compression | in use (`surface_hib_nocompr=1`) |
| 0034 | nvidia + script | compact RPC records, 1 GiB cap, overflow guard | installed 2026-12-07; first cycle pending |

---

## 4. How the autonomous loop worked

### Mechanics

- **Start.** A GNOME autostart entry opens a terminal and runs `fix/autoloop/start.sh`
  on every login. The machine logs in automatically after a reboot.
- **Switch.** The script does nothing unless the file `autoloop/ENABLED` exists. Removing
  that file stops the loop. The loop removed it itself when it stopped (iterations 24, 60,
  98); the owner's decisions put it back.
- **Counter and limit.** The iteration number is kept in `autoloop/state`. Above `MAX`
  the script refuses to start. `MAX` went 15, 30, 60, 120.
- **The session.** The script waits 20 s for the desktop to settle, then starts the AI
  coding agent with the text of `autoloop/prompt.txt` and "(iteration N of max MAX)".
  The agent runs without permission prompts and has password-less `sudo`.
- **Inhibitor.** The agent runs under `systemd-inhibit`. At first it blocked idle, sleep
  and the lid switch; from iteration 99 it blocks only idle (see 2.14).
- **The prompt.** A few lines: read the notebook, check the result of the last test,
  append to the Log, fix what failed, launch the next test, continue until done or a stop
  rule hits. It was edited at least three times to point the next session at a specific block.

### Notes to the next session

A reboot or a failed resume ends the agent's session. The next one starts with no memory
of it. Everything therefore lives in files:

- **The notebook (`LOOP.md`).** Goal, rules, then a log. Each entry states the result of
  the last test with the evidence, the change made (with backup paths and module
  checksums), and a "NEXT ITERATION" block: sanity checks to run after boot, the exact
  test command, and how to read each possible outcome (cases a, b, c). Rollback commands
  for a module that might break the desktop are written *before* the reboot.
- **Status blocks at the top.** When the situation changed (stop, re-enable, done,
  re-opened), a block was added at the top of the Log, and outdated blocks were marked
  "OUTDATED" or "SUPERSEDED" instead of being deleted.
- **Memory notes.** A small set of files that the agent's tool loads in every session:
  project state in one long line per result, and the owner's standing instructions.
- **"If you are a new session" lines.** Before a risky test the entry says what a new
  session should do first, for example put a desktop setting back to the owner's value.
- **Tests run detached.** Every test is started as a transient systemd unit with a 30 s
  delay and a new unit name, so it does not depend on the agent's terminal.
- **Surviving sessions.** From `65a` on, the agent's own session often survived the
  hibernate. The rule for that case was "just keep going", and iterations 66, 71, 74 to
  79, 88 to 97 contain results written by the same session that launched the test.

### Getting logs out of a machine that dies

| Tool | What it gives | Introduced |
|---|---|---|
| Journal with kernel monotonic timestamps | the entry side, until the journal daemon is frozen | iteration 8 |
| EFI pstore, kdump | panics of the running kernel | before the loop |
| `hibdbg` | kernel log on raw disk sectors, one slot per kernel instance | iteration 17 |
| Hardware watchdog (patch 0004) | a reset when any kernel wedges | iteration 17 to 18 |
| `hibefilog` | selected kernel lines and NVMe state in EFI variables; works with a dead disk | iteration 38 |
| GSP firmware log dump and decoder | what the GPU firmware did | iteration 33 |
| Early capture job in the test script | kernel log, firmware log and blocked-task stacks saved right after thaw | iterations 52, 62, 66 |
| Register tools (`rr.py`, traces) | display hardware state, read-only | iteration 75 onward |
| ACPI BERT record | the boot firmware's note about the previous reset | iteration 96 (types not decoded) |

### Recovery from failed resumes

- **Automatic-restart mode.** `/sys/power/disk = reboot` removed the power button from
  the loop: the image is written, the machine restarts, and the image is restored.
- **Layered timeouts.** The test script's own watchdog forces a reboot when the GPU is
  dead; the kernel's hung-task panic restarts after 30 s; the hardware watchdog (420 s)
  catches everything else. Each layer was tuned several times, because a layer that fires
  too early destroys evidence and one that fires too late leaves a black screen.
- **Fast bail-out.** After the owner twice found a black screen for minutes, the live
  test scripts reboot within seconds of a fatal GPU line.
- **Keep-alive for live debugging.** When the session survived but the display resume was
  stuck, the script disarmed the watchdog and kept the machine up as long as a file was
  touched, so the surviving session could inspect the stuck state.
- **Backups.** Every replaced module, kernel image, initramfs and script was kept
  (`hibernate-kernel/backup-*`, `*.bak-iterNN`). A grub fallback entry booted the
  previous kernel build.

### Lessons recorded in the notebook

- **Check what a test really proves.** The "firmware blocker" stop rested on a status
  value that is "OK" even when the boot fails, and on a simulation that cut the wrong
  power rail.
- **Missing log lines are not evidence.** "Hang after Filesystems sync" was only the
  journal daemon being frozen.
- **A pass can be luck.** `45a` (table addresses matched), `82a` (unsynced update
  passed), and any single pass while the hang rate was 50 %. The agent asked for four
  passes in a row before believing the display fix.
- **Suspect your own tooling first.** Three replay problems were recorder bugs. The
  EFI logger filled with noise. The test script failed a good run on its own debug lines.
  The production script refused to run because of its own check. The lid and the menu
  item were blocked by the loop's own inhibitor.
- **Controls are not clean.** The DSP test in iteration 92 "disproved" a correct guess
  because another DSP had been re-registered first.
- **Do not leave "to check later" lines.** "No carveout regions, nothing saved" was
  printed in every run for about 30 iterations before it was read as the bug it was.
- **`sync` before anything that can reset the board.** A watchdog reset test truncated
  two freshly written files to 0 bytes.
- **Ask what is different about the case that never fails.** The display hang was solved
  by comparing a resume with a normal boot, after four timing models had failed.
- **Clocks.** Notebook times were ahead by up to about an hour in places (the notebook
  notes this in iterations 33, 71 and 74). The system clock does not advance while the
  machine is off.

---

## 5. The owner's guidance

Everything below is recorded in the notebook or in the agent's saved notes. Quotes are
the owner's words as recorded there. Times are the notebook's and are approximate.

| When | Instruction or feedback | Effect |
|---|---|---|
| 12-03, before the loop | "do not reboot" (after a failed test) | no reboots or power tests without a fresh explicit OK; this rule applied again whenever the loop was disabled |
| 12-03 | "you have sudo" | the agent could install kernels and modules and reboot when allowed |
| 12-03 | "remove other options, make hibernate default" | the boot menu was cleaned up; the hibernate kernel became the default |
| 12-03 | asked for a Hibernate item in the GNOME menu | became the stretch goal |
| 12-03 | wants the SMMU patch sent upstream if it works | recorded as a plan; the notes say to ask for the owner's real name for the sign-off and never fill it in |
| 12-03 ~18:58 | "run a Claude session in this folder automatically after GNOME starts, so I'm not in the loop, and test until done" | the autonomous loop was built |
| 12-03, iteration 2 | asked for the screen to be locked right after automatic login (the machine was left unattended) | lock added to `start.sh` |
| 12-03 21:03 | "do not hibernate or reboot this time before I'll check" | loop paused; a pending test was cancelled 8 s after launch; a log review followed |
| 12-03 21:37 | "go test that" | loop resumed |
| 12-03 21:45 to 21:58 | answered "yes" to the next test; chose the live GPU-sleep test; approved the `pm_test` bisect | led to the journal-artifact insight |
| 12-03 23:58 | "yes" to reboot into the new kernel; wants the loop to keep going until done | limit 15 to 30 |
| 12-04 00:40 | pushed for a real fix: search the web, try a newer driver, debug the firmware | first driver patch (0003) |
| 12-04 10:58 to 11:05 | asked for a log review before anything else; corrected the agent: the machine had "stuck, not getting power off" | the agent's reading of `hibsessreal2` was reversed |
| 12-04 11:50 | keep the boot default on the kernel under test; debug the driver without real hibernate or the power button where possible; reboot and hibernate on its own; supplied a video of the failed boot | live GPU test tools |
| 12-04 ~13:20 | rejected the "firmware blocker" stop: "you need to fix hibernation finally"; "you MUST fix the driver yourself, having all debugging needed ... nvidia not pushing that and only support windows. we can also dig into windows firmware to borrow"; suggested the DGX Spark (GB10) sources as a reference; "review all we made ... find what we missed". The notebook also records that the owner switched the agent to a different model for this | the re-audit that found the real driver gaps (2.2) |
| 12-04 ~13:20 to 13:35 | "you have sudo to reboot and test hibernation, this session will be automatically loaded after reboot ... have NOTES for next session to test hibernation right after reboot"; "let's test 615 driver then, no need to port to 620 yet, let's reboot and see hibernation fix in safe/not real hibernate off as you suggested" | loop re-enabled, limit 30 to 60; the "note to the next session" format; live tests first, then automatic-restart mode |
| 12-04 ~13:55 | asked to reload the NVIDIA driver without a reboot | `nvidia-reload.sh` |
| 12-04 ~14:20 | "you need better firmware disasm work to see reasons and most likely 620 latest 2 days source code as base since they fixed more things there than we have at 615 driver" | 620.85.02 build; systematic firmware disassembly |
| 12-04, iteration 30 | after twice finding the screen black for minutes: asked for an audible signal | test beeps (1 per 10 s = running, 3 = rebooting, 2 = finished) and fast bail-out |
| 12-04 14:35 | "reboot happened after last try, but you promised beeping and 620 was not compiled yet, firmware was not researched in full not documented" | beep bug found and fixed (sound died with the desktop session); the firmware findings were written up; the owner then confirmed "beeps are fine" |
| 12-04 ~14:55 | "check the Windows partition which I unlock, to get newer firmware there, since Windows hibernates well"; then gave the disk-encryption recovery key and asked to keep it for later sessions | read-only access only; the key is kept in a root-only file and never copied into notes or logs; led to the key fact that Windows uses the same boot firmware |
| 12-04 ~16:10 | hint: "the difference may be in the Windows part as well (driver called by WinAPI/SDK)" | Windows platform drivers and registry checked; nothing GPU-related found |
| 12-04 ~16:20 | hint: "shared memory: the Windows memory manager may treat this chip's memory differently" | hypothesis H32; refuted by two tests (2.3) |
| 12-04 ~16:00 (iteration 35) | question: "can the system be restored from the image and the nvidia driver treated as a fresh boot, not a wakeup?" | matched the cold-boot finding of the same hour; this became the final design (interpretation: the notebook records the question and the finding side by side and does not say which came first) |
| 12-04, iteration 43 | "remove screenlock requirements after reboots / gdm I have them two times no needed while we debugging" | locks removed from the loop and test scripts |
| 12-04, iteration 43 | side request: shrink the Linux partition by 100 GiB and make a shared partition ("Yes, do it now", "exFAT") | one special boot (iterations 43 to 44); not part of the hibernate work |
| 12-04 ~19:40 | "continue with more loops until done" (after the loop stopped at its limit of 60) | limit 60 to 120; loop re-enabled |
| 12-04 ~21:10 | "disable beeping please, it is annoying, continue fixing" | test beeps off |
| 12-04 ~21:30 | "I saw video artifacts and ubuntu error, but seems like this is progress now"; "you can make screenshot and check video buffer if needed" | the carveout bug (2.10) was found; the passing run was not counted as clean |
| 12-05 morning | reported artifacts on the lock screen; "please start fixing and testing"; wants a power-menu Hibernate item that really powers off | loop re-opened with two tasks |
| 12-05 ~09:25 | "can you please also not to send hibenrates with instant reboot as you did, it may cause more issues" | no more automatic-restart cycles; only real power-off, announced first |
| 12-05 ~09:25 | lid close must hibernate, because suspend overheats in the backpack; the menu item "nothing happened" | lid configuration prepared; the menu item was found to be blocked by the loop's inhibitor |
| 12-05 ~09:40 | "install" | lid close = hibernate and power-off mode installed before the first power-off test |
| 12-05 ~noon | asked for beeps in the production path: one long at the start, three short before power-off | production beeps (separate from the test beeps, which stay off) |
| 12-05 ~noon | "close this session and open new one without this lock yourself, I'll close lid then" | handover to iteration 100 with a narrower inhibitor |
| 12-05 12:01 | "you can also stop making screenshots while loops, all was fixed" | no more screenshot checks; the artifact task was closed on the owner's word |
| 12-05 ~12:05 | "almost done, two small issues: ubuntu shows error report after hibernation many times, kernel crash" | crash-dialog cause found and fixed (2.14) |
| 12-05 ~12:15 and ~15:06 | heard the three beeps, but the laptop stayed busy for about 40 s after them; asks to move the final beeps as late as possible; after the long test: "all is OK" | timing analysis; `offdiag` module; open at the end |

Standing rules the agent derived from this feedback and saved for later sessions:

- Before declaring a vendor or firmware blocker: re-read the whole code path, check what
  the test actually proves, and list what was not verified.
- Prefer tests that do not need the owner to press the power button.
- Tell the owner in the terminal before a test that blacks the screen, when they are present.
- Never write to the Windows partitions.
- No reboot or power test without an explicit OK, except while the loop is enabled.

---

## 6. Open items and known limits at the end of the notebook

**Not finished**

1. **Final beeps come too early.** About 15 s pass between the beeps and the image being
   on disk, and about 25 s more (not measured) until the machine is off. A diagnostic
   module was loaded to time the power-off phase; its result is not in the notebook.
2. **The loop was not formally closed** after the re-opened tasks. The notebook has no
   closing summary for them and the `ENABLED` file was still present when this history
   was written.
3. **Clock step after resume** is installed and was tested by hand, but "not yet seen
   inside a real cycle".
4. **Texture fix verification is partial.** One clean screenshot comparison with only the
   top bar and terminal text on screen; wallpaper and dock were never checked by
   screenshot. The owner reported it fixed.

**Unexplained**

5. **`95b`:** one death of the restored kernel with no log, not reproduced in later
   cycles with USB controllers left bound.
6. **FACS hardware signature** changes on some boots; cause unknown. Worked around by
   not writing a signature into the image.
7. **GIC property-table write** after disabling all LPIs is unproven: the addresses
   matched by luck in the recorded runs.
8. **How Windows resumes this GPU from S4** with the same boot firmware was never determined.
9. **ACPI BERT record types** (0x2, 0x10) were not decoded.
**Known limits of the solution**

10. **An aborted freeze is not handled.** The restore callbacks run, the NVIDIA driver
    does a cold resume on a live GPU, the GPU firmware panics, and the display driver
    crashes. The audio re-probe is also sent a second time in that case (effect unknown).
11. **Workarounds, not fixes:** the Wi-Fi driver is unloaded around the cycle; SoundWire
    is unbound before and rebound after, and the sound server is restarted (the storm's
    root cause was not fixed); the console is unbound.
12. **GPU memory compression is off** on this machine all the time. (Interpretation: the
    notebook does not record a measurement of the cost.)
13. **About 58 MB** of microcode archive stays allocated in the kernel.
14. **The replay skip list** is a runtime parameter set from a `modprobe.d` file, not a
    module default. The list was built from this machine's panel and may not fit another
    display setup (interpretation).
15. **Diagnostics are still in the installed modules:** boot traces at every boot, the
    vblank sync code, the diagnostic build of the USB controller module.
16. **Everything is hand-installed.** A DKMS rebuild, or a kernel or driver update, will
    overwrite the modules. The work was done on 615.71.09; on 2026-12-07 the full
    set (through 0034) was ported to 620.85.02, see the cumulative 620 patch.
17. **Driver base.** The owner asked to base the work on 620.85.02; the stack that passed the
    final tests on 2026-12-05 was 615.71.09, because the Windows comparison showed that the
    firmware version was not the problem. On 2026-12-07 the owner moved the laptop to
    620.85.02 with all patches ported; two real power-off cycles passed on it the same day.
    Side effect: 620 resets the panel's luminance-control bit, see Known limits in the README.
18. **No wake alarm.** The RTC is unusable on this machine, so there is no timed wake-up
    and the clock must be corrected from the network after each resume.
19. **A logind hibernate locks the screen** (normal desktop behaviour).
20. **Housekeeping:** system log files grew to about 55 GB each during the tests; the
    notebook notes this for the owner and did not touch them.
21. **Upstream:** nothing was sent upstream. The SMMU restore patch has an unmerged
    upstream series covering the same ground; the notes plan a reply there.

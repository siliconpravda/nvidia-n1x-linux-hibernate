# Firmware RE findings (fork, 2026-12-04)
## 615.71.09 gsp_ga10x.bin layout (verified)
- .fwimage = file 0x40..0x19be040. Image: libos-v3.1.0 bootloader at 0 (file table at 0x69000), 7 libos kernels
  (order ga10x@0x6a000, gh100@0x97000, gb10x@0xc9000, gb10y@0xfd000, gb20x@0x12a000, gb20y@0x15e000, gr10x@0x192000;
  text va 0xffffffff92fff000), tasks: 0x1c6000, 0x1d1000 (small), GSP-RM 0x1dd000 (text va 0x1000000, 0xed2000),
  0x125f000, 0x1314000.
- GSP-RM unload (func 0x1add492): at 0x1add628 calls unload-mode fn 0x1ba19b4 -> (mode, srMetaAddr); then at 0x1add6a4:
  p = *(0x4194810+504) (GSP-RM<->ACR shared command buffer; skipped if NULL): p[0]=4 (cmd), p[1]=mode, p[8]=0,
  if mode==1: p[8]=srMetaAddr. Then 0x1add260 -> `li t0,31` libos syscall 31.
- libos kernel syscall table (36 entries): ga10x kernel file off 0xd628, gb20y kernel file off 0xea88. Entry 31:
  ga10x 0xffffffff93009ffa, gb20y 0xffffffff93009fac. Both: quiesce, then SBI vendor ext 0x090001EB fid 0
  (partition switch) with a0=0x2c, a1..a4=0, a5=target partition (1 on ga10x, 3 on gb20y). No address in registers,
  no chip/flag check: the {cmd=4, mode, srMetaAddr} only travels in the shared buffer. Mode 1 vs 4 is not
  distinguished by libos at all.
=> Whatever happens (or not) to the SR buffer is decided in the ACR partition of the encrypted GSP-FMC.

# Update 2026-12-04 iteration 31 (state of the research; what is proven, what is NOT)

## A. Runtime facts (live RM cycle = nvidia_suspend(HIBERNATE) + nvidia_resume, no power loss)
| driver+firmware | FBSR_INIT (with hSysMem) | GSP unload | SR meta "internal" | SR buffer (radix3) | WPR readable by CPU | SR_RESUME boot |
|---|---|---|---|---|---|---|
| 615.71.09 (gpucycle26a/27a) | 0x0 | mode 1, 0.38 s | 0/32 | 84 of 41844 pages nonzero = page tables only | no (all zero) | lockdown timeout 0x65 |
| 620.85.02 (nv620trial1, 14:23) | 0x0 | mode 1, 0.05 s | 0/32 | 100 of 49956 pages nonzero = page tables only | no (all zero) | lockdown timeout 0x65 |
- 620.85.02 was built from fix/src/ogkm-620.85.02 (patch 0006 ported), loaded with insmod from
  fix/hibernate-kernel/stage-620.85.02, GSP booted its own 620.85.02 firmware (nvidia-smi 620.85.02 saw the GPU).
  So: 620 behaves exactly like 615. WPR is bigger in 620 (0xc2c0000 vs 0xa320000).
- 615 only: boot mode SR_WITH_WPR_IN_SYSMEM after a mode-1 unload: lockdown released, GSP-RM started,
  but never sent "resume done" (kgspWaitForRmResumeDone 0x65).
- Registers: after unload mbox0=0x80000000, wpr2Up=1; at the timeout riscvActive=1, fmcErr=0, mbox0/1=0,
  FWSEC error code 0 (FMC is running and reports no error; it just never releases lockdown).

## B. What NVIDIA's own source says (620.85.02, files under src/nvidia/src/kernel/gpu)
1. gsp/arch/turing/kernel_gsp_tu102.c, kgspPrepareSuspendResumeData: "Zero-FB SC7: WPR2 stays in GSC-protected
   sysmem across SC7, so no radix3 save buffer is needed. SrMeta itself is still required." (GB10B/GB10C only,
   PDB_PROP_GPU_SC7_SUPPORTED). => on the zero-FB SoC chips the design is: the WPR is NOT copied out, it stays in
   protected DRAM, and SR_RESUME continues from it. This is the only SR path NVIDIA documents for a zero-FB chip.
2. arch/blackwell/kern_gpu_gb20b.c, gpuRequiresCbcSrScrub_GB20B (new in 620; also present in 615): "Hibernate (S4)
   resume: full power-off, GPU state not preserved" -> bScrubCbcSr=1 in the FMC boot params, and
   mem_sys/kern_mem_sys.c invalidates the L2/CBC cache "on coldboot, FLR, hibernate-resume, and driver reload".
   => NVIDIA does expect a hibernate resume to happen on GB20B and to reach kmemsys state load (i.e. GSP boots).
3. gpu_suspend.c: GB20B hibernate = unload SR_SUSPEND + radix3 buffer, resume = SR_RESUME with the SR meta address.
   GB20B standby = SR_WITH_WPR_IN_SYSMEM (WPR stays in the carveout).
4. mem_mgr_pwr_mgmt.c: zero-FB chips return before FBSR_INIT unless SC7_SUPPORTED. (Our patch sends it.)
Open contradiction: (2)+(3) say "hibernate resume boots GSP via SR_RESUME after a full power-off", but nothing in
the open source or in the firmware we can read puts the GSP-RM state anywhere that survives a power-off.

## C. Firmware static analysis (615 GSP-RM, plain RV64; addresses = 615)
- See the top of this file for the layout and the unload path. Summary of the chain on a hibernate:
  kernel GSP_SUSPEND(flags PM|HIBERNATE) -> GSP-RM sets IN_HIBERNATE -> unload-mode fn 0x1ba19b4 returns mode 1 +
  srMetaAddr (stored earlier by the FBSR_INIT handler 0x1364d90) -> 0x1add6a4 writes {cmd 4, mode, srMetaAddr}
  into the buffer at *(0x4194810+504) -> libos syscall 31 -> SBI partition switch to the ACR partition of GSP-FMC.
- NOT yet proven: that *(0x4194810+504) is non-NULL on GB20B (if NULL the block is skipped and the ACR never gets
  the mode or the address). Writers of that field were not found yet (the candidates at 0x1ad3d1c/0x1ad3d48 write
  a different struct, (pGpu+0x5000)+504/512). TODO: find the writer; check 0x1b998ce (reader, sends ACR commands).
- NOT yet done for 620.85.02: locating the same functions in rm620.dis (GSP-RM task at image off 0x1e5000).
- GSP-FMC (in nvidia.ko bindata, kgspBinArchiveGspRmFmcGfwProdSigned_GB20B) is encrypted: unreadable.
  sha1 615.71.09 == 615.78.08; 620.73.04 == 620.85.02 (differs from 615). Behaviour identical (table A).

## D. Reading
- The ACR on this chip does not export the WPR on SR_SUSPEND (2 firmware generations, 3 live runs), and the
  NVIDIA comment B.1 says that is the design for zero-FB. The CPU cannot read the WPR. So GSP-RM state cannot be
  carried through a power-off by copying memory.
- What was NEVER tested: a real hibernate (power loss / UEFI re-init) with the current modules. Every result
  since iteration 25 is from the live cycle, where the chip is not reset and WPR2 is still up at the SR_RESUME
  boot (pre-boot wpr2Up=1). B.2 suggests the FMC has a hibernate-resume path that starts from a reset chip
  ("state not preserved" + scrub). Whether GSP-RM then comes up usable for the kernel RM is unknown.

## E. First REAL hibernate (hibsess31a, 2026-12-04 14:37, 615.71.09 iter27 module, disk mode reboot)
| step | result |
|---|---|
| image write + automatic restart + image restore | OK |
| display carveout save/restore | 36257 pages, mismatch 0 |
| SR meta/buffer after restore | identical to post-unload (sum 0x4f2c6cc18a350318), still empty (internal 0/32) |
| chip before the GSP boot | wpr2Up=1, mbox0=0, riscvActive=0 (re-initialised by UEFI) |
| SR_RESUME boot | lockdown timeout 0x65, riscvActive=1, fmcErr=0, mailboxes 0 |
So the answer to the open question in D: the FMC does not finish SR_RESUME from a reset chip when the SR
buffer is empty. Same symptom as live. Source: `journalctl -k -b <boot of 14:25> -o short-monotonic | grep surface-hib`.

# Update 2026-12-04 iteration 33
- re32_findings.md Q1 is WRONG as a conclusion: *(0x4194810+504) is not written by a store in GSP-RM, but the whole 656-byte
  object is received from the libos init task at task start (0x1afac58). The init task maps the two ACR buffers when the
  FMC-provided sizes are nonzero. Runtime proof (LOGINIT of the running 615.71.09 GSP, read with fix/gsplog-dump.sh):
  `VA 0x10a00c78 <- PA 0x188c78` (meta 0x4780) and `VA 0x10c00b18 <- PA 0x188b18` (meta 0x4750). So the pointer is valid on
  GB20B and the ACR does get {cmd 4, mode, srMetaAddr}.
- GSP firmware logs are readable from Linux (format and tool: LOOP.md iteration 33). Metadata offsets map to call sites by
  the `# 0x2000xxxx` constants in the disassembly (init task: scratch disassembly of a615_elf08_1d1000.elf; GSP-RM: rm615.dis,
  metas 0x203bxxxx).
- Windows really resumes this GPU from S4 (2 full hibernates in System.evtx, BootType=2, no display errors) with driver
  32.0.16.1742. Its GSP image: bootloader, libos kernels and small tasks identical to Linux 615.71.09; GSP-RM task differs.

# Update 2026-12-04 iteration 53
- GSP-RM GSP_INIT function = 0x1ad11b8. It reads GSP_ARGUMENTS_CACHED (magic 0x20505347, size 184) from *(0x4194810+8).
  Fields +152/+160 = bindataArgs.radix3/size. Nonzero -> 0x1addc30 (radix3 walker, returns ctx) -> header check
  (magics at 0x1ed1538/0x1ed1540, version 1, 1293 entries of 24 bytes) -> stores ctx at 0x41ae410 and the reader
  0x1ad6d2e at 0x41ae418 (0x1ad1530/0x1ad1540). Zero -> 0x1ad1706, nothing registered, and every bindata acquire
  (0x100ddac) of an entry with flags bit 2 fails with 0x40. The kernel frees that buffer after the first GSP_INIT
  (kgspSendInitRpcs), which is why a fresh GSP-RM booted at resume failed GSP_INIT (hibsess45a..52a).

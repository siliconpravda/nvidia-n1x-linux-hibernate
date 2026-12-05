# Firmware analysis tools: rebuild the working material yourself

This repository does not contain NVIDIA's firmware or any disassembly of it. It contains the small
scripts that were used, so that anyone can produce the same disassembly from the firmware file that
NVIDIA ships with its public Linux driver, and then follow the addresses quoted in
[docs/REVERSE-ENGINEERING.md](../../docs/REVERSE-ENGINEERING.md).

All addresses in the report are for the GSP firmware of driver **615.71.09**. Other versions have
the same structure at different addresses.

## GSP-RM (RISC-V) from the Linux driver package

You need `python3` and a RISC-V binutils (`binutils-riscv64-linux-gnu` on Ubuntu).

1. Take `gsp_ga10x.bin` from the driver's firmware package (installed as
   `/lib/firmware/nvidia/615.71.09/gsp_ga10x.bin`). It is an ELF file; the firmware is in its
   `.fwimage` section.

       python3 gsp/carve.py gsp_ga10x.bin fw615.img

2. The image is a small header followed by a row of ELF files (a libos boot loader, several libos
   kernels, the init task, GSP-RM and other tasks). Split it; each file is named after its offset
   in the image:

       python3 gsp/split.py fw615.img a615

   For 615.71.09 the GSP-RM task is the ELF at image offset `0x1dd000`. It is plain RV64 code. The
   GB20B boot code (FMC) is a separate, encrypted image and cannot be read this way.

3. Disassemble the task's code as a raw binary with its text at virtual address `0x1000000`, which
   is the address space used throughout the report (for example the bindata loader stores at
   `0x1ad1530` / `0x1ad1540`, the init loop at `0x1ad193e`):

       riscv64-linux-gnu-objdump -D -b binary -m riscv:rv64 --adjust-vma=0x1000000 rm615.text > rm615.dis

   where `rm615.text` is the executable segment of that ELF.

Helpers used while reading:

| Script | Use |
|---|---|
| `gsp/findexp.py FILE HEX` | find a 32-bit constant (an RM control command, a status code) in a data segment, with the surrounding 64-bit words: this is how command tables and their handler pointers were located |
| `gsp/ptrtab.py FILE` | find runs of pointers into a given address window: locates dispatch tables |
| `gsp/bindata.py SRC NAME OUT` | extract a bindata array from the open driver source into a file and print an entropy profile: shows which embedded images are encrypted |

Function names came from matching the code to NVIDIA's open source for the same version
(`open-gpu-kernel-modules`, `src/nvidia`): the same constants, the same status codes and the same
call structure appear on both sides of the RPC.

## Windows kernel driver (partial work)

`windows-driver/` holds the helper scripts used for the short look at the Windows ARM64 display
driver: PE section parsing, function lookup through the exception table, cross-references,
constant search, and scans for loads and stores at a given structure offset. You need your own
copy of the driver file from a Windows installation on the same machine; none is included. This
part of the work was time-boxed and is incomplete, see section 3 of the report.

## Live data instead of static analysis

A large share of the findings came from watching the hardware, not from reading code. The traces
are in [data/display-traces](../../data/display-traces), and the code that produced them is in
the NVIDIA patch (module parameters `surface_hib_disptrace`, `surface_hib_widetrace`,
`surface_hib_replaywatch`). The GSP firmware's own log buffers can be read with
`scripts/debug/gsplog-dump.sh` and decoded with `scripts/debug/gsplog-decode.py`.

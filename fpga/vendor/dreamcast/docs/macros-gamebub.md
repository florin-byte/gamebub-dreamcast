# The Game Bub build's macros

The core is configured with Verilog macros. The build takes the whole list from [`gb/macros.txt`](../gb/macros.txt):
91 names. 33 of them are options tortugaveloz wrote into pocket-dreamcast and that this build switches on; the
other 58 were added for the Game Bub and are explained here.

The author's options are explained in his own table, [`macros.md`](macros.md). That file is his, with five rows
added by me (`DC_MHZ`, `FPU_AS` / `FPU_ML`, `WI_DIW`, `WI_ICSB` / `WI_ICH`, `FP_DNT`). Some of his newer options
are not in his table yet; the [last section](#the-authors-options-that-his-table-does-not-list) says where he
describes them.

Every macro here can be taken out of `gb/macros.txt` and the core still builds: the code keeps the path without
it. That is how each change was tested, one build with the macro against one without it.

A game named beside a macro is the game the defect was found with. Where the fix was confirmed on the console,
[fixes.md](fixes.md) says so.

## The board

| Macro | What it does |
| --- | --- |
| `UMEM` | One SDRAM chip holds everything: the main RAM, the video RAM, the sound RAM, the BIOS, the flash, the memory card and the disc's sector buffer (`rtl/mem/dc_umem.sv`). The Pocket has an SDRAM and a PSRAM; the Game Bub has one SDRAM. |
| `UM_VPOST` | Writes to the video RAM are collected 16 beats at a time and posted to the SDRAM while the next 16 are collected, so the graphics chip does not wait for the memory after every beat. |
| `UM_PRI` | How soon a waiting video word goes ahead of the main RAM can be chosen at run time (register `R_CTRL` bits 5:4). No setting in the menu uses it now, so the core runs with the built-in value. |
| `DC_MHZ=150` | The console's clock in MHz. The pixel clock, the sample clock, the timers and the SDRAM timing are derived from it. |
| `T150` | The CPU's stall and fetch-queue logic rewritten so that the latest signals choose last. Same behaviour; needed to close timing at 150 MHz. |
| `TA_SP_BITS=11` | The tile accelerator's overflow pool holds 2048 records a picture, not 32768 (`dc_spill`). |
| `GB_PICV` | The picture module captures only the picture's own lines. A 50 Hz game's picture starts some 24 lines into the field; counted from the end of the vertical blanking it showed a black band on top and lost its last lines. |
| `GB_AICA_FX` | The sound chip's effects DSP and its output mixer are built. They are left out on the Pocket for room; here there is room, and most games send voices through them. |

## Speed

These came from the work of taking the core from 100 to 150 MHz and from measuring games on the console.

| Macro | What it does |
| --- | --- |
| `FPU_AS=3`, `FPU_ML=3` | Single-precision add / subtract and multiply each have a short pipeline of their own, 3 stages, instead of going through the 8-clock multiply-add unit. |
| `FPU_MS=3` | FLOAT and FTRC in 3 stages instead of 4. |
| `FPU_VD8` | FIPR and FTRV (the dot product and the matrix transform) take 8 clocks instead of 11. |
| `FPU_VP` | FIPR and FTRV are pipelined: the instructions behind them go on unless they need the result. Before, everything waited for them. |
| `FPUL_E`, `FPU_FWD_E` | A result is forwarded one clock earlier to the instruction that reads it: FPUL after FTRC / FLDS, and the quick operations' results. |
| `FP_DNT` | With FPSCR.DN = 0 the author's core ran all FP arithmetic one instruction at a time, because a denormal operand has to raise an exception. Now every FP register has one bit, "may hold a denormal", and only an instruction that reads such a register runs alone. Sofdec films run with DN = 0, so this is what made them play faster. |
| `PV_EARLY` | A DMA transfer to the tile accelerator is reported done as soon as its stream has been scanned for the end of the list; the copy goes on behind the CPU. The game gets its "list done" interrupt thousands of clocks earlier. |
| `PV_TQ4`, `PV_SCANP` | For that transfer: up to four memory reads in flight, and the scan goes ahead of the copy when both want the memory. |
| `TA_ECULL` | A strip triangle that will not be kept is known while its last vertex is still coming in, so no time is spent on it. |
| `OLW_CS=9` | The cache of ISP records in the object-list walker has 512 sets instead of the author's 64. Fewer reads of the video RAM while drawing. |
| `TSP_L2=8` | A second level for the polygon records of the texture / shading stage: 256 whole records in a block RAM. A record the first level has lost is copied back in 14 clocks with no read of the video RAM. |

## Correctness

Each of these fixes something a game did that the core got wrong. [fixes.md](fixes.md) tells the story of each.

| Macro | What it does | Found with |
| --- | --- | --- |
| `TA_BEOL` | An End-Of-List with no list open ends the list its own word names, and raises that list's interrupt. | Sega GT |
| `SQ_TLB` | Address translation for the store queues: with MMUCR.AT = 1 a store-queue burst goes to the megabyte the UTLB entry names. | Ikaruga |
| `GB_VEXP` | Vertices outside the tile accelerator's 20-bit range keep their value with an exponent instead of being clamped at ±32768 pixels. | Daytona USA |
| `GB_FPD` | Arithmetic with FPSCR.PR = 1 is done in true double precision by a unit of its own (`rtl/sh4_fpu_dbl.sv`). The author's core did it in single precision. | Evil Dead - Hail to the King |
| `GB_RS2` | Whether a render is at half size is decided by what the tile accelerator did with that scene, not by the clip registers; and a write of FB_R_CTRL with the enable bit off is not a new picture format. | Grand Theft Auto 2, Vanishing Point, Hydro Thunder |
| `GB_MIP4` | The right offset of a mipmap level in a texture with a 4-bit palette. | Resident Evil - Code: Veronica |
| `GB_GDSND` | A GD-ROM DMA whose destination is the sound RAM (0x00800000 - 0x00FFFFFF) is sent to the sound block, not to the main RAM. | ECW Hardcore Revolution, Hydro Thunder |
| `GB_NOP0` | The word 0x0000 does nothing, as on the console's CPU. The core took it as an illegal instruction. | Samba de Amigo |
| `GB_IRQBL` | No interrupt is accepted on the first instruction of an exception handler on the strength of the interrupt mask of before the exception. | Hydro Thunder, ECW Hardcore Revolution, Samba de Amigo |
| `GB_UBIRQ` | No interrupt is accepted between a read of an uncached address and the load that asked for it. The load was replayed after the handler and read the address a second time; at a register that changes when it is read, a value was lost. | Toy Commander |
| `GB_XINV` | The general rule for the caches: every write to the main RAM that does not go through a cache invalidates that line in both. See [gamebub.md](gamebub.md#the-caches). | Quake III Arena, Mat Hoffman's Pro BMX |
| `GB_P2INV`, `GB_PIOINV` | The first, narrower form of the same repair, kept beside the general rule: a store through the uncached alias invalidates its line, and the end of a sector read without DMA empties the caches. | Quake III Arena, Mat Hoffman's Pro BMX |
| `GB_RHOLD` | A write by the CPU to one of the registers a render reads waits while a render is running. A safety net; no game was found that needs it. | |

## Graphics and sound that were missing

| Macro | What it adds |
| --- | --- |
| `CDDA`, `CDDA_FAD` | Sound from the disc's audio tracks. The author's unit, switched on and connected to the sound block. |
| `GB_ACC2` | The secondary accumulation buffer (the TSP word's SRC / DST select bits). |
| `GB_FOG3` | Fog mode 3, "look-up table mode 2". |
| `GB_HSCALE` | SCALER_CTL's horizontal scaling, for games that render 1280 pixels a line. |
| `GB_FMT7` | The reserved texture format 7 is taken as 1555, as emulators do. |
| `GB_VI7` | Only the instructions 1 and 2 close a modifier volume. Some games send every triangle of a volume with 7. |
| `GB_TMV` | Modifier volumes on translucent polygons. |
| `GB_BUMP` | Bump mapping (texture format 4). |

Not every game that uses these was played on the console. They were written against what the emulator does with
the same scene.

## Timing only

These change no behaviour. Each one shortens a path that was among the worst of some build. They were checked in
simulation, several of them with an assertion that the new signal equals the old one on every clock.

| Macro | The path it shortens |
| --- | --- |
| `GB_EAT` | The data address into the operand cache's tag RAMs: four copies of its low bits, each from an adder of its own, instead of one bit with a thousand loads. |
| `GB_PFBW` | The "first use of a prefetched line" bit of the instruction cache is written a clock later, from registers. |
| `GB_WSEL` | The FP result is widened in each unit and the unit is selected last. |
| `GB_ICRV` | The instruction cache's "answer valid" comes from registers; the tag compare only picks between two values. |
| `GB_TGTA` | The fetch address is chosen without waiting for the late "exception starts" signal. |
| `GB_AFR` | The asynchronous FIFOs hold the other side's pointer in binary in a register. |
| `GB_RFH` | The head of the queue of deferred register writes is kept in registers, not read from its RAM. |
| `GB_FDEC` | The FP unit takes its view of the instruction being decoded from the decoder that sits beside it. |
| `GB_FDF` | That decode has an opcode register and a decoder of its own, used by nothing else. |
| `GB_XVA` | The age of a vector operation in flight is not cleared by the late issue decision; the issue, a clock old, stands for age 0. |
| `GB_DOTZ` | The dot-product unit's "fraction is zero" test of one operand is registered in four parts and joined a stage later. |
| `GB_PFIC` | A flag of the operand cache's prefetch is cleared in every idle clock, not only by the choices made from the tag compare. |

## Diagnostics

The core writes a few counters to registers that my firmware copies into `dc_diag.txt` on the card
(`core.json`, `diag_log`). They cost little and they are how most of the fixes above were found.

| Macro | What it gives |
| --- | --- |
| `GB_FPS` | Counts of vertical blankings and of renders finished: the frame rate the game really reaches. |
| `GB_PCLOG` | The CPU's program counter, sampled every 65536 clocks. Shows where a game that has stopped is looping. |
| `GB_XPROBE` | The first exception taken while exceptions are blocked: its address, the address accessed, its code. |

## The author's options that his table does not list

These are switched on in `gb/macros.txt` and are his. He describes them in the documents named here, in
[his repository](https://github.com/tortugaveloz/pocket-dreamcast/tree/main/docs):

| Macros | Where |
| --- | --- |
| `BTB`, `IC_EF`, `FPU_FWD_Q1`, `FPST_E`, `FDIV_ND`, `DC_CONF`, `FPC_SEL`, `FPU_HZQ`, `DQ_PRE`, `IC_ACLS`, `IC_PF`, `WI_DIW`, `WI_ICSB`, `WI_ICH`, `WF16` | `fps15.md` |
| `PF_NEXT`, `FPUOV_DOT`, `TA_DIVR4`, `TA_INTCV` | `fps100.md` |
| `CDDA_FAD` | `cdda.md` |

`WI_DIW=12`, `WI_ICSB=11` and `WI_ICH` are the ones that make the caches larger than the chip's. They matter for
[the caches](gamebub.md#the-caches).

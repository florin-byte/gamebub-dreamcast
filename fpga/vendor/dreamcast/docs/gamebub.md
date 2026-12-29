# What is different on the Game Bub

The console in this core is tortugaveloz's
[pocket-dreamcast](https://github.com/tortugaveloz/pocket-dreamcast): the SH-4, the PowerVR2 graphics chip, the
AICA sound chip, the GD-ROM interface and Maple are his. This page describes what was put around them for the
Game Bub and what was changed inside. It assumes you have his documentation at hand; the
[last section](#the-authors-documentation) says which of his pages to read for each part.

`rtl/` is his code from commit `53e71eb` with my changes, every change behind a macro
([macros-gamebub.md](macros-gamebub.md)). `gb/` is the Game Bub side.

## The shape of it

```
 Game Bub platform (Chisel)                 gb/dc_gb_top.sv
 ┌───────────────────────────┐   ┌──────────────────────────────────────────┐
 │ host interface (firmware) ├──►│ registers, bridge, disc requests         │
 │ SDRAM pins                │◄─►│ gb/dc_gb_core.sv: the console at 150 MHz │
 │ SRAM pins                 │◄─►│ gb/dc_gb_fb.sv: the picture store        │
 │ LCD / HDMI scan           │◄──┤                                          │
 └───────────────────────────┘   └──────────────────────────────────────────┘
```

- `gb/dc_gb_top.sv` is the boundary. It has the registers the firmware reads and writes, passes the firmware's
  file loads to the console's loader, turns the console's sector requests into file reads, and takes the buttons.
- `gb/dc_gb_core.sv` is the console: the author's `dc_pocket.sv` built with one SDRAM, and with the SDRAM pads as
  plain signals because the platform owns the pins.
- `gb/dc_gb_fb.sv` takes the console's video and keeps it in the board's SRAM for the display to read.

## Clocks

The console runs at 150 MHz; on the Pocket it runs at 100 MHz. The platform's system clock is 75 MHz from the same
MMCM, so the two are phase aligned. A third output has the
console's frequency with a phase of its own and only forwards the clock to the SDRAM chip; its phase is the
"SDRAM phase" setting.

The console's own timing (pixel clock, sample clock, timers, the SDRAM's parameters) follows the macro `DC_MHZ`.

150 MHz is close to what this FPGA can do with this design. A build closes timing with a few picoseconds to
spare, and a good part of the macros exists only to shorten a path ([Timing only](macros-gamebub.md#timing-only)).

## Memory

One SDRAM chip (32 MB, 16 bits wide) holds everything, through `rtl/mem/dc_umem.sv`:

| Bank | What is in it |
| --- | --- |
| 0, 1 | the main RAM, 16 MB |
| 2 | the video RAM, 8 MB |
| 3 | the sound RAM (2 MB), the BIOS (2 MB), the disc's sector buffer, the flash (128 KB), the memory card (128 KB) |

Three users share the chip: sound first, then the main RAM, then the video RAM. A video word that has waited
long enough goes ahead, so that the graphics chip is not starved while the CPU is busy.

The BIOS, the flash and the memory card are loaded by the firmware before the console starts. The firmware reads
the flash and the memory card back and writes them to `dc_flash.bin` and `vmu.sav`.

## The picture

The core draws every picture at 320x240, half of the Dreamcast's 640x480 in each direction. This is the author's
"240p" variant: the tile accelerator halves the coordinates and the renderer draws a quarter of the pixels.

`gb/dc_gb_fb.sv` keeps three pictures of 320x240 in the board's SRAM, 16 bits a pixel: the one the display is
showing, the one that is finished and waiting, and the one being written. With three, a finished picture is never
overwritten before the display has taken it. The display reads at its own rate, for the LCD and for HDMI, through
a cache of four lines; the scaling to the screen is sharp bilinear.

[`gb/README_fb.md`](../gb/README_fb.md) has the module's interface and its timing budget.

Two cases needed work in the console's read-out:

- A game that writes a picture into the frame buffer itself (a loading screen, a logo) writes 640x480. The
  read-out notices that the picture was not drawn by the renderer and reads it whole.
- A game in VGA mode (480 lines, not interlaced) is read at half size the same way as an interlaced one.

## The disc

There is no drive. The console's GD-ROM interface asks for sectors, and the firmware supplies them.

When the core starts it asks the firmware for the disc's table of contents. Then every read of the GD-ROM
interface becomes a request for a run of sectors, which the firmware writes into a ring buffer in the SDRAM;
the interface takes them from there.

With my firmware the disc is a `.chd` or a `.cue` and the firmware reads it. The official firmware has no disc
service, so there the game is one raw image and a small table file made on a computer
(`tools/make_dreamcast_image.py`); the core asks for the table, and when the firmware does not know the request
it uses the table file that was loaded with the game.

The firmware is slower than a real drive, mostly with CHD images. The README has the measured numbers. Several
fixes in the GD-ROM interface came from this difference: a game or the BIOS that gives up on a read, or starts a
new one, while the sectors of the old one are still on their way.

## The caches

This is the largest difference inside the CPU, and the place where the most serious mistake was made and
repaired.

The SH-4 has an operand cache of 16 KB and an instruction cache of 8 KB. The author's core can be built with
larger ones, and with prefetch, as measured options. This build uses them all: an operand cache of 128 KB, an
instruction cache of 64 KB, and prefetch. The CPU is the slowest part of the core, and each of these is worth
a few percent of its time.

On the real chip a cache this small loses a line soon after it stops being used. Software written for it relies
on that without knowing: it writes to the main RAM by a way that goes around the cache, and by the time it reads
the same place through the cache the old line is long gone. With caches eight times larger the old line is still
there, and the CPU reads data, or executes code, that is no longer in the RAM.

Ways around the caches that games and the BIOS use:

- a store through the uncached alias of the RAM (the P2 area);
- a store-queue burst that goes to the RAM;
- the GD-ROM's DMA;
- an answer from Maple written into the RAM.

The first build had only the chip's own invalidation rules. Two games showed what that costs: Quake III Arena
left to the BIOS menu and Mat Hoffman's Pro BMX stayed on a black screen, both after the BIOS had read sectors
without DMA and stored them through P2.

The rule now (`GB_XINV`): **every write to the main RAM that does not go through a cache invalidates that line in
both caches.** The memory reports each write it accepts, with who made it. The operand cache drops the line at
once for the CPU's own stores and queues the others; the instruction cache looks the line up and kills it if it
has it. The sizes and the prefetch are unchanged, so no speed was given up.

In simulation every word the caches serve can be compared with the RAM. Before the rule that comparison found
stale instruction words in scenes of games that seemed to run correctly; after it, none.

## The rest of the changes

- **Floating point.** Double-precision arithmetic is done in double precision (`GB_FPD`); arithmetic with DN = 0
  overlaps as with DN = 1 unless a denormal may be involved (`FP_DNT`); shorter pipelines for the common
  single-precision operations.
- **Tile accelerator.** Vertices far outside the screen keep their value (`GB_VEXP`); an End-Of-List with no
  list open (`TA_BEOL`); a transfer is done when it has been scanned, not when it has been copied (`PV_EARLY`).
- **Renderer.** Larger record caches (`OLW_CS`, `TSP_L2`), and features that were missing: the secondary
  accumulation buffer, fog mode 3, bump maps, horizontal scaling, modifier volumes on translucent polygons.
- **Sound.** The effects DSP is built, and the disc's audio tracks play.
- **Interrupts.** Two windows in which the CPU accepted an interrupt it should not have (`GB_IRQBL`, `GB_UBIRQ`).
- **Store queues with address translation** (`SQ_TLB`). Only for the store queues; the core has no MMU.

[fixes.md](fixes.md) has what each of these looked like in a game.

## What is not there

- No MMU beyond the store queues: no instruction or data address translation, no TLB exceptions. Windows CE
  games need them.
- One controller with no expansion devices other than one memory card. No VMU screen, no rumble, no modem.
- No save states.
- No picture at the full 640x480.

## Testing

`gb/sim/` has two benches. `run_fb.sh` runs the picture module alone against a model of the SRAM. `build.sh`
builds the whole core behind its Game Bub boundary with Verilator, with a model of the SDRAM chip; it needs your
own BIOS and flash files.

The diagnostics the core writes to the card ([macros-gamebub.md](macros-gamebub.md#diagnostics)) were the other
half of the testing: many defects were first seen on the console, in a game, and narrowed down from those
counters.

## The author's documentation

His documents are not copied here: they describe his core on the Pocket, and he keeps them up to date. They are
in [pocket-dreamcast/docs](https://github.com/tortugaveloz/pocket-dreamcast/tree/main/docs). The ones I used
most:

| For | Read |
| --- | --- |
| the CPU and its pipeline | `cpu.md`, `cpu-perf.md`, `timing-cpu.md` |
| the floating-point unit | `fpu.md` |
| the graphics chip | `gpu.md`, `gpu-perf.md`, `ta-spill.md` |
| the memory and the bus | `mem.md`, `soc.md` |
| the sound chip, the disc's audio | `aica.md`, `audio-cuts.md`, `cdda.md` |
| Maple, the memory card, the GD-ROM | `periph.md`, `vmu.md`, `load-game.md` |
| every build option | `macros.md` |
| how the speed was found, option by option | `fps15.md`, `fps100.md`, `perf-all.md` |
| how the core is verified | `verification.md` |

Where his page and this core disagree (the clock, the memory, the caches, the picture), this page is the one that
describes what is built here.

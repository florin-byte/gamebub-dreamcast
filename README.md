# DreamBub: Sega Dreamcast core for the Game Bub

This is a Sega Dreamcast core for the [Game Bub](https://github.com/elipsitz/gamebub), loaded from the SD card. It is
[pocket-dreamcast](https://github.com/tortugaveloz/pocket-dreamcast), the Dreamcast core
[tortugaveloz](https://github.com/tortugaveloz) wrote for the Analogue Pocket, ported to Eli's Game Bub framework.

I want to be honest about what this is. It is an early release. The console starts, GD-ROM games load from the SD
card, there is picture, sound and saves to the memory card, and the games listed in
[What works and what does not](#what-works-and-what-does-not) run on my console. It is not full speed everywhere:
the Dreamcast is a very big machine for this FPGA. Heavy 3D scenes drop frames, films do not play at their full rate
and their sound stutters. You will meet games that do not start and graphics that are wrong.

The core runs at 150 MHz here (on the Pocket it runs at 100 MHz).

**It is built for rev2 and rev4.** I only have rev2 consoles. The rev4 build has not been run on a console by
anyone yet: if you try it, tell me what you see.

**Which firmware you need depends on the board and on the files next to the bitstream** (`metadata/`):

- rev2 (`metadata/rev2-retrobub`) needs my firmware, [Retro Bub firmware](https://github.com/florin-byte/retrobub-firmware) from its
  current sources (the first that read GD-ROM images; newer than its v0.7.0 release). A game is a `.chd`, or a `.cue` with its `.bin` files.
- rev4 with `metadata/rev4-stock` works with the official Game Bub firmware, 1.1.0 or newer.
  The official firmware cannot read a GD-ROM image by itself, so **each game has to be converted on a computer into
  two files, `Game.bin` and `Game.gdt`**, see [Preparing your games](#preparing-your-games-official-firmware).
- rev4 with `metadata/rev4-retrobub` is for rev4 with my firmware: the same core with the `.json` files my
  firmware needs, so the disc can be a `.chd` as on rev2.

This repository has the sources. To build the core see [Build](#build); the sections below describe the files a
build gives and where they go.

## What works and what does not

Tested on my rev2 console, from CHD images. The list will grow.

| Game | How it runs |
| --- | --- |
| Sonic Adventure | runs; the opening film plays to the end, not at full rate |
| Sonic Adventure 2 | runs |
| Crazy Taxi, Crazy Taxi 2 | run |
| Resident Evil - Code: Veronica | runs |
| Sega GT | runs |
| ChuChu Rocket! | runs |
| Marvel vs. Capcom 2 | runs |
| Rayman 2 - The Great Escape | runs well |
| Metropolis Street Racer | runs |
| Tokyo Xtreme Racer 2 | runs |
| Street Fighter III - 3rd Strike | runs |
| Bomberman Online | runs |
| Power Stone | runs |
| Phantasy Star Online | runs |
| Jet Grind Radio | runs |
| Daytona USA | runs, below full speed |
| Ikaruga | runs |
| Virtua Tennis | runs |
| Soulcalibur | runs |
| Grand Theft Auto 2 | runs |
| Vanishing Point | runs |
| Hydro Thunder | runs |
| ECW Hardcore Revolution | runs |
| Samba de Amigo | runs |
| Toy Commander | runs |
| Quake III Arena | runs |
| Mat Hoffman's Pro BMX | runs |
| Evil Dead - Hail to the King | runs from a `.cue` image, not from a `.chd` (see below) |

The games in this list do not run at full speed all the time, but to my eye they are playable on the console. I
say that without knowing how the real console felt: I do not have one.

### CHD is not right for every game

The CHD format is supported, and most of the games above were tested from CHD. But a CHD is compressed, and the
console's ESP32-S3 has to decompress it while the game reads. That is slower than the drive of the real console,
and a game that sets itself a time limit for a disc read can run out of it.

Read speeds, the console's own measured on my rev2 with the firmware as it is now:

| Source | Speed |
| --- | --- |
| The real GD-ROM drive (from what I found online, not measured) | about 1.2 to 1.8 MB/s |
| `.cue` with `.bin` files | up to about 1.2 MB/s |
| `.chd` | about 0.44 MB/s |

For each CHD hunk (8 sectors) the firmware spends about 23 ms decompressing, 8 ms reading the card, 5 ms rebuilding
and checking the sectors' error-correction bytes, which a CHD does not store, and 10 ms sending the data to the FPGA.
Without the CHD the limit is the link to the FPGA, about 1.9 MB/s.

Evil Dead - Hail to the King is the game I found this with. It gives every file read 8 seconds (480 frames) and
leaves to the BIOS menu when the time is up. Its largest file is 5.9 MB, so it needs more than about 740 KB/s.

If a game leaves to the BIOS menu or stops while it loads from a `.chd`, try it uncompressed: extract the image
with `chdman extractcd` to a `.cue` with its `.bin` files and start the `.cue`. The image takes more room on the
card. Faster CHD reading is work for the firmware, not for the core.

### Frame rates

Measured on my console with counters in the core (pictures the game finishes per second, while playing), on a test
build of 23 December; the core's drawing got faster after that and I have not measured again. The last column is
what the game does on a real Dreamcast, where I found it written down; I could not check it myself.

| Game | Here | Real console |
| --- | --- | --- |
| Sonic Adventure (USA) | 30, down to 17-25 in the heavy parts | 30; 60 in menus and races |
| Sonic Adventure 2 (at 50 Hz) | 16-23 | 60 at 60 Hz; 30 in two-player mode and some cutscenes |
| Crazy Taxi (USA) | 30 | 60 |
| Crazy Taxi 2 (USA) | 30; 60 in the menu | |
| Marvel vs. Capcom 2 | 57-60 in light scenes, 30-34 in heavy ones | |
| Street Fighter III - 3rd Strike | 60 | |
| ChuChu Rocket! | 30 | |
| Sega GT (Europe, 50 Hz) | 25 | |
| Daytona USA (at 50 Hz) | 25-27 in a race | |

A game here either keeps its full rate or falls to half of it: it shows a picture every field when the core draws
it in under about 12 ms and every second field when drawing takes longer.

What does not work or is not right yet:

- **Windows CE games** do not run (Sega Rally 2 and the others that start Windows CE from the disc): the core has
  no MMU yet.
- **Speed.** The CPU and the graphics chip do not keep up with the original console in heavy scenes, and frames
  are dropped.
- **Films** (Sofdec) play, but not at their full rate, and their sound stutters.
- **A black screen when a film is interrupted** with Start has been seen now and then. Starting the core again
  gets past it.
- **Small green dots** in vertical lines were seen in some of my test builds and not in others. The current source keeps
  the registers of the picture memory next to the FPGA's pins; the first build with that change has no dots. I will
  know it is gone for good after a few more builds.
- One controller, one memory card. No VMU screen, no rumble, no modem, no light gun.
- No save states.

## Install

The core's folder on the card is `cores/Retro-Bub.Dreamcast/`: the three `.json` files of the set for your board
and firmware (`metadata/`) and the bitstream you built, under the name `core.json` gives it
(`dreamcast-gamebub_rev2.bit` or `dreamcast-gamebub_rev4.bit`).

You need two files of your own in the core's folder, with exactly these names. They are not included:

- `dc_boot.bin`, the Dreamcast BIOS (2 MB);
- `dc_flash.bin`, the Dreamcast flash memory (128 KB). The console writes its settings to it (language, date).

On rev2 or rev4, with my firmware:

1. Install [Retro Bub firmware](https://github.com/florin-byte/retrobub-firmware) built from its current sources.
2. Make `cores/Retro-Bub.Dreamcast/` on the SD card as above (`metadata/rev2-retrobub` or `metadata/rev4-retrobub`).
3. Put `dc_boot.bin` and `dc_flash.bin` in that folder.
4. Put your games anywhere on the card, for example in `roms/dreamcast/`, each as one `.chd`, or as a `.cue` with
   its `.bin` files in its own folder. Start the core and pick the `.chd` or the `.cue`.

On rev4, with the official firmware (1.1.0 or newer):

1. Make `cores/Retro-Bub.Dreamcast/` on the SD card as above (`metadata/rev4-stock`).
2. Put `dc_boot.bin` and `dc_flash.bin` in that folder.
3. Convert your games, see below, and put both files of each game on the card in the same folder.
4. Start the core and pick the `.bin`. The `.gdt` next to it is loaded by itself.

You can also start the core without a disc, to get to the BIOS.

The saves are in `cores/Retro-Bub.Dreamcast/vmu.sav`: one memory card (200 blocks) for all the games.

**The date.** With my firmware the core takes the date and time from the console's clock; set them once in the
BIOS when it asks. The official firmware does not give a core the time, so there the BIOS asks for the date at
every start: press A to go on.

## Preparing your games (official firmware)

You need Python 3 and, for CHD images, `chdman` (it comes with MAME).

From a CHD:

```
chdman extractcd -i "Game.chd" -o "Game.gdi"
python3 tools/make_dreamcast_image.py "Game.gdi" out
```

From a Redump set (a `.cue` with one `.bin` per track):

```
python3 tools/make_dreamcast_image.py "Game.cue" out
```

The folder `out` then holds `Game.bin`, the whole disc as one raw image (about 1.2 GB), and `Game.gdt`, the disc's
table (4 KB). Copy both to the card.

## Buttons

| Game Bub | Dreamcast |
| --- | --- |
| D-pad | D-pad, and the analog stick too (setting "D-pad as stick") |
| A, B, X, Y | A, B, X, Y |
| Start | Start |
| L, R | the L and R triggers, fully pressed (setting "L / R as triggers") |

## Settings

- **D-pad as stick** (on): the D-pad also moves the analog stick when the controller has none.
- **L / R as triggers** (on): L and R are the Dreamcast's triggers.
- **SDRAM phase** (0): the phase of the memory clock. Leave it alone if the core works. If the picture is garbled
  or the console does not start, try the neighbouring values. It was tuned on rev2 only.
- **Test pattern** (off): shows a grid instead of the console's picture, to check the display path.

## The two firmwares

My firmware reads the disc image itself (CHD or cue/bin) and gives the core its table of contents and its sectors.
The official firmware has no disc service; it can read a file on demand and load a small file that belongs to the
one you picked. That is why, on the official firmware, the game is a raw image plus a table made on a computer. The
core is the same: it asks for the table, and where the firmware does not know the request it goes on with the table
that was loaded.

With my firmware the core also writes a small log, `dc_diag.txt`, next to its files (frame counts, disc reads). If
something goes wrong, send it to me with the report.

## Build

You need Vivado (I use 2025.2), Python and a JDK for the Chisel part.

```
python scripts/rev2/make_vivado_bundle.py --core-class net.gamebub.core.dreamcast.DreamcastCore --name dreamcast --target gamebub_rev2
```

writes the generated sources and constraints to `dist/vivado/dreamcast-gamebub_rev2/`, and the direct flow builds
them:

```
vivado -mode batch -source scripts/rev2/vivado_direct_build.tcl -tclargs dist/vivado/dreamcast-gamebub_rev2 out dreamcast
```

For rev4 use `--target gamebub_rev4`. With `set_param general.maxThreads 8` a build takes about 30 minutes. The
results of my builds from these sources:

| | setup slack | hold slack | block RAMs |
| --- | --- | --- | --- |
| rev2 | +0.002 ns | +0.036 ns | 124 of 135 |
| rev4 | +0.010 ns | +0.036 ns | 127 of 135 |

The margin is small, so a different Vivado version may need another try.

`fpga/vendor/dreamcast/rtl/` is pocket-dreamcast from commit `53e71eb` with my changes; the configuration is the
list of macros in `fpga/vendor/dreamcast/gb/macros.txt`, explained in `fpga/vendor/dreamcast/docs/macros.md`. The
Game Bub side (the host interface, the disc requests, the picture module with its SRAM frame store) is in
`fpga/vendor/dreamcast/gb/`, with two test benches in `gb/sim/`: `run_fb.sh` for the picture module and `build.sh`
for the whole core behind its Game Bub boundary (it needs your own BIOS and flash files).

The firmware sources are in [retrobub-firmware](https://github.com/florin-byte/retrobub-firmware); the `firmware/`
folder here is not the one the core needs.

## Thanks

To tortugaveloz for the Dreamcast core and for publishing it, to Eli Lipsitz for the Game Bub and its framework, to
Jeremy for the PlayStation core, where I looked at how a disc is read on the official firmware, and to everyone who
tests.

No games and no BIOS are included.

# Dreamcast SRAM video adapter (GB-419b)

`dc_gb_fb.sv` is standalone; no vendor primitives or other RTL dependencies.
It captures the core's 15 kHz, 13.5 MHz pixel-enable stream in the 150 MHz
`clk` domain. Like the Pocket 240p build, it keeps alternate pixels with
phase restarted at HS, and treats each 480i field as a 320x240 picture.
RGB888 is truncated to RGB565 and expanded by bit replication when read.

## Integration

- `clk`: **free-running** 150 MHz, shared with the `vid_*` signals.
  `running` belongs to this domain. `rst` resets capture and SRAM control.
- `clk_sys`: 75 MHz; `rst_sys` is its reset. `vblank_sys` is the input VS
  synchronized through two registers (high while stopped). Its rising edge
  paces completed fields. It is not a full vertical-porch indicator.
- SRAM names/direction match `SramV0`: `dataDir=1` drives the bus;
  `dataIn` is the external input, without an extra integration register.
  Two 128K-word banks start at word addresses `0` and `0x20000`; only
  76800 words in each bank are used. No other SRAM client may share it.
- `display_clk`, `display_rst`, `x`, `y`, `screen_w`, `screen_h`,
  `column_major`, `frame_start` map to `VideoPullV0`. Geometry is latched at
  `frame_start`; the tested geometries are LCD 480x320 (column scan) and
  HDMI 720x480 (row scan). LCD fits a 427x320 picture with 26 black columns
  on the left and 27 on the right. HDMI uses the full 720x480 area, whose
  nonsquare pixels give 4:3. Requests outside the picture return black,
  including unsigned coordinate wrap during blanking.
- `LATENCY >= 2` must equal the Chisel interface latency. A request sampled
  on display edge N appears immediately after edge N+LATENCY-1: the same
  convention as LATENCY chained registers. `FILTER=1` selects sharp
  bilinear, `FILTER=0` nearest (useful for exact pixel verification).
- Reset all three domains in the same epoch for several cycles. Release
  each reset synchronously in its domain. Reset assertion must cover the
  display clock even when the core is stopped. SRAM/cache data need no reset.
- Allow **28 us** between `frame_start` and the first visible pixel. The
  LCD's vertical blank and HDMI's one-line pre-roll provide this. Stream
  requests in raster order, at up to 27 MHz, with normal line blanking.
  Arbitrary jumps into uncached source lines are not supported.
- `capture_overflow` and `display_underflow` are sticky reset-cleared
  diagnostics. Keep them available for integration probes. Stopping the
  core makes the output black after two display synchronization cycles
  plus the normal pixel pipeline.

## Ownership, cache and filtering

The producer publishes only a complete 76800-word field, after all writes
have drained. It freezes that bank until a display `frame_start` acknowledges
the handover. The old displayed bank then becomes writable. Entire source
fields are skipped while both banks are owned, or when acknowledgement
arrives after the next field has already started its visible picture.
The display can repeat a frame indefinitely without exposing an incomplete
bank. No source-clock/display-clock frequency relationship is assumed.

Four source columns (LCD) or rows (HDMI) form a circular cache, with two
copies per line for independent reads of adjacent pixels. A single held
request/acknowledgement mailbox fills one line at a time; it prefetches up
to two source lines ahead. Cache validity crosses back only after completion,
and an epoch invalidates transfers belonging to the previous display frame.
Constrain the `ASYNC_REG` synchronizers and the bundled mailbox/cache paths
appropriately during integration; simulation cannot establish CDC timing.

Mapping samples pixel centers, clamps both source edges, quantizes phase to
64 positions, and uses Q1.7 weights. Sharp slopes follow `PolyphaseScaler`:
round the scale, minimum 2; at integer scales use scale+1. The four RGB888
taps are accumulated with one final round-to-nearest. This can differ by one
unit from a scaler rounding between the horizontal and vertical passes.

## Timing and estimated resources

| Item | Estimate |
| --- | --- |
| SRAM word service | 5 clocks at 150 MHz = 33.33 ns, 30 Mword/s |
| SRAM read access / write pulse | 20 ns / 13.33 ns, with neutral bus release |
| Capture, 320x240x60 | 4.608 Mword/s |
| LCD cached reads, 60 Hz | 4.608 Mword/s |
| HDMI cached reads, 60 Hz | 4.608 Mword/s |
| One selected output plus capture | <9.28 Mword/s, <31% of capacity |
| Cache storage | 40960 logical bits; estimated 8 RAMB18 / 4 RAMB36 |
| Capture queue | one held 18-bit address + 16-bit pixel |
| Display queue | one held line request; no asynchronous FIFOs |

LCD and HDMI are alternative outputs, not concurrent readers. At peak
capture (6.75 Mword/s), a 320-word line fills in <=13.77 us; two fit one
31.78 us HDMI line. Physical SRAM margins, BRAM inference, LUT/DSP use,
routing and timing **have not been established by synthesis or hardware**.
The generic geometry arithmetic includes variable division; its LUT cost
and display-clock timing need review in the integration build. This brief
explicitly excludes Vivado and hardware tests.

## Verification

Run `sim/run_fb.sh`; it sources the approved toolchain environment and builds
two configurations: nearest/LATENCY=2 and sharp/LATENCY=5. Each runs both
outputs with progressive and alternating, half-line-offset interlaced fields.
The C++ reference is generated from source coordinates and field IDs, not
from DUT memory or internal state. Every requested output pixel, borders,
blanking/wrap and pipeline timing are checked. Nearest and unblended pixels
require zero error; filtered pixels allow at most **14/255 per RGB channel**
against an unquantized floating-point sharp-bilinear reference (64-phase
quantization can contribute up to 12/255, plus rounding).

A 20 ms pause midway through scanout forces another field to finish while
the old one is displayed. The SRAM model rejects any write to the displayed
bank and verifies source pixel phase, address order, setup/hold, direction,
WE pulse, and 15 ns read / 7 ns output-enable access. Those are behavioral
model assumptions, not a measured board timing guarantee. Generated build
files stay in ignored `sim/build_*` directories.

All delivered files are new; no pre-existing project files were modified.
The pre-change state is the clean `codex/GB-419b` worktree. There was no
existing implementation to snapshot. No commit, push, flash or install is
part of this change.

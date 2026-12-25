package net.gamebub.core.dreamcast

import chisel3._
import chisel3.util._
import net.gamebub.framework.Core
import net.gamebub.framework.interface._
import platform.handheld.HandheldTop
import xilinx.{MMCM, BUFG}
import lib.audio.AudioRateAdapter

/**
 * The Dreamcast (tortugaveloz's Pocket core, GB-416's 150 MHz configuration) on Game Bub rev2 (GB-419).
 *
 * Clocks, one MMCM at VCO 900 MHz: the console at 150 MHz; the platform's system clock at 75 MHz, which is also the console's
 * half-rate clock (clkp) and the bridge's clock; the SDRAM clock at 150 MHz with a static phase of 202.5 degrees (189 of the
 * 336 fine-shift steps of a period) and a fine shift from it (R_PSH, the menu's "SDRAM phase"); the display; the host SPI.
 *
 * The picture: the console's own video output, 320 x 240 as the Pocket's 240p build, kept in the board's SRAM and read by the
 * platform pixel by pixel (VideoPullV0, dc_gb_fb.sv): the framework's frame buffers would not fit in the block RAM left.
 */
class DreamcastCore extends Module with Core {
  private val vco = 900000000.0
  private val period = 1.0 / 59.94
  private val displayDivider = (vco / ClocksV0.getClockDisplayHz(period)._1).floor.toInt
  private val boardRev = HandheldTop.argRevision.toInt
  // rev4 (GB-421): the same FPGA; the platform parks the second SDRAM chip and gives the picture module its own screen size
  require(boardRev == 2 || boardRev == 4, "the Dreamcast core is built for rev2 and rev4 only")
  HandheldTop.overlayFullDepth = false

  val io = IO(new Bundle {
    val clocks = new ClocksV0(75000000, (vco / displayDivider).toInt, 180000000)
    val video = new VideoPullV0(period, DcFb.Latency)
    val audio = new AudioV0()
    val host = new HostV0()
    val input = new InputExtendedV0(numSlots = 1)
    val sdram = new SdramV0()
    val sram = new SramV0()
  })

  val pll = Module(new MMCM(50000000, 1, 18.0, Seq(
    MMCM.ClockOut(12),                 // 75 MHz: system, clkp, bridge
    MMCM.ClockOut(6),                  // 150 MHz: the console
    MMCM.ClockOut(6, phase = 202.5),   // 150 MHz: the SDRAM pin clock
    MMCM.ClockOut(displayDivider),
    MMCM.ClockOut(5)),                 // 180 MHz: host SPI
    fineShiftOutput = Some(2)))
  pll.io.clockIn := io.clocks.clockIn50M
  pll.io.powerDown := false.B
  io.clocks.clockOutSystem := BUFG(pll.io.clockOuts(0))
  io.clocks.clockOutDisplay := pll.io.clockOuts(3)
  io.clocks.clockOutSpi := BUFG(pll.io.clockOuts(4))
  io.clocks.locked := pll.io.locked
  val clkCore = BUFG(pll.io.clockOuts(1))

  val shell = Module(new DreamcastTop)
  shell.io.clk_sys := clock
  shell.io.clk := clkCore
  shell.io.clk_sdram := BUFG(pll.io.clockOuts(2))
  shell.io.reset := reset.asBool
  pll.phaseShift.get.clock := clock
  pll.phaseShift.get.enable := shell.io.ps_en
  pll.phaseShift.get.increment := shell.io.ps_incdec
  shell.io.ps_done := pll.phaseShift.get.done

  // controller: slot 0 (the handheld or the first pad)
  private val pad = io.input.slots(0)
  private val b = pad.buttons
  shell.io.buttons := Cat(b.select, b.r2, b.l2, b.r1, b.l1, b.start, b.y, b.x, b.b, b.a, b.right, b.left, b.down, b.up)
  shell.io.analog_on := pad.deviceType === InputExtendedV0.DeviceType.AnalogGamepad
  shell.io.stick_x := pad.analog.leftX.asUInt
  shell.io.stick_y := pad.analog.leftY.asUInt
  shell.io.trig_l := Mux(b.l2, 255.U, pad.analog.leftTrigger)
  shell.io.trig_r := Mux(b.r2, 255.U, pad.analog.rightTrigger)

  // host
  shell.io.host_address := io.host.mem.address
  shell.io.host_wdata := io.host.mem.dataWrite
  shell.io.host_enable := io.host.mem.enable
  shell.io.host_write := io.host.mem.write
  io.host.mem.done := shell.io.host_done
  io.host.mem.dataRead := shell.io.host_rdata
  shell.io.host_cmd_request := io.host.commandHost.request
  io.host.commandHost.busy := shell.io.host_cmd_busy
  io.host.commandHost.done := shell.io.host_cmd_done
  io.host.commandHost.error := shell.io.host_cmd_error
  io.host.commandCore.request := shell.io.core_cmd_request
  shell.io.core_cmd_done := io.host.commandCore.done
  shell.io.core_cmd_error := io.host.commandCore.error

  // SDRAM: one chip, the platform owns the data pins' tristate
  io.sdram.clock := shell.io.sdram_clk.asClock
  io.sdram.address := shell.io.sdram_a
  io.sdram.bank := shell.io.sdram_ba
  io.sdram.dataOut := shell.io.sdram_dq_out
  io.sdram.dataDir := shell.io.sdram_dq_oe
  shell.io.sdram_dq_in := io.sdram.dataIn
  io.sdram.dqm := shell.io.sdram_dqm
  io.sdram.cke := shell.io.sdram_cke.asUInt
  io.sdram.cs := shell.io.sdram_cs_n.asUInt
  io.sdram.ras := shell.io.sdram_ras_n
  io.sdram.cas := shell.io.sdram_cas_n
  io.sdram.we := shell.io.sdram_we_n

  // the picture: the SRAM side in the console's clock, the reads in the display's
  val fb = Module(new DcFb)
  fb.io.clk := clkCore
  fb.io.rst := reset.asBool
  fb.io.clk_sys := clock
  fb.io.rst_sys := reset.asBool
  fb.io.running := shell.io.running
  fb.io.vid_ce := shell.io.vid_ce
  fb.io.vid_hs := shell.io.vid_hs
  fb.io.vid_vs := shell.io.vid_vs
  fb.io.vid_de := shell.io.vid_de
  fb.io.vid_rgb := shell.io.vid_rgb
  fb.io.vid_field := shell.io.vid_field
  fb.io.vid_il := shell.io.vid_il
  fb.io.display_clk := io.video.clock
  fb.io.display_rst := io.video.reset
  fb.io.x := io.video.x
  fb.io.y := io.video.y
  fb.io.screen_w := io.video.screenWidth
  fb.io.screen_h := io.video.screenHeight
  fb.io.column_major := io.video.columnMajor
  fb.io.frame_start := io.video.frameStart
  io.video.data.r := fb.io.rgb(23, 16)
  io.video.data.g := fb.io.rgb(15, 8)
  io.video.data.b := fb.io.rgb(7, 0)
  io.video.vblank := fb.io.vblank_sys
  io.sram.address := fb.io.sram_address
  io.sram.dataOut := fb.io.sram_dataOut
  io.sram.dataDir := fb.io.sram_dataDir
  fb.io.sram_dataIn := io.sram.dataIn
  io.sram.writeMaskN := fb.io.sram_writeMaskN
  io.sram.ceN := fb.io.sram_ceN
  io.sram.oeN := fb.io.sram_oeN
  io.sram.weN := fb.io.sram_weN
  shell.io.fb_errors := Cat(fb.io.display_underflow, fb.io.capture_overflow)
  shell.io.fb_dbg_a := fb.io.dbg_a
  fb.io.test := shell.io.fb_test

  // sound: the AICA's 44.1 kHz, re-timed for the platform's 48 kHz as the Saturn core does
  val audioAdapter = Module(new AudioRateAdapter(nominalPeriod = 75000000.0 / 44100.0, fifoDepth = 256, gainShift = 12))
  audioAdapter.io.inValid := shell.io.audio_valid
  audioAdapter.io.inLeft := shell.io.audio_l.asSInt
  audioAdapter.io.inRight := shell.io.audio_r.asSInt
  io.audio.left := audioAdapter.io.outLeft
  io.audio.right := audioAdapter.io.outRight
}

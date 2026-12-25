package net.gamebub.core.pulltest

import chisel3._
import chisel3.util._
import net.gamebub.framework.Core
import net.gamebub.framework.interface._
import platform.handheld.HandheldTop
import xilinx.MMCM

/** No image RAM: a border, 32-pixel grid and gradients in both screen axes. */
class PullTestPattern(latency: Int) extends Module {
  val io = IO(new Bundle {
    val video = new VideoPullV0(1.0 / 60.0, latency)
  })
  withClockAndReset(io.video.clock, io.video.reset) {
    val p = io.video
    val visible = p.x < p.screenWidth && p.y < p.screenHeight
    val border = p.x === 0.U || p.y === 0.U ||
      p.x === p.screenWidth - 1.U || p.y === p.screenHeight - 1.U
    val grid = p.x(4, 0) === 0.U || p.y(4, 0) === 0.U
    val r = Mux(!visible, 0.U, Mux(border, 255.U, p.x(7, 0)))
    val g = Mux(!visible, 0.U, Mux(border, 255.U, p.y(7, 0)))
    val b = Mux(visible && (border || grid), 255.U, 0.U)
    p.data.r := ShiftRegister(r, latency)
    p.data.g := ShiftRegister(g, latency)
    p.data.b := ShiftRegister(b, latency)
  }
  // The actual test core supplies system-domain pacing.
  io.video.vblank := false.B
}

class HandheldPullTest extends Module with Core {
  private val vco = 50_000_000.0 / 3 * 56.375
  private val displayDivider = (vco / ClocksV0.getClockDisplayHz(1.0 / 60.0)._1).floor.toInt
  private val systemHz = (vco / 56).toInt
  val io = IO(new Bundle {
    val clocks = new ClocksV0(systemHz, (vco / displayDivider).toInt, (vco / 5).toInt)
    val video = new VideoPullV0(1.0 / 60.0, 3)
    val host = new HostV0
  })
  HandheldTop.overlayFullDepth = false
  val pll = Module(new MMCM(50_000_000, 3, 56.375, Seq(
    MMCM.ClockOut(56), MMCM.ClockOut(displayDivider), MMCM.ClockOut(5))))
  pll.io.clockIn := io.clocks.clockIn50M
  pll.io.powerDown := false.B
  io.clocks.clockOutSystem := pll.io.clockOuts(0)
  io.clocks.clockOutDisplay := pll.io.clockOuts(1)
  io.clocks.clockOutSpi := pll.io.clockOuts(2)
  io.clocks.locked := pll.io.locked

  val pattern = Module(new PullTestPattern(io.video.latency))
  io.video <> pattern.io.video
  val frame = Counter((systemHz / 60.0).round.toInt)
  frame.inc()
  io.video.vblank := frame.value < (systemHz / 1000).U

  // The firmware's start-up commands (status, setup complete, run, halt, focus) as HandheldMemTest answers them: with
  // every command refused the firmware stopped at "Core command 0000 failed" and the pattern never came up (GB-419).
  val commandRegs = RegInit(VecInit(Seq.fill(4)(0.U(32.W))))
  val setup = RegInit(false.B)
  val running = RegInit(false.B)
  val commandDone = RegInit(false.B)
  val commandError = RegInit(false.B)
  io.host.commandHost.busy := false.B
  io.host.commandHost.done := commandDone
  io.host.commandHost.error := commandError
  io.host.commandCore.request := false.B
  when (!io.host.commandHost.request) {
    commandDone := false.B
    commandError := false.B
  } .elsewhen (!commandDone) {
    commandDone := true.B
    commandRegs.foreach(_ := 0.U)
    switch (commandRegs(0)(15, 0)) {
      is (HostV0.CommandGetStatus.U) {
        commandRegs(0) := Mux(!setup, HostV0.StatusSetup.U,
          Mux(running, HostV0.StatusCoreRun.U, HostV0.StatusCoreHalt.U))
      }
      is (HostV0.CommandSetupComplete.U) { setup := true.B }
      is (HostV0.CommandCoreRun.U) { running := true.B }
      is (HostV0.CommandCoreHalt.U) { running := false.B }
    }
    val supported = Seq(HostV0.CommandGetStatus, HostV0.CommandSetupComplete,
      HostV0.CommandCoreRun, HostV0.CommandCoreHalt, HostV0.CommandNotifyFocus)
    commandError := !VecInit(supported.map(c => commandRegs(0)(15, 0) === c.U)).asUInt.orR
  }
  val hostBusy = RegInit(false.B)
  val hostRead = RegInit(0.U(32.W))
  val hostAccept = io.host.mem.enable && !hostBusy
  io.host.mem.done := hostBusy
  io.host.mem.dataRead := hostRead
  hostBusy := hostAccept
  when (hostAccept) {
    hostRead := 0.U
    when (io.host.mem.address(31, 4) === "hF000000".U) {
      val index = io.host.mem.address(3, 2)
      hostRead := commandRegs(index)
      when (io.host.mem.write) { commandRegs(index) := io.host.mem.dataWrite }
    }
  }
}

// Scan wiring from neutralinsomniac/gamebub 341401c, extracted for simulation.
package platform.handheld

import chisel3._
import net.gamebub.framework.interface.VideoPullV0
import platform.handheld.display.DisplayDriverIO

/** Display-domain request wiring shared by HandheldTop and the scan tests. */
object PullVideoScan {
  def hdmi(pull: VideoPullV0, cx: UInt, cy: UInt): Unit = {
    val x = Wire(UInt(10.W))
    val y = Wire(UInt(10.W))
    x := cx
    y := cy
    when (cx >= 720.U) {
      x := cx + (1024 - 858).U
      y := cy + 1.U
      when (cy === 524.U) { y := 0.U }
    }
    pull.x := x + pull.latency.U
    pull.y := y
    pull.screenWidth := 720.U
    pull.screenHeight := 480.U
    pull.columnMajor := false.B
    val framePulse = cy === 524.U
    pull.frameStart := framePulse && !RegNext(framePulse)
  }

  def lcd(pull: VideoPullV0, dpi: DisplayDriverIO, width: Int, height: Int,
          rotate: Boolean, offsetX: Int): Unit = {
    val lineX = dpi.pixelX
    val lineLength = if (rotate) height else width
    val pastLine = RegInit(true.B)
    when (lineX >= lineLength.U) {
      pastLine := true.B
    } .elsewhen (lineX === 0.U) {
      pastLine := false.B
    }
    val blanking = lineX >= lineLength.U || (pastLine && lineX =/= 0.U)
    val lineX10 = Mux(blanking, lineX.pad(10) + (1024 - (1 << lineX.getWidth)).U, lineX.pad(10))
    val aheadX = lineX10 + pull.latency.U
    val x = if (rotate) dpi.pixelY else aheadX
    val y = if (rotate) aheadX else dpi.pixelY
    pull.x := x + ((-offsetX) & 0x3ff).U
    pull.y := y
    pull.screenWidth := width.U
    pull.screenHeight := height.U
    pull.columnMajor := rotate.B
    val vsync = dpi.signals.vsync
    pull.frameStart := vsync && !RegNext(vsync)
  }
}

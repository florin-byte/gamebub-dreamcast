package platform.handheld

import chisel3._
import chisel3.util._
import net.gamebub.core.md.MdTreadle
import net.gamebub.core.pulltest.PullTestPattern
import platform.handheld.display.ILI9488
import org.scalatest.funsuite.AnyFunSuite

/** Use chiseltest's bundled treadle2 through the existing Chisel 7 bridge. */
class PullVideoSpec extends AnyFunSuite {
  for (hdmi <- Seq(false, true); latency <- Seq(1, 3)) {
    test(s"${if (hdmi) "HDMI" else "rev2 column-major"}: requests, latency $latency, pixels, blanking, wrap and frameStart") {
      val sim = MdTreadle(new PullScanHarness(hdmi, latency), s"PullScan_${hdmi}_$latency")
      try {
        sim.poke("reset", true)
        sim.step(2)
        sim.poke("reset", false)
        // Two complete frames, including horizontal and vertical blanking.
        val cycles = if (hdmi) 858 * 525 else 408 * 511
        // LCD vsync rises at the wrap itself: include the edge ending frame two.
        sim.step(cycles * 2 + (if (hdmi) 0 else 1))
        sim.expect("io_badRequest", 0)
        sim.expect("io_badLatency", 0)
        sim.expect("io_badPixel", 0)
        sim.expect("io_badFrameStart", 0)
        sim.expect("io_frames", 2)
        sim.expect("io_pixels", (if (hdmi) 720 * 480 * 2 - latency else 480 * 320 * 2))
      } finally sim.finish()
    }
  }
}

/** An independent raster oracle checks the production request wiring and real test client.
  * LCD timing comes from the real ILI9488, with no completed core frames (max-height refresh).
  * HDMI uses the external encoder's full 858x525 raster, including the last-line wrap.
  * Sticky failures allow full frames to run inside the simulator without host polling per pixel.
  */
class PullScanHarness(hdmi: Boolean, latency: Int) extends Module {
  val io = IO(new Bundle {
    val badRequest = Output(Bool())
    val badLatency = Output(Bool())
    val badPixel = Output(Bool())
    val badFrameStart = Output(Bool())
    val frames = Output(UInt(4.W))
    val pixels = Output(UInt(21.W))
  })
  val client = Module(new PullTestPattern(latency))
  val p = client.io.video
  p.clock := clock
  p.reset := reset.asBool

  val totalWidth = if (hdmi) 858 else 408
  val totalHeight = if (hdmi) 525 else 511
  val cx = RegInit(0.U(10.W))
  val cy = RegInit(0.U(10.W))
  when (cx === (totalWidth - 1).U) {
    cx := 0.U
    cy := Mux(cy === (totalHeight - 1).U, 0.U, cy + 1.U)
  } .otherwise { cx := cx + 1.U }

  val expectedX = Wire(UInt(10.W))
  val expectedY = Wire(UInt(10.W))
  val shownX = Wire(UInt(10.W))
  val shownY = Wire(UInt(10.W))
  val active = Wire(Bool())
  val expectedStart = Wire(Bool())
  if (hdmi) {
    PullVideoScan.hdmi(p, cx, cy)
    // Positions before the next row are negative modulo 1024.
    expectedX := Mux(cx < 720.U, cx + latency.U, cx + (1024 - 858 + latency).U)
    expectedY := Mux(cx < 720.U, cy, Mux(cy === 524.U, 0.U, cy + 1.U))
    expectedStart := cy === 524.U && cx === 0.U
    shownX := cx
    shownY := cy
    active := cx < 720.U && cy < 480.U
  } else {
    val driver = Module(new ILI9488(12_000_000, 1.0 / 60.0))
    driver.io.lastRenderedFrame := 0.U
    PullVideoScan.lcd(p, driver.io, 480, 320, rotate = true, offsetX = 0)
    // The slow axis retains the driver's native 9-bit wrapping counter.
    expectedX := (cy - 3.U)(8, 0)
    expectedY := Mux(cx < 6.U, cx + (1024 - 6 + latency).U,
      Mux(cx < 326.U, cx - 6.U + latency.U, cx + (512 - 6 + latency).U))
    // Ignore the initial reset-high vsync: thereafter it rises only at the frame wrap.
    expectedStart := cx === 0.U && cy === 0.U
    shownX := cy - 3.U
    shownY := cx - 6.U
    active := cx >= 6.U && cx < 326.U && cy >= 3.U && cy < 483.U
  }

  def pattern(x: UInt, y: UInt): UInt = {
    val width = if (hdmi) 720 else 480
    val height = if (hdmi) 480 else 320
    val visible = x < width.U && y < height.U
    val border = x === 0.U || y === 0.U || x === (width - 1).U || y === (height - 1).U
    val grid = x(4, 0) === 0.U || y(4, 0) === 0.U
    Cat(Mux(!visible, 0.U(8.W), Mux(border, 255.U, x(7, 0))),
      Mux(!visible, 0.U(8.W), Mux(border, 255.U, y(7, 0))),
      Mux(visible && (border || grid), 255.U(8.W), 0.U(8.W)))
  }
  val warmed = ShiftRegister(true.B, latency, false.B, true.B)
  val started = RegNext(true.B, false.B)
  val delayedExpected = ShiftRegister(pattern(p.x, p.y), latency)
  val badRequest = RegInit(false.B)
  val badLatency = RegInit(false.B)
  val badPixel = RegInit(false.B)
  val badFrameStart = RegInit(false.B)
  val frames = RegInit(0.U(4.W))
  val pixels = RegInit(0.U(21.W))
  val requestWrong = p.x =/= expectedX || p.y =/= expectedY ||
    p.screenWidth =/= (if (hdmi) 720 else 480).U ||
    p.screenHeight =/= (if (hdmi) 480 else 320).U || p.columnMajor =/= (!hdmi).B
  when (started && requestWrong) { badRequest := true.B }
  when (warmed && p.data.asUInt =/= delayedExpected) { badLatency := true.B }
  when (warmed && active) {
    pixels := pixels + 1.U
    when (p.data.asUInt =/= pattern(shownX, shownY)) { badPixel := true.B }
  }
  when (started && p.frameStart =/= expectedStart) { badFrameStart := true.B }
  when (started && p.frameStart) { frames := frames + 1.U }
  io.badRequest := badRequest
  io.badLatency := badLatency
  io.badPixel := badPixel
  io.badFrameStart := badFrameStart
  io.frames := frames
  io.pixels := pixels
}

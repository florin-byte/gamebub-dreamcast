package net.gamebub.core.dreamcast

import chisel3._
import chisel3.experimental.IntParam
import chisel3.util.HasExtModulePath

/** The Dreamcast core's boundary (vendor/dreamcast/gb/dc_gb_top.sv): the console, the loader, host commands, controller, sound. */
class DreamcastTop extends ExtModule with HasExtModulePath {
  override def desiredName = "dc_gb_top"
  DreamcastSources.files.foreach(addPath)
  val io = FlatIO(new Bundle {
    val clk_sys = Input(Clock())
    val clk = Input(Clock())
    val clk_sdram = Input(Clock())
    val reset = Input(Bool())
    val ps_en = Output(Bool())
    val ps_incdec = Output(Bool())
    val ps_done = Input(Bool())
    val host_enable = Input(Bool())
    val host_write = Input(Bool())
    val host_address = Input(UInt(32.W))
    val host_wdata = Input(UInt(32.W))
    val host_rdata = Output(UInt(32.W))
    val host_done = Output(Bool())
    val host_cmd_request = Input(Bool())
    val host_cmd_busy = Output(Bool())
    val host_cmd_done = Output(Bool())
    val host_cmd_error = Output(Bool())
    val core_cmd_request = Output(Bool())
    val core_cmd_done = Input(Bool())
    val core_cmd_error = Input(Bool())
    val buttons = Input(UInt(14.W))
    val analog_on = Input(Bool())
    val stick_x = Input(UInt(8.W))
    val stick_y = Input(UInt(8.W))
    val trig_l = Input(UInt(8.W))
    val trig_r = Input(UInt(8.W))
    val sdram_clk = Output(Bool())
    val sdram_cke = Output(Bool())
    val sdram_cs_n = Output(Bool())
    val sdram_ras_n = Output(Bool())
    val sdram_cas_n = Output(Bool())
    val sdram_we_n = Output(Bool())
    val sdram_dqm = Output(UInt(2.W))
    val sdram_ba = Output(UInt(2.W))
    val sdram_a = Output(UInt(13.W))
    val sdram_dq_out = Output(UInt(16.W))
    val sdram_dq_oe = Output(Bool())
    val sdram_dq_in = Input(UInt(16.W))
    val vid_ce = Output(Bool())
    val vid_hs = Output(Bool())
    val vid_vs = Output(Bool())
    val vid_de = Output(Bool())
    val vid_rgb = Output(UInt(24.W))
    val vid_field = Output(Bool())
    val vid_il = Output(Bool())
    val audio_valid = Output(Bool())
    val audio_l = Output(UInt(16.W))
    val audio_r = Output(UInt(16.W))
    val running = Output(Bool())
    val fb_errors = Input(UInt(2.W))
    val fb_dbg_a = Input(UInt(32.W))
    val fb_test = Output(Bool())
  })
}

/**
 * The Dreamcast sources (claude/GB-416 a501395, vendor/dreamcast/rtl) with the GB-416 configuration (vendor/dreamcast/gb/macros.txt).
 * The configuration is a set of Verilog macros; each source is staged with them defined at its top and undefined at its end, so they
 * reach every Dreamcast file in any compilation order and none of the platform's.
 */
object DreamcastSources {
  private val base = java.nio.file.Paths.get("vendor/dreamcast")
  private val macros: Seq[String] = {
    val src = scala.io.Source.fromFile(base.resolve("gb/macros.txt").toFile)
    try src.getLines().flatMap(_.trim.split("\\s+")).filter(_.nonEmpty).toVector finally src.close()
  } :+ "XILINX"
  private def define(m: String): (String, String) = m.split("=", 2) match {
    case Array(n, v) => (n, v)
    case Array(n) => (n, "1")
  }
  private val header = macros.map(define).map { case (n, v) => s"`ifdef $n\n`undef $n\n`endif\n`define $n $v" }.mkString("", "\n", "\n")
  private val footer = macros.map(define).map { case (n, _) => s"`undef $n" }.mkString("\n", "\n", "\n")
  private val sources: Seq[java.nio.file.Path] = {
    def list(dir: String) = Option(base.resolve(dir).toFile.listFiles()).toSeq.flatten
      .filter(f => f.isFile && f.getName.endsWith(".sv")).map(_.toPath).sortBy(_.getFileName.toString)
    val rtl = Seq("rtl", "rtl/gpu", "rtl/aica", "rtl/soc", "rtl/mem").flatMap(list)
      .filterNot(_.getFileName.toString == "dc_pocket.sv")
    val (pkgs, rest) = rtl.partition(_.getFileName.toString.endsWith("_pkg.sv"))
    pkgs ++ rest ++ Seq("gb/dc_synch3.sv", "gb/dc_gb_core.sv", "gb/dc_gb_top.sv").map(base.resolve)
  }
  val files: Seq[String] = sources.zipWithIndex.map { case (source, index) =>
    val target = java.nio.file.Paths.get("build", "gb419-vendor", f"${index}%03d_${source.getFileName}")
    java.nio.file.Files.createDirectories(target.getParent)
    val text = new String(java.nio.file.Files.readAllBytes(source), java.nio.charset.StandardCharsets.UTF_8)
    java.nio.file.Files.write(target, (header + text + footer).getBytes(java.nio.charset.StandardCharsets.UTF_8))
    target.toString
  }
}

/** The frame writer and the pull reader (vendor/dreamcast/gb/dc_gb_fb.sv, GB-419b; README_fb.md). */
class DcFb extends ExtModule(Map("LATENCY" -> IntParam(DcFb.Latency), "FILTER" -> IntParam(1))) with HasExtModulePath {
  override def desiredName = "dc_gb_fb"
  addPath("vendor/dreamcast/gb/dc_gb_fb.sv")
  val io = FlatIO(new Bundle {
    val clk = Input(Clock())
    val rst = Input(Bool())
    val clk_sys = Input(Clock())
    val rst_sys = Input(Bool())
    val running = Input(Bool())
    val vid_ce = Input(Bool())
    val vid_hs = Input(Bool())
    val vid_vs = Input(Bool())
    val vid_de = Input(Bool())
    val vid_rgb = Input(UInt(24.W))
    val vid_field = Input(Bool())
    val vid_il = Input(Bool())
    val vblank_sys = Output(Bool())
    val sram_ceN = Output(Bool())
    val sram_weN = Output(Bool())
    val sram_oeN = Output(Bool())
    val sram_writeMaskN = Output(UInt(2.W))
    val sram_address = Output(UInt(18.W))
    val sram_dataIn = Input(UInt(16.W))
    val sram_dataOut = Output(UInt(16.W))
    val sram_dataDir = Output(Bool())
    val display_clk = Input(Clock())
    val display_rst = Input(Bool())
    val x = Input(UInt(10.W))
    val y = Input(UInt(10.W))
    val screen_w = Input(UInt(10.W))
    val screen_h = Input(UInt(10.W))
    val column_major = Input(Bool())
    val frame_start = Input(Bool())
    val rgb = Output(UInt(24.W))
    val capture_overflow = Output(Bool())
    val test = Input(Bool())
    val dbg_a = Output(UInt(32.W))
    val dbg_b = Output(UInt(32.W))
    val display_underflow = Output(Bool())
  })
}

object DcFb {
  /** Display clocks from a pixel request to its color. */
  val Latency = 5
}

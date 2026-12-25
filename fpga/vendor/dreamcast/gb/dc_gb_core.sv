// dc_gb_core.sv : the Dreamcast console for Game Bub (GB-419), the UMEM build of rtl/soc/dc_pocket.sv with the SDRAM pads as plain
// signals: the platform's top level owns the data pins' tristate (verilog/handheld/top.sv), so nothing here is an inout and there are
// no PSRAM pins. The loader, the disc feeder, the start rule and dc_sys are dc_pocket's, unchanged (claude/GB-416 a501395).
`default_nettype none
`ifndef DC_MHZ
 `define DC_MHZ 150
`endif
module dc_gb_core #(
    parameter bit FIPR_SER = 1'b0,
    parameter int T_INIT   = 200 * `DC_MHZ
) (
    input  wire         clk,                    // the console, DC_MHZ
    input  wire         clkp,                   // clk / 2, phase aligned
    input  wire         rst_n,                  // clk
    input  wire         man_rst_n,              // clk: the console is held in reset while low
    input  wire         clk_74a,                // the bridge's clock (here the platform's system clock)
    input  wire         slots_done,             // clk_74a: every file is loaded and the core is told to run
    // SDRAM pads (clk), registered in dc_umem's IOBs
    output wire  [12:0] pad_a,
    output wire  [1:0]  pad_ba, pad_dqm,
    output wire         pad_cke, pad_ras_n, pad_cas_n, pad_we_n,
    output wire  [15:0] pad_dq_o,
    output wire         pad_dq_oe,
    input  wire  [15:0] pad_dq_i,
    // the bridge (clk_74a)
    input  wire         bridge_wr,
    input  wire  [31:0] bridge_addr,
    input  wire  [31:0] bridge_wr_data,
    input  wire         bridge_rd,
    output wire  [31:0] bridge_rd_data,
    output wire         bridge_rd_done,
    // the disc's track reads (dc_discfeed)
    input  wire         info_tgl,
    output wire         t_read,
    output wire  [15:0] t_id,
    output wire  [31:0] t_off, t_addr, t_len,
    input  wire         t_done,
    input  wire  [2:0]  t_err,
    // controller (clk)
    input  wire  [15:0] pad_btn,
    input  wire  [7:0]  pad_lt, pad_rt, pad_jx, pad_jy,
`ifdef UM_PRI
    input  wire  [1:0]  vid_pri,                // a setting: how soon video memory goes ahead of main memory (dc_umem v_pri)
`endif
    input  wire         rtc_set,
    input  wire  [31:0] rtc_val,
    // video and sound (clk)
    output wire         vid_ce, vid_hs, vid_vs, vid_de,
    output wire  [23:0] vid_rgb,
    output wire         vid_field, vid_il,
    output wire         aud_valid,
    output wire  [15:0] aud_l, aud_r,
    output wire  [31:0] dbg_pc,
    output wire         dbg_run,
    output wire  [31:0] dbg_d,
    output wire  [191:0] dbg_gb,
    input  wire  [8:0]  tr_ra,                  // clk_74a: the packet trace's read side
    output wire  [31:0] tr_q,
    output wire  [9:0]  tr_n,
    output wire         ready
);
    wire        vram_rd_req, vram_rd_burst, vram_rd_v32, vram_rd_long, vram_rd_ready, vram_rd_valid, vram_rd_last;
    wire [23:3] vram_rd_addr;
    wire [63:0] vram_rd_data;
    wire        vram_wr_req, vram_wr_burst, vram_wr_last, vram_wr_v32, vram_wr_long, vram_wr_ready;
    wire [23:3] vram_wr_addr;
    wire [63:0] vram_wr_data;
    wire [7:0]  vram_wr_be;
    assign {vram_rd_ready, vram_rd_valid, vram_rd_data, vram_rd_last, vram_wr_ready} = '0;
    // ---- the loader and the start
    wire        ld_req, ld_main, ld_ready, ld_idle;
    wire [23:3] ld_addr;
    wire [63:0] ld_data;
    wire [7:0]  ld_be;
    wire        gen_wr;
    wire [23:2] gen_word;
    wire [31:0] gen_data;
    wire        lr_req, lr_main, lr_ready, lr_valid;
    wire [23:3] lr_addr;
    wire [63:0] lr_data;
    dc_loader u_loader (.clk_74a, .clk, .rst(!rst_n), .bridge_wr, .bridge_addr, .bridge_wr_data,
        .ld_req, .ld_main, .ld_addr, .ld_data, .ld_be, .ld_ready, .idle(ld_idle),
        .gen_wr, .gen_word, .gen_data,
        .bridge_rd, .bridge_rd_data, .bridge_rd_done, .lr_req, .lr_main, .lr_addr, .lr_ready, .lr_valid, .lr_data);
    wire [15:0] dbg_g1, dbg_feed;
    wire        disc_present, disc_done, disc_req;
    wire [23:0] disc_fad;
    wire [6:0]  disc_cnt;
    dc_discfeed u_disc (.clk, .rst(!rst_n), .clk_74a, .disc_req, .disc_fad, .disc_cnt, .disc_done, .disc_present, .ld_idle, .info_tgl,
        .t_read, .t_id, .t_off, .t_addr, .t_len, .t_done, .t_err, .br_wr(bridge_wr), .br_addr(bridge_addr), .br_data(bridge_wr_data),
        .gen_wr, .gen_word, .gen_data,
        .dbg(dbg_feed), .dbg2());
    assign dbg_d = {dbg_g1, dbg_feed};
    logic [1:0] done_s;
    always_ff @(posedge clk) done_s <= {done_s[0], slots_done};
    // as dc_pocket: the CPU starts when every file is loaded and the loader has written all it was given, and then keeps running
    logic run_l;
    always_ff @(posedge clk) begin
        if (!rst_n || !man_rst_n) run_l <= 1'b0;
        else if (done_s[1] && ld_idle) run_l <= 1'b1;
    end
    // ---- the console
    // man_rst_n only holds run_l (the CPU's power-on reset through `run`), never the CPU's manual reset: as the Pocket's core_top,
    // "EXPEVT would read 0x20 and the BIOS take its manual-reset path, which waits" (GB-419: the BIOS sat in a loop, black screen)
    wire sd_ready;
    dc_sys #(.FIPR_SER(FIPR_SER), .OBS(1'b0), .T_INIT(T_INIT), .VID_LONG(1'b1)) u_sys (.clk, .rst_n, .man_rst_n(1'b1), .run(run_l),
`ifdef UM_PRI
        .um_pri(vid_pri),
`endif
        .sdram_ready(sd_ready),
        .pad_a, .pad_ba, .pad_ras_n, .pad_cas_n, .pad_we_n, .pad_cke, .pad_dqm, .pad_dq_o, .pad_dq_oe, .pad_dq_i,
        .vram_rd_req, .vram_rd_addr, .vram_rd_burst, .vram_rd_v32, .vram_rd_long, .vram_rd_ready, .vram_rd_valid, .vram_rd_data, .vram_rd_last,
        .vram_wr_req, .vram_wr_addr, .vram_wr_data, .vram_wr_be, .vram_wr_burst, .vram_wr_last, .vram_wr_v32, .vram_wr_long, .vram_wr_ready,
        .ld_req, .ld_main, .ld_addr, .ld_data, .ld_be, .ld_ready, .lr_req, .lr_main, .lr_addr, .lr_ready, .lr_valid, .lr_data,
        .nmi_in(1'b0), .disc_present, .disc_req, .disc_fad, .disc_cnt, .disc_done, .pad_btn, .pad_lt, .pad_rt, .pad_jx, .pad_jy,
        .pad_j2x(8'h80), .pad_j2y(8'h80), .px_dat(192'd0), .px_conn(3'd0), .pl_start(), .pl_port(), .pl_valid(1'b0), .pl_dat(64'd0), .pl_conn(1'b0),
        .cd_l(16'd0), .cd_r(16'd0), .rtc_set, .rtc_val, .aud_valid, .aud_l, .aud_r, .dbg_au(),
        .vid_ce, .vid_hs, .vid_vs, .vid_de, .vid_rgb, .vid_field, .vid_il,
        .ret_n(), .dbg_pc, .dbg_gb, .tr_clk(clk_74a), .tr_ra, .tr_q, .tr_n, .dbg_st(), .dbg_y(), .dbg_s(), .dbg_g1, .dbg_h(), .dbg_istnrm(), .dbg_x(), .sleeping(), .exit_v(), .exit_code());
    assign ready = sd_ready;
    assign dbg_run = run_l && ready;
endmodule
`default_nettype wire

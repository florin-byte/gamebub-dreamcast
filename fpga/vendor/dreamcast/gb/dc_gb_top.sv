// dc_gb_top.sv : the Dreamcast core's Game Bub boundary (GB-419, rev2).
//   clk_sys    the platform's system clock, 75 MHz: the host interface, the bridge (dc_loader's clk_74a) and dc_pocket's clkp
//   clk        the console, 150 MHz, phase aligned with clk_sys (the same MMCM, clk_sys = clk / 2)
//   clk_sdram  clk's frequency with the SDRAM phase, only for the ODDR that forwards the SDRAM clock; fine phase shift from R_PSH
// Host memory map (HostV0 mem, 32-bit words):
//   0x0000_0000 .. 0x0000_0FFF  registers (below)
//   0x1000_0000 .. 0x1FFF_FFFF  the bridge: host address bits 27:0 are dc_loader's bridge address (aux space: boot ROM at 0x0,
//                               flash at 0x20_0000, memory card at 0x22_0000; bit 24 the main RAM). Reads go through dc_loader's
//                               read port: the word comes when the loader has it (only the saves are read back).
//   0xF000_0000 .. 0xF000_000F  commandHost words, 0xF000_1000 .. 0xF000_101F commandCore words
// The disc (on-demand file 0, served by the firmware as one raw image, the sector at FAD f at byte (f - 150) * 2352): at CORE_RUN the core
// asks for its GD-ROM table (DISC_GET_GDROM_TABLE 0x8401: file 0, to host 0x1500_0000 = the bridge's TKB, which dc_discfeed watches), then
// starts the console with dc_discfeed's info_tgl; each track read of dc_discfeed (t_read) is a FILE_READ of file 0 into the sector ring
// (host 0x1000_0000 + t_addr, through the loader). Without a disc the table request fails, dc_discfeed has no mark: no disc.
// Registers (word index):
//   0x00 R_ID 'DC01'   0x01 R_CTRL (settings, below)   0x02 R_PSH SDRAM phase steps (signed, 1/56 VCO period)
//   0x04..0x06 RTC from the firmware (core.json "rtc" 0x10): BCD {day, hour, minute, second}, {year % 100, month}, a toggle
//   0x08.. diagnostic, read only (core.json diag_log)
// R_CTRL: bit 0 the D-pad is the analog stick too when the controller has none (default 1), bit 1 L1/R1 are the triggers (default 1)
`default_nettype none
module dc_gb_top #(
    parameter int RD_WAIT = 255
) (
    input  wire         clk_sys,
    input  wire         clk,
    input  wire         clk_sdram,
    input  wire         reset,                  // clk_sys
    output reg          ps_en = 1'b0,
    output reg          ps_incdec = 1'b0,
    input  wire         ps_done,
    // HostV0
    input  wire         host_enable,
    input  wire         host_write,
    input  wire  [31:0] host_address,
    input  wire  [31:0] host_wdata,
    output reg   [31:0] host_rdata,
    output reg          host_done,
    input  wire         host_cmd_request,
    output wire         host_cmd_busy,
    output reg          host_cmd_done,
    output reg          host_cmd_error,
    output wire         core_cmd_request,
    input  wire         core_cmd_done,
    input  wire         core_cmd_error,
    // controller (clk_sys): {select, r2, l2, r1, l1, start, y, x, b, a, right, left, down, up}, the left stick, the triggers
    input  wire  [13:0] buttons,
    input  wire         analog_on,
    input  wire  [7:0]  stick_x, stick_y,       // signed, 0 the centre
    input  wire  [7:0]  trig_l, trig_r,
    // SDRAM (the platform's pins)
    output wire         sdram_clk,
    output wire         sdram_cke,
    output wire         sdram_cs_n,
    output wire         sdram_ras_n,
    output wire         sdram_cas_n,
    output wire         sdram_we_n,
    output wire  [1:0]  sdram_dqm,
    output wire  [1:0]  sdram_ba,
    output wire  [12:0] sdram_a,
    output wire  [15:0] sdram_dq_out,
    output wire         sdram_dq_oe,
    input  wire  [15:0] sdram_dq_in,
    // video (clk), for the frame writer
    output wire         vid_ce, vid_hs, vid_vs, vid_de,
    output wire  [23:0] vid_rgb,
    output wire         vid_field, vid_il,
    // sound (clk_sys): a pulse a sample, 44.1 kHz
    output reg          audio_valid,
    output reg   [15:0] audio_l, audio_r,
    output wire         running,                // clk_sys: the console runs (the frame writer may show black otherwise)
    input  wire  [31:0] fb_dbg_a,               // the frame writer's capture counts (diagnostic only, GB-419; its display counts are in another clock and stay in dc_gb_fb)
    output wire         fb_test,                // clk_sys, ctrl[2]: the frame writer stores a test pattern instead of the console's pixels
    input  wire  [1:0]  fb_errors               // the frame writer's sticky flags: {display underflow, capture overflow} (diagnostic only)
);
    // ---------------------------------------------------------------- resets
    (* ASYNC_REG = "TRUE" *) reg [2:0] rst_c = 3'b111;
    always @(posedge clk or posedge reset)
        if (reset) rst_c <= 3'b111; else rst_c <= {rst_c[1:0], 1'b0};
    wire rst_n = !rst_c[2];

    // ---------------------------------------------------------------- SDRAM phase (PSCLK = clk_sys), as saturn_gb_top's GB-234
    reg signed [8:0] ps_tgt = 9'sd0, ps_cur = 9'sd0;
    reg ps_busy = 1'b0;
    always @(posedge clk_sys) begin
        ps_en <= 1'b0;
        if (!ps_busy && ps_cur != ps_tgt) begin
            ps_en <= 1'b1; ps_incdec <= (ps_tgt > ps_cur); ps_busy <= 1'b1;
        end
        if (ps_busy && ps_done) begin
            ps_busy <= 1'b0; ps_cur <= ps_incdec ? ps_cur + 9'sd1 : ps_cur - 9'sd1;
        end
    end
    ODDR #(.DDR_CLK_EDGE("SAME_EDGE")) u_sdram_clk (
        .C(clk_sdram), .CE(1'b1), .D1(1'b1), .D2(1'b0), .R(1'b0), .S(1'b0), .Q(sdram_clk));
    assign sdram_cs_n = 1'b0;

    // ---------------------------------------------------------------- host side state
    reg  [31:0] host_cmd [4];
    reg  [31:0] ctrl;
    reg         setup_complete, bios_loaded, bios_writing, run_req, focused;
    reg  [21:0] bios_bytes;
    reg  [4:0]  halt_wait;
    reg  [31:0] rtc_w0, rtc_w1;
    reg         rtc_tgl_h;
    assign host_cmd_busy = host_cmd_request && !host_cmd_done && !host_cmd_error;
    // the core's requests (commandCore): the disc table at the start, then the disc's reads
    localparam [31:0] REQ_FILE_READ = 32'h0402, REQ_GD_TABLE = 32'h8401, TABLE_HOST = 32'h1500_0000;
    typedef enum logic [2:0] { D_IDLE, D_TABLE, D_TABLE_END, D_READY, D_READ, D_READ_END } dst_t;
    dst_t       dst;
    reg         cc_req, start_pending, disc_ok, info_tgl_r, t_read_q, t_done_r;
    reg  [2:0]  t_err_r;
    reg  [31:0] cc_words [6];
    reg  [31:0] core_res [3];
    reg  [31:0] c_reqs, c_req_err;
    assign core_cmd_request = cc_req;

    // the bridge
    reg         br_wr, br_rd;
    reg  [31:0] br_addr, br_data;
    wire [31:0] br_rd_data;
    reg  [15:0] rd_wait;
    wire        br_rd_done;                  // (GB-420) the loader's answer to a read: a toggle of the console's clock
    reg  [2:0]  rdd_s = 3'd0;
    reg         rd_got;
    reg         rd_busy;

    // ---------------------------------------------------------------- the console
    wire        t_read;
    wire        t_done = t_done_r;
    wire [15:0] t_id;
    wire [31:0] t_off, t_addr, t_len;
    wire [31:0] dbg_pc, dbg_d;
    wire [191:0] dbg_gb;
    reg  [8:0]  tr_ra = 9'd0; wire [31:0] tr_q; wire [9:0] tr_n;
    reg  [9:0]  tr_n_s;
    always @(posedge clk_sys) tr_n_s <= tr_n;
    wire        dbg_run, core_ready;
    wire        aud_valid;
    wire [15:0] aud_l, aud_r;
    // the controller, registered in clk_sys and used in clk (the same clock tree, two to one)
    reg  [15:0] pad_btn_s;
    reg  [7:0]  pad_lt_s, pad_rt_s, pad_jx_s, pad_jy_s;
    reg         man_rst_n_s, slots_done_s;
    reg         rtc_set_c;
    reg  [31:0] rtc_val_s;
    dc_gb_core u_core (.clk, .clkp(clk_sys), .rst_n, .man_rst_n(man_rst_n_s), .clk_74a(clk_sys), .slots_done(slots_done_s),
        .pad_a(sdram_a), .pad_ba(sdram_ba), .pad_dqm(sdram_dqm), .pad_cke(sdram_cke), .pad_ras_n(sdram_ras_n), .pad_cas_n(sdram_cas_n),
        .pad_we_n(sdram_we_n), .pad_dq_o(sdram_dq_out), .pad_dq_oe(sdram_dq_oe), .pad_dq_i(sdram_dq_in),
        .bridge_wr(br_wr), .bridge_addr(br_addr), .bridge_wr_data(br_data), .bridge_rd(br_rd), .bridge_rd_data(br_rd_data), .bridge_rd_done(br_rd_done),
        .info_tgl(info_tgl_r), .t_read, .t_id, .t_off, .t_addr, .t_len, .t_done, .t_err(t_err_r),
        .pad_btn(pad_btn_s), .pad_lt(pad_lt_s), .pad_rt(pad_rt_s), .pad_jx(pad_jx_s), .pad_jy(pad_jy_s),
`ifdef UM_PRI
        .vid_pri(ctrl[5:4]),                    // the setting "Video priority": 0 as built, 1 and 2 sooner
`endif
        .rtc_set(rtc_set_c), .rtc_val(rtc_val_s),
        .vid_ce, .vid_hs, .vid_vs, .vid_de, .vid_rgb, .vid_field, .vid_il,
        .aud_valid, .aud_l, .aud_r, .dbg_pc, .dbg_run, .dbg_d, .dbg_gb, .tr_ra, .tr_q, .tr_n, .ready(core_ready));

    // ---------------------------------------------------------------- controller
    //   Dreamcast pad_btn: {4'b0, D, X, Y, Z, right, left, down, up, Start, A, B, C}; a lower stick y is up; 0x80 the centre
    wire b_up = buttons[0], b_down = buttons[1], b_left = buttons[2], b_right = buttons[3];
    wire b_a = buttons[4], b_b = buttons[5], b_x = buttons[6], b_y = buttons[7], b_start = buttons[8];
    wire b_l1 = buttons[9], b_r1 = buttons[10];
    wire [7:0] sx = stick_x ^ 8'h80, sy = stick_y ^ 8'h80;       // offset binary
    wire       s_dead = sx > 8'd116 && sx < 8'd140 && sy > 8'd116 && sy < 8'd140;
    wire       use_stick = analog_on && !s_dead;
    wire [7:0] kx = (b_left == b_right) ? 8'h80 : b_left ? 8'h00 : 8'hFF;
    wire [7:0] ky = (b_up == b_down) ? 8'h80 : b_up ? 8'h00 : 8'hFF;
    always @(posedge clk_sys) begin
        // by position (Game Bub has the SNES layout, the Dreamcast the other): bottom B -> A, right A -> B, left Y -> X, top X -> Y
        pad_btn_s <= {4'b0000, 1'b0, b_y, b_x, 1'b0, b_right, b_left, b_down, b_up, b_start, b_b, b_a, 1'b0};
        pad_jx_s  <= use_stick ? sx : ctrl[0] ? kx : 8'h80;
        pad_jy_s  <= use_stick ? sy : ctrl[0] ? ky : 8'h80;
        pad_lt_s  <= (ctrl[1] && b_l1) ? 8'hFF : trig_l;
        pad_rt_s  <= (ctrl[1] && b_r1) ? 8'hFF : trig_r;
        slots_done_s <= setup_complete && run_req;
        man_rst_n_s  <= run_req;
    end

    // ---------------------------------------------------------------- RTC: the firmware's BCD date to the Dreamcast's seconds since 1950
    function automatic [6:0] bcd(input [7:0] v); return 7'(v[7:4] * 10 + v[3:0]); endfunction
    reg  [2:0]  rtc_tgl_q;
    reg         rtc_go, rtc_go2;
    reg  [16:0] rtc_days;
    reg  [16:0] rtc_sod;
    reg  [31:0] rtc_val_h;
    reg         rtc_ready_tgl = 1'b0;
    wire [6:0]  r_yy = bcd(rtc_w1[15:8]), r_mo = bcd(rtc_w1[7:0]), r_dd = bcd(rtc_w0[31:24]);
    wire [6:0]  r_hh = bcd(rtc_w0[23:16]), r_mi = bcd(rtc_w0[15:8]), r_ss = bcd(rtc_w0[7:0]);
    wire [11:0] r_year = 12'd2000 + r_yy;
    wire        r_leap = r_year[1:0] == 2'b00;
    reg  [8:0]  r_cum;
    always @* case (r_mo)
        7'd1: r_cum = 9'd0;   7'd2: r_cum = 9'd31;  7'd3: r_cum = 9'd59;  7'd4: r_cum = 9'd90;
        7'd5: r_cum = 9'd120; 7'd6: r_cum = 9'd151; 7'd7: r_cum = 9'd181; 7'd8: r_cum = 9'd212;
        7'd9: r_cum = 9'd243; 7'd10: r_cum = 9'd273; 7'd11: r_cum = 9'd304; default: r_cum = 9'd334;
    endcase
    always @(posedge clk_sys) begin
        rtc_tgl_q <= {rtc_tgl_q[1:0], rtc_tgl_h};
        rtc_go <= rtc_tgl_q[2] != rtc_tgl_q[1];
        rtc_go2 <= rtc_go;
        if (rtc_go) begin
            // days from 1950-01-01: whole years, the leap days of 1952 .. year-1, this year's days
            rtc_days <= 17'((r_year - 12'd1950) * 365) + 17'((r_year - 12'd1) >> 2) - 17'd487 + 17'(r_cum) + 17'(r_dd) - 17'd1
                      + ((r_leap && r_mo > 7'd2) ? 17'd1 : 17'd0);
            rtc_sod  <= 17'(r_hh * 3600) + 17'(r_mi * 60) + 17'(r_ss);
        end
        if (rtc_go2) begin
            rtc_val_h <= 32'(rtc_days) * 32'd86400 + 32'(rtc_sod);
            rtc_ready_tgl <= ~rtc_ready_tgl;
        end
    end
    // to clk: the value is stable long before the toggle arrives
    reg [2:0] rtc_rt;
    always @(posedge clk) begin
        rtc_rt <= {rtc_rt[1:0], rtc_ready_tgl};
        rtc_val_s <= rtc_val_h;
        rtc_set_c <= rtc_rt[2] != rtc_rt[1];
    end

    // ---------------------------------------------------------------- sound to clk_sys
    reg        a_tgl = 1'b0;
    reg [15:0] a_l, a_r;
    always @(posedge clk) if (aud_valid) begin a_l <= aud_l; a_r <= aud_r; a_tgl <= ~a_tgl; end
    reg [2:0] a_q;
    always @(posedge clk_sys) begin
        a_q <= {a_q[1:0], a_tgl};
        audio_valid <= a_q[2] != a_q[1];
        if (a_q[2] != a_q[1]) begin audio_l <= a_l; audio_r <= a_r; end
    end

    // ---------------------------------------------------------------- diagnostics (clk counters read in clk_sys)
    reg [31:0] c_frames = 0, c_samples = 0, c_treads = 0, c_ticks = 0;
    reg        vs_d, tr_d;
    always @(posedge clk) begin
        vs_d <= vid_vs; tr_d <= t_read;
        if (vid_vs && !vs_d) c_frames <= c_frames + 1;
        if (aud_valid) c_samples <= c_samples + 1;
        if (t_read && !tr_d) c_treads <= c_treads + 1;
        c_ticks <= c_ticks + 1;
    end
    reg [31:0] d_frames, d_samples, d_treads, d_ticks, d_pc, d_d;
    reg        d_run, d_ready;
    reg [31:0] c_wr = 0, c_rd = 0;
    always @(posedge clk_sys) begin
        d_frames <= c_frames; d_samples <= c_samples; d_treads <= c_treads; d_ticks <= c_ticks;
        d_pc <= dbg_pc; d_d <= dbg_d; d_run <= dbg_run; d_ready <= core_ready;
    end
    assign running = d_run;
    assign fb_test = ctrl[2];
    // GB-419, the diagnostic log: the console's picture as it leaves the core, a field at a time: lit pixels and lines with pixels
    reg [19:0] v_lit, v_lit_l; reg [8:0] v_ln, v_ln_l; reg v_de_d;
    always @(posedge clk) begin
        if (vid_ce) begin
            v_de_d <= vid_de;
            if (vid_de && vid_rgb != 24'd0 && !(&v_lit)) v_lit <= v_lit + 1'b1;
            if (!vid_de && v_de_d && !(&v_ln)) v_ln <= v_ln + 1'b1;
        end
        if (vid_vs && !vs_d) begin v_lit_l <= v_lit; v_ln_l <= v_ln; v_lit <= 20'd0; v_ln <= 9'd0; end
    end
    // sampled as the other counts are (they may be caught changing: diagnostic only)
    reg [31:0] d_vid, d_fa; reg [191:0] d_gb;
    always @(posedge clk_sys) begin d_vid <= {v_ln_l, 3'd0, v_lit_l}; d_fa <= fb_dbg_a; d_gb <= dbg_gb; end
    (* ASYNC_REG = "TRUE" *) reg [1:0] fb_err_q, fb_err_s;
    always @(posedge clk_sys) begin fb_err_q <= fb_errors; fb_err_s <= fb_err_q; end

    // ---------------------------------------------------------------- host memory and commands
    wire sel_host_cmd = host_address[31:4] == (32'hF000_0000 >> 4);
    wire sel_core_cmd = host_address[31:5] == (32'hF000_1000 >> 5);
    wire sel_reg      = host_address[31:28] == 4'h0;
    wire sel_br       = host_address[31:28] == 4'h1;
    wire [9:0] ri     = host_address[11:2];
    wire [31:0] status_word = {20'd0, bios_writing, bios_loaded, setup_complete, run_req, focused, ps_busy, d_ready, d_run, 4'd0};
    reg  [31:0] reg_q;
    always @* case (ri)
        10'h000: reg_q = 32'h4443_3031;                       // 'DC01'
        10'h001: reg_q = ctrl;
        10'h002: reg_q = 32'(ps_cur);
        10'h004: reg_q = rtc_w0;
        10'h005: reg_q = rtc_w1;
        10'h006: reg_q = {31'd0, rtc_tgl_h};
        10'h008: reg_q = status_word;
        10'h009: reg_q = d_pc;
        10'h00A: reg_q = d_frames;
        10'h00B: reg_q = d_samples;
        10'h00C: reg_q = c_wr;
        10'h00D: reg_q = c_rd;
        10'h00E: reg_q = d_treads;
        10'h00F: reg_q = d_ticks;
        10'h010: reg_q = d_d;
        10'h011: reg_q = {10'd0, bios_bytes};
        10'h012: reg_q = rtc_val_h;
        10'h013: reg_q = {disc_ok, 4'd0, 3'(dst), 24'd0};
        10'h014: reg_q = c_reqs;
        10'h015: reg_q = c_req_err;
        10'h016: reg_q = {30'd0, fb_err_s};
        10'h017: reg_q = d_vid;                               // {lines with pixels, 3'd0, lit pixels} of the console's last field
        10'h018: reg_q = d_fa;                                // the frame writer's capture: {fields published, the last field's stored words / 2}
        10'h019: reg_q = d_gb[159:128];                       // the render: {STARTRENDER writes, rend_busy, walker busy, 0, walker state, tile write-backs}
        10'h01F: reg_q = (10'(tr_ra) < tr_n_s) ? tr_q : 32'hDEAD0000;   // the packet trace: an entry a read, in order (0xDEAD0000: none yet)
        10'h020: reg_q = {6'd0, tr_n_s, 7'd0, tr_ra};        // {entries written, the next entry read}
        10'h01E: reg_q = d_gb[191:160];                       // {the TA's state, its parser's, the video-memory channels, 0}
        10'h01D: reg_q = d_gb[127:96];                        // {list ends (five 4-bit counts), the TA busy, the last write-back's tile y, x}
        10'h01A: reg_q = d_gb[95:64];                         // {V-blank-in events, renders done}
        10'h01B: reg_q = d_gb[63:32];                         // {PVR DMA ends, writes to ISTNRM}
        10'h01C: reg_q = d_gb[31:0];                          // {ear, g_q, cpu_pass, deferred writes, interrupts taken, CPU writes}
        default: reg_q = 32'd0;
    endcase

    always @(posedge clk_sys) begin
        rdd_s <= {rdd_s[1:0], br_rd_done};
        host_done <= 1'b0;
        br_wr <= 1'b0; br_rd <= 1'b0;
        if (reset) begin
            ctrl <= 32'h3; ps_tgt <= 9'sd0;
            rtc_w0 <= '0; rtc_w1 <= 32'h0101; rtc_tgl_h <= 1'b0;
            for (integer i = 0; i < 4; i = i + 1) host_cmd[i] <= 32'd0;
            host_cmd_done <= 1'b0; host_cmd_error <= 1'b0; halt_wait <= 5'd0;
            setup_complete <= 1'b0; bios_loaded <= 1'b0; bios_writing <= 1'b0; bios_bytes <= '0;
            run_req <= 1'b0; focused <= 1'b0; rd_busy <= 1'b0;
            dst <= D_IDLE; cc_req <= 1'b0; start_pending <= 1'b0; disc_ok <= 1'b0; info_tgl_r <= 1'b0;
            t_read_q <= 1'b0; t_done_r <= 1'b0; t_err_r <= 3'd0; c_reqs <= 0; c_req_err <= 0;
            for (integer i = 0; i < 6; i = i + 1) cc_words[i] <= 32'd0;
            for (integer i = 0; i < 3; i = i + 1) core_res[i] <= 32'd0;
        end else begin
            // ---- memory
            if (rd_busy) begin
                // (GB-420) the word is the loader's when its answer has come (the console runs meanwhile and the loader is the memory's last
                // master: a fixed wait gave the word before); without an answer in 65535 clocks, or outside the loader's window, what is there
                if (rdd_s[2] != rdd_s[1]) rd_got <= 1'b1;
                if (rd_got || rd_wait == 16'd0) begin rd_busy <= 1'b0; host_rdata <= br_rd_data; host_done <= 1'b1; end
                else rd_wait <= rd_wait - 16'd1;
            end else if (host_enable && !host_done) begin
                if (sel_br) begin
                    br_addr <= {4'h0, host_address[27:0]};
                    if (host_write) begin
                        br_data <= host_wdata; br_wr <= 1'b1; host_done <= 1'b1; c_wr <= c_wr + 1;
                        // GB-419: the firmware's image is the whole disc, the sector of LBA L at L * 2352 (FILE_READ of file 0), while
                        // dc_discfeed asks per track (t_id, t_off from the track's first LBA). The table therefore tells the core of ONE
                        // track at LBA 0 (TKB+0x800 = 0, the mark's count 1): t_off is then the sector's place in the whole image. The
                        // information block (TOCs, sessions) is passed as it is, so the console still sees every track.
                        if (host_address[27:12] == 16'h5000 && host_address[11:2] >= 10'h200 && host_address[11:2] < 10'h210) br_data <= 32'd0;
                        if (host_address[27:12] == 16'h5000 && host_address[11:2] == 10'h3FF) br_data <= {host_wdata[31:4], 4'd1};
                        if (bios_writing && host_address[27:21] == 7'd0) bios_bytes <= bios_bytes + 22'd4;
                    end else begin
                        br_rd <= 1'b1; rd_busy <= 1'b1; rd_got <= 1'b0; rd_wait <= host_address[27:25] == 3'd0 ? 16'hFFFF : 16'(RD_WAIT); c_rd <= c_rd + 1;
                    end
                end else begin
                    host_done <= 1'b1;
                    if (!host_write && sel_reg && ri == 10'h01F && 10'(tr_ra) < tr_n_s && tr_ra != 9'd511) tr_ra <= tr_ra + 1'b1;
                    if (host_write) begin
                        if (sel_host_cmd) host_cmd[host_address[3:2]] <= host_wdata;
                        else if (sel_core_cmd) begin if (host_address[4:2] < 3'd3) core_res[host_address[3:2]] <= host_wdata; end
                        else if (sel_reg) case (ri)
                            10'h001: ctrl <= host_wdata;
                            10'h002: ps_tgt <= host_wdata[8:0];
                            10'h004: rtc_w0 <= host_wdata;
                            10'h005: rtc_w1 <= host_wdata;
                            10'h006: rtc_tgl_h <= host_wdata[0];
                            default: ;
                        endcase
                    end else begin
                        host_rdata <= sel_host_cmd ? host_cmd[host_address[3:2]] :
                                      (sel_core_cmd && host_address[4:2] < 3'd6) ? cc_words[host_address[4:2]] : sel_reg ? reg_q : 32'd0;
                    end
                end
            end

            // ---- commands (the protocol of saturn_gb_top, without the disc)
            if (!host_cmd_request) begin host_cmd_done <= 1'b0; host_cmd_error <= 1'b0; end
            else if (halt_wait != 5'd0) begin
                halt_wait <= halt_wait - 5'd1;
                if (halt_wait == 5'd1) host_cmd_done <= 1'b1;
            end else if (!host_cmd_done && !host_cmd_error) begin
                host_cmd_done <= 1'b1;
                case (host_cmd[0][15:0])
                    16'h0000: host_cmd[0] <= !d_ready ? 32'd1 : !setup_complete ? 32'd2 : run_req ? 32'd4 : 32'd3;
                    16'h0102: if (bios_loaded) setup_complete <= 1'b1;
                              else begin host_cmd_done <= 1'b0; host_cmd_error <= 1'b1; end
                    16'h0100: if (!setup_complete || !bios_loaded) begin host_cmd_done <= 1'b0; host_cmd_error <= 1'b1; end
                              else if (dst == D_IDLE) start_pending <= 1'b1;      // the disc table first, then the start
                              else run_req <= 1'b1;
                    // halt: the console is held in reset (the firmware halts only to quit or to reset the core)
                    16'h0101: begin run_req <= 1'b0; halt_wait <= 5'd16; host_cmd_done <= 1'b0; end
                    16'h0200: focused <= host_cmd[1][0];
                    16'h0300: if (run_req) begin host_cmd_done <= 1'b0; host_cmd_error <= 1'b1; end
                              else if (host_cmd[1] == 32'd1) begin
                                  bios_loaded <= 1'b0; bios_writing <= 1'b1; bios_bytes <= '0; setup_complete <= 1'b0;
                              end
                    16'h0301: if (host_cmd[1] == 32'd1) begin
                                  bios_writing <= 1'b0;
                                  bios_loaded <= bios_writing && bios_bytes == 22'h20_0000 && host_cmd[2] == 32'h20_0000;
                                  if (!bios_writing || bios_bytes != 22'h20_0000 || host_cmd[2] != 32'h20_0000) begin
                                      host_cmd_done <= 1'b0; host_cmd_error <= 1'b1;
                                  end
                              end
                    // read back: the flash (file 2) and the memory card (file 3), 128 KB each; the console keeps running
                    16'h0302: host_cmd[0] <= (host_cmd[1] == 32'd2 || host_cmd[1] == 32'd3) ? 32'h2_0000 : 32'd0;
                    16'h0303: ;
                    default: ;                                 // acknowledged, nothing to do
                endcase
            end

            // ---- the disc: the core's requests
            t_read_q <= t_read;
            case (dst)
                D_IDLE: if (start_pending) begin
                    cc_words[0] <= REQ_GD_TABLE; cc_words[1] <= 32'd0; cc_words[2] <= TABLE_HOST;
                    cc_words[3] <= 32'd0; cc_words[4] <= 32'd0; cc_words[5] <= 32'd0;
                    core_res[0] <= 32'hFFFF_FFFF;
                    cc_req <= 1'b1; c_reqs <= c_reqs + 1; dst <= D_TABLE;
                end
                D_TABLE: if (core_cmd_done || core_cmd_error) begin
                    cc_req <= 1'b0;
                    disc_ok <= core_cmd_done && !core_cmd_error && core_res[0] == 32'd0;
                    if (core_cmd_error || core_res[0] != 32'd0) c_req_err <= c_req_err + 1;
                    dst <= D_TABLE_END;
                end
                D_TABLE_END: if (!core_cmd_done && !core_cmd_error) begin
                    // the table is in (or there is none): dc_discfeed reads it, the console starts
                    info_tgl_r <= ~info_tgl_r; start_pending <= 1'b0; run_req <= 1'b1; dst <= D_READY;
                end
                D_READY: if (t_read && !t_read_q) begin
                    // a track read: its fields hold while t_read is up and until the next job
                    t_done_r <= 1'b0;
                    cc_words[0] <= REQ_FILE_READ; cc_words[1] <= 32'd0; cc_words[2] <= {4'h1, t_addr[27:0]};
                    cc_words[3] <= t_off; cc_words[4] <= 32'd0; cc_words[5] <= t_len;
                    core_res[0] <= 32'hFFFF_FFFF;
                    cc_req <= 1'b1; c_reqs <= c_reqs + 1; dst <= D_READ;
                end else if (start_pending) begin
                    start_pending <= 1'b0; run_req <= 1'b1;      // a CORE_RUN after a halt (the menu's reset): the table is kept
                end
                D_READ: if (core_cmd_done || core_cmd_error) begin
                    cc_req <= 1'b0;
                    t_err_r <= (core_cmd_error || core_res[0] != 32'd0) ? 3'd1 : 3'd0;
                    if (core_cmd_error || core_res[0] != 32'd0) c_req_err <= c_req_err + 1;
                    dst <= D_READ_END;
                end
                D_READ_END: if (!core_cmd_done && !core_cmd_error) begin t_done_r <= 1'b1; dst <= D_READY; end
                default: dst <= D_IDLE;
            endcase
        end
    end
endmodule
`default_nettype wire

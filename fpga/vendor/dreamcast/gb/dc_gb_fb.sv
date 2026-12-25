`timescale 1ns/1ps
// GB-419b: 320x240 RGB565, three 76800-word banks of asynchronous SRAM (GB-419: three, so that no field is dropped).
// clk = 150 MHz, clk_sys = 75 MHz; display_clk is unrelated (LCD/HDMI).
// A word takes FIVE clk cycles: address/setup, access, access, completion,
// release. Read access = 20 ns; WE low = 13.33 ns; a neutral bus cycle
// separates transactions. Capacity = 30 Mword/s, subject to board I/O timing.
// At 60 fields/s: capture = 4.608 Mword/s. The four-line cache reads each
// source word once (4.608 Mword/s), for BOTH LCD column scan and HDMI row
// scan. Worst-case lookahead adds 3*320*60 = 0.0576 Mword/s. Total <9.28
// Mword/s (31%). Capture peak is 6.75 Mword/s: a single pending word is
// sufficient (>=22 clk cycles between words; <=10 cycles service time).
// A 320-word line fills in <=13.77 us including peak capture arbitration;
// two lines fit the HDMI one-line pre-roll (858/27 MHz = 31.78 us).
// Four logical cache lines, duplicated for two independent minor-axis reads:
// 4*2*320*16 = 40960 bits, typically 8 RAMB18 = 4 RAMB36 after padding.
// No full-frame BRAM, no asynchronous FIFO; one held request/ack mailbox.
//
// Three banks: the one the display reads, the one published and not yet taken, the one being written. A completed bank stays
// immutable until the display's frame_start takes it; the producer then writes the third. A field is dropped (its bank written
// again) only when the display has not taken the previous one in a whole field time. The producer never writes the displayed
// bank (GB-419: with two banks a field was dropped whenever the display's frame_start came after the next field's first line:
// 24 % of them on the console). All three resets must cover the same reset epoch.
// frame_start needs >=28 us before the first active pixel. Raster requests
// must be sequential, with blanking between lines, at <=27 MHz. Switching
// scan order/geometry is supported only at frame_start. LATENCY >= 2.
module dc_gb_fb #(
    parameter integer LATENCY = 5,
    parameter bit FILTER = 1'b1
)(
    input wire clk, rst, clk_sys, rst_sys,
    input wire running,
    input wire vid_ce, vid_hs, vid_vs, vid_de,
    input wire [23:0] vid_rgb,
    input wire vid_field, vid_il,
    output reg vblank_sys,
    output wire sram_ceN,
    output reg sram_weN, sram_oeN,
    output wire [1:0] sram_writeMaskN,
    output reg [17:0] sram_address,
    input wire [15:0] sram_dataIn,
    output reg [15:0] sram_dataOut,
    output reg sram_dataDir,
    input wire display_clk, display_rst,
    input wire [9:0] x, y, screen_w, screen_h,
    input wire column_major, frame_start,
    output wire [23:0] rgb,
    input wire test,                // quasi-static: store a test pattern instead of the pixels (diagnostic, GB-419)
    output wire [31:0] dbg_a,       // clk: {fields published, the last field's stored words / 2}
    output wire [31:0] dbg_b,       // display_clk: {frames started with a picture, lit output pixels / 16 of the last frame}
    output reg capture_overflow,
    output reg display_underflow
);
    // Each interlaced field is a picture, exactly like the Pocket 240p path.
    wire unused_bits = &{1'b0, vid_field, vid_il, vid_rgb[18:16],
                         vid_rgb[9:8], vid_rgb[2:0], wx[31:8], wy[31:8],
                         minor0[31:9], minor1[31:9]};
    initial begin
        if (LATENCY < 2) $error("dc_gb_fb requires LATENCY >= 2");
    end
    assign sram_ceN = 1'b0;
    assign sram_writeMaskN = 2'b00;

    reg hs_q, vs_q, de_q, phase;
    reg [8:0] capture_x;
    reg [8:0] capture_y;
    reg [16:0] capture_count;
    reg capture, field_started;
    reg [1:0] write_bank, ready_bank;      // ready_bank: the last one published (the one the display reads once it has acknowledged)
    // The published field's height goes with its bank (GB-419): a picture of fewer than 240 lines (the BIOS's 239, a game's letterbox)
    // leaves the rows below it unwritten, with what an older field left there, a different rest in each of the three banks. The
    // display shows black below the height instead.
    reg [8:0] ready_rows;
    function automatic [17:0] bank_base(input [1:0] b);
        bank_base = b == 2'd0 ? 18'd0 : b == 2'd1 ? 18'd76800 : 18'd153600;
    endfunction
    reg publish;
    (* ASYNC_REG = "TRUE" *) reg ack_c1, ack_c2;
    reg acknowledge;
    wire owned = publish != ack_c2;
    reg pending_write;
    reg [17:0] write_address;
    reg [15:0] write_data;
    wire enqueue = running && capture && vid_ce && vid_de && !phase &&
                   capture_x < 320 && capture_y < 240;
    wire vs_start = vid_ce && vid_vs && !vs_q;
    reg [15:0] dbg_pubs, dbg_count;
    assign dbg_a = {dbg_pubs, dbg_count};

    // Display-to-SRAM bundled-data mailbox. Payload is held until ack.
    reg request, response;
    reg [1:0] request_bank; reg request_column;
    reg [8:0] request_line;
    (* ASYNC_REG = "TRUE" *) reg req_c1, req_c2;
    (* ASYNC_REG = "TRUE" *) reg pub_d1, pub_d2;
    (* ASYNC_REG = "TRUE" *) reg resp_d1, resp_d2;
    (* ASYNC_REG = "TRUE" *) reg run_d1, run_d2;
    reg [1:0] read_bank; reg frame_valid, frame_column;
    reg [8:0] read_rows;
    reg [9:0] frame_w, frame_h;
    reg [3:0] valid;
    reg [8:0] tags [0:3];
    reg [8:0] target_line;
    reg [8:0] outstanding_line;
    reg outstanding_epoch, epoch;
    // The line cache: one simple dual-port memory per line slot and copy (GB-419: a [0:3][0:319] array read four ways
    // at once was built from flip-flops, ~14k LUTs), each with ONE clk-domain write and ONE display read, no reset.
    reg [8:0] fill_index, fill_line;
    reg [1:0] fill_bank; reg fill_column, filling;
    wire [8:0] fill_length = fill_column ? 9'd240 : 9'd320;
    wire [17:0] fill_address = bank_base(fill_bank) +
           (fill_column ? (18'(fill_index)*18'd320 + 18'(fill_line)) :
                          (18'(fill_line)*18'd320 + 18'(fill_index)));
    typedef enum logic [2:0] {IDLE, SETUP, ACCESS, COMPLETE, RELEASE} state_t;
    state_t state;
    reg transaction_write;
    wire take_write = state == IDLE && pending_write;

    always @(posedge clk) begin
        ack_c1 <= acknowledge; ack_c2 <= ack_c1;
        req_c1 <= request; req_c2 <= req_c1;
        if (vid_ce) begin
            hs_q <= vid_hs; vs_q <= vid_vs; de_q <= vid_de;
            phase <= (vid_hs && !hs_q) ? 1'b1 : !phase;
            if (vid_hs && !hs_q) capture_x <= 0;
            if (vid_de) field_started <= 1;
            if (!vid_de && de_q && capture_y < 240) capture_y <= capture_y + 1'b1;
            if (vid_de && !phase && capture_x < 320) capture_x <= capture_x + 1'b1;
        end
        if (!running) capture <= 0;
        if (vs_start) begin
            capture_x <= 0; capture_y <= 0; capture_count <= 0;
            field_started <= 0;
            capture <= running;
            // A field captured from its first line is shown whatever its height (GB-419: with fewer than 240 lines, as the
            // console's 239 before the BIOS sets its mode, the count never reached 76800 and no field was ever published).
            dbg_count <= capture_count[16:1];
            // (the field's last word was written lines ago: the vertical sync comes after the vertical blanking's first lines. Waiting for an
            // idle memory here lost the field whenever the display was reading a line at that moment.)
            if (capture && field_started) begin
                // not owned: the display reads ready_bank, so the bank that is neither that one nor this field's is free. Owned: the
                // display may take ready_bank at any moment; this field is dropped and its bank is written again.
                if (!owned) begin
                    dbg_pubs <= dbg_pubs + 1'b1;
                    publish <= ~publish;
                    ready_bank <= write_bank; ready_rows <= capture_y;
                    write_bank <= 2'd3 - ready_bank - write_bank;
                end
            end
        end
        if (take_write) pending_write <= 0;
        if (enqueue) begin
            if (pending_write && !take_write) capture_overflow <= 1;
            pending_write <= 1;
            write_address <= bank_base(write_bank) + 18'(capture_y)*18'd320 + 18'(capture_x);
            // the test pattern: a white border, a 32-pixel grid, red across and green down
            write_data <= !test ? {vid_rgb[23:19],vid_rgb[15:10],vid_rgb[7:3]} :
                          (capture_x == 0 || capture_x == 319 || capture_y == 0 || capture_y == 239) ? 16'hffff :
                          {capture_x[7:3], capture_y[7:2], (capture_x[4:0] == 0 || capture_y[4:0] == 0) ? 5'h1f : 5'h00};
            capture_count <= capture_count + 1'b1;
        end
        if (!filling && req_c2 != response) begin
            filling <= 1; fill_index <= 0;
            fill_bank <= request_bank; fill_column <= request_column;
            fill_line <= request_line;
        end
        case (state)
            IDLE: begin
                if (pending_write || filling) begin
                    transaction_write <= pending_write;
                    sram_address <= pending_write ? write_address : fill_address;
                    sram_dataOut <= write_data;
                    sram_dataDir <= pending_write;
                    sram_oeN <= pending_write;
                    state <= SETUP;
                end
            end
            SETUP: begin
                if (transaction_write) sram_weN <= 0;
                state <= ACCESS;
            end
            ACCESS: state <= COMPLETE;
            COMPLETE: begin
                sram_weN <= 1; sram_oeN <= 1;
                if (!transaction_write) begin
                    if (fill_index == fill_length-1'b1) begin
                        filling <= 0; response <= req_c2;
                    end else fill_index <= fill_index + 1'b1;
                end
                state <= RELEASE;
            end
            RELEASE: begin sram_dataDir <= 0; state <= IDLE; end
            default: state <= IDLE;
        endcase
        if (rst) begin
            hs_q <= 0; vs_q <= 0; de_q <= 0; phase <= 0;
            capture_x <= 0; capture_y <= 0; capture_count <= 0;
            capture <= 0; field_started <= 1; write_bank <= 2'd1; ready_bank <= 2'd0; ready_rows <= 9'd240;
            publish <= 0; ack_c1 <= 0; ack_c2 <= 0;
            pending_write <= 0; write_address <= 0; write_data <= 0;
            req_c1 <= 0; req_c2 <= 0; response <= 0;
            filling <= 0; fill_index <= 0; fill_line <= 0;
            fill_bank <= 0; fill_column <= 0;
            state <= IDLE; transaction_write <= 0;
            sram_weN <= 1; sram_oeN <= 1; sram_dataDir <= 0;
            sram_address <= 0; sram_dataOut <= 0; capture_overflow <= 0;
            dbg_pubs <= 0; dbg_count <= 0;
        end
    end
    (* ASYNC_REG = "TRUE" *) reg vb_s1;
    always @(posedge clk_sys) begin
        vb_s1 <= vid_vs || !running;
        vblank_sys <= vb_s1;
        if (rst_sys) begin vb_s1 <= 1; vblank_sys <= 1; end
    end

    // The geometry's constants (GB-419): the picture's width, its left edge, the steps of the source position and the
    // sharp slopes depend only on the platform's screen size, so a serial divider works them out from screen_w/screen_h
    // (a few hundred display clocks) and the pixel path keeps one multiplication per axis. The steps are rounded up with
    // 22 fraction bits, which gives exactly floor(n * 40960 / W) for every odd n < 2W while 2W^2 < 2^22 (W < 1448).
    localparam integer KF = 22;
    reg [9:0] g_w, g_h; reg g_col, g_ok;                 // the screen the constants belong to
    reg [10:0] c_image_w, c_left; reg [37:0] c_kx, c_ky; reg [6:0] c_slope_x, c_slope_y;
    reg [9:0] s_w, s_h; reg s_col; reg [10:0] s_imgw; reg [37:0] s_kx, s_ky; reg [6:0] s_slx;
    reg [2:0] gst; reg [47:0] d_num, d_q; reg [15:0] d_den; reg [16:0] d_rem; reg [5:0] d_bit; reg d_busy;
    wire [16:0] d_try = {d_rem[15:0], d_num[d_bit]};
    function automatic [6:0] slope_of(input [37:0] q, input [16:0] r, input [15:0] den);
        reg [37:0] s;
        begin
            s = r == 0 ? q + 1 : q + (r >= 17'(den >> 1) ? 1 : 0);
            slope_of = s < 2 ? 7'd2 : (s > 127 ? 7'd127 : 7'(s));
        end
    endfunction
    always @(posedge display_clk) begin
        if (d_busy) begin
            // restoring division, one quotient bit a clock, from bit 47 down
            if (d_try >= {1'b0, d_den}) begin d_rem <= d_try - {1'b0, d_den}; d_q[d_bit] <= 1'b1; end
            else begin d_rem <= d_try; d_q[d_bit] <= 1'b0; end
            if (d_bit == 0) d_busy <= 0; else d_bit <= d_bit - 1;
        end else begin
            case (gst)
                3'd0: begin
                    s_w <= screen_w; s_h <= screen_h; s_col <= column_major;
                    d_num <= 48'(screen_h) * 4 + 1; d_den <= 16'd3; gst <= 3'd1;
                    d_rem <= 0; d_bit <= 47; d_busy <= 1;
                end
                3'd1: begin
                    s_imgw <= !s_col || d_q > 48'(s_w) ? 11'(s_w) : 11'(d_q);
                    gst <= 3'd2;
                end
                3'd2: begin
                    d_num <= (48'd40960 << KF) + 48'(s_imgw) - (s_imgw != 0 ? 48'd1 : 48'd0);
                    d_den <= s_imgw != 0 ? 16'(s_imgw) : 16'd1; gst <= 3'd3;
                    d_rem <= 0; d_bit <= 47; d_busy <= 1;
                end
                3'd3: begin
                    s_kx <= 38'(d_q);
                    d_num <= (48'd30720 << KF) + 48'(s_h) - (s_h != 0 ? 48'd1 : 48'd0);
                    d_den <= s_h != 0 ? 16'(s_h) : 16'd1; gst <= 3'd4;
                    d_rem <= 0; d_bit <= 47; d_busy <= 1;
                end
                3'd4: begin
                    s_ky <= 38'(d_q);
                    d_num <= 48'(s_imgw); d_den <= 16'd320; gst <= 3'd5;
                    d_rem <= 0; d_bit <= 47; d_busy <= 1;
                end
                3'd5: begin
                    s_slx <= slope_of(38'(d_q), d_rem, 16'd320);
                    d_num <= 48'(s_h); d_den <= 16'd240; gst <= 3'd6;
                    d_rem <= 0; d_bit <= 47; d_busy <= 1;
                end
                default: begin
                    c_image_w <= s_imgw; c_left <= (11'(s_w) - s_imgw) >> 1;
                    c_kx <= s_kx; c_ky <= s_ky; c_slope_x <= s_slx; c_slope_y <= slope_of(38'(d_q), d_rem, 16'd240);
                    g_w <= s_w; g_h <= s_h; g_col <= s_col; g_ok <= s_w != 0 && s_h != 0 && s_imgw != 0;
                    gst <= 3'd0;
                end
            endcase
        end
        if (display_rst) begin gst <= 3'd0; d_busy <= 0; g_ok <= 0; end
    end
    wire geometry_ok = g_ok && g_w == frame_w && g_h == frame_h && g_col == frame_column;

    // Pixel-center mapping in Q8, 64 polyphase positions, Q1.7 weights.
    // Wide integer arithmetic is deliberate; integration may specialize the
    // two fixed geometries to constants without changing this interface.
    integer image_w, left_edge, dx, sx, sy, ix0, ix1, iy0, iy1;
    integer wx, wy, slope_x, slope_y, major, minor0, minor1;
    reg in_picture, cache_hit, below;
    function automatic integer sharp_weight(input integer fixed_pos, input integer slope);
        integer w;
        begin
            w = ((fixed_pos & 255)/4 - 32)*slope*2 + 64;
            sharp_weight = w < 0 ? 0 : (w > 128 ? 128 : w);
        end
    endfunction
    always @* begin
        image_w = int'(c_image_w);
        left_edge = int'(c_left);
        dx = int'(x)-left_edge;
        in_picture = frame_valid && run_d2 && geometry_ok && x < frame_w && y < frame_h &&
                     dx >= 0 && dx < image_w;
        sx = dx < 0 ? 0 : int'((50'(2*dx+1) * 50'(c_kx)) >> KF) - 128;
        sy = int'((50'(2*int'(y)+1) * 50'(c_ky)) >> KF) - 128;
        if (sx < 0) sx = 0;
        if (sx > 319*256) sx = 319*256;
        if (sy < 0) sy = 0;
        if (sy > 239*256) sy = 239*256;
        ix0 = sx/256; iy0 = sy/256;
        ix1 = ix0 < 319 ? ix0+1 : ix0;
        iy1 = iy0 < 239 ? iy0+1 : iy0;
        slope_x = int'(c_slope_x); slope_y = int'(c_slope_y);
        wx = FILTER ? sharp_weight(sx,slope_x) : ((sx & 255) >= 128 ? 128 : 0);
        wy = FILTER ? sharp_weight(sy,slope_y) : ((sy & 255) >= 128 ? 128 : 0);
        // below the field's last line: black; on it: no share of the row under it
        below = iy0 >= int'(read_rows);
        if (iy0 + 1 >= int'(read_rows)) wy = 0;
        major = frame_column ? ix0 : iy0;
        minor0 = frame_column ? iy0 : ix0;
        minor1 = frame_column ? iy1 : ix1;
        cache_hit = valid[major%4] && tags[major%4] == 9'(major) &&
                    valid[(major+1)%4] && tags[(major+1)%4] == 9'(major+1);
        // At the last source line the second tap clamps to that same line.
        if (major == (frame_column ? 319 : 239))
            cache_hit = valid[major%4] && tags[major%4] == 9'(major);
    end

    integer wanted, limit;
    reg need_line;
    always @* begin
        limit = frame_column ? 320 : 240;
        wanted = int'(target_line);
        need_line = 0;
        for (integer n=2; n>=0; n=n-1) begin
            if (int'(target_line)+n < limit &&
                (!valid[(int'(target_line)+n)%4] ||
                  tags[(int'(target_line)+n)%4] != 9'(int'(target_line)+n))) begin
                wanted = int'(target_line)+n; need_line = 1;
            end
        end
    end
    always @(posedge display_clk) begin
        pub_d1 <= publish; pub_d2 <= pub_d1;
        resp_d1 <= response; resp_d2 <= resp_d1;
        run_d1 <= running; run_d2 <= run_d1;
        if (!run_d2) frame_valid <= 0;
        if (in_picture) target_line <= 9'(major);
        if (resp_d2 == request && outstanding_epoch == epoch) begin
            // Reasserting validity is harmless until the next request.
            if (request != completed_request) begin
                valid[outstanding_line[1:0]] <= 1;
                tags[outstanding_line[1:0]] <= outstanding_line;
            end
        end
        if (resp_d2 == request) completed_request <= request;
        if (frame_valid && need_line && resp_d2 == request && !frame_start &&
            completed_request == request) begin
            request <= ~request;
            request_bank <= read_bank; request_column <= frame_column;
            request_line <= 9'(wanted); outstanding_line <= 9'(wanted);
            outstanding_epoch <= epoch;
            valid[wanted%4] <= 0;
        end
        if (frame_start) begin
            frame_w <= screen_w; frame_h <= screen_h; frame_column <= column_major;
            target_line <= 0; valid <= 0; epoch <= ~epoch;
            if (pub_d2 != acknowledge) begin
                // ready_bank changes with the publication and stays as it is
                // until this ack has traversed the synchronizer back to clk.
                read_bank <= ready_bank; read_rows <= ready_rows;
                acknowledge <= pub_d2; frame_valid <= run_d2;
            end
        end
        if (in_picture && !cache_hit) display_underflow <= 1;
        if (display_rst) begin
            pub_d1 <= 0; pub_d2 <= 0; resp_d1 <= 0; resp_d2 <= 0;
            run_d1 <= 0; run_d2 <= 0;
            acknowledge <= 0; read_bank <= 0; read_rows <= 9'd240; frame_valid <= 0;
            frame_w <= 0; frame_h <= 0; frame_column <= 0;
            valid <= 0; target_line <= 0;
            request <= 0; request_bank <= 0; request_column <= 0; request_line <= 0;
            outstanding_line <= 0; outstanding_epoch <= 0; epoch <= 0;
            completed_request <= 0; display_underflow <= 0;
            for (integer b=0;b<4;b=b+1) tags[b] <= 0;
        end
    end
    reg completed_request;
    reg [15:0] qa [0:3], qb [0:3];
    reg [1:0] bank0_q, bank1_q;
    reg [7:0] wx_q, wy_q;
    reg picture_q, column_q;
    wire [15:0] p00 = qa[bank0_q];
    wire [15:0] p01 = column_q ? qa[bank1_q] : qb[bank0_q];
    wire [15:0] p10 = column_q ? qb[bank0_q] : qa[bank1_q];
    wire [15:0] p11 = qb[bank1_q];
    function automatic [23:0] expand(input [15:0] p);
        expand = {p[15:11],p[15:13],p[10:5],p[10:9],p[4:0],p[4:2]};
    endfunction
    wire [23:0] c00=expand(p00), c01=expand(p01), c10=expand(p10), c11=expand(p11);
    function automatic [7:0] blend(input [7:0] a,b,c,d, input [7:0] fx,fy);
        reg [31:0] total;
        begin
            total = 32'(a)*(128-32'(fx))*(128-32'(fy)) +
                    32'(b)*32'(fx)*(128-32'(fy)) +
                    32'(c)*(128-32'(fx))*32'(fy) + 32'(d)*32'(fx)*32'(fy)+8192;
            blend = 8'(total >> 14);
        end
    endfunction
    wire cache_we = state == COMPLETE && !transaction_write;
    for (genvar gb = 0; gb < 4; gb = gb + 1) begin : slot
        (* ram_style = "block" *) reg [15:0] mem_a [0:319];
        (* ram_style = "block" *) reg [15:0] mem_b [0:319];
        always @(posedge clk)
            if (cache_we && fill_line[1:0] == 2'(gb)) begin
                mem_a[fill_index] <= sram_dataIn; mem_b[fill_index] <= sram_dataIn;
            end
        always @(posedge display_clk) begin
            qa[gb] <= mem_a[9'(minor0)]; qb[gb] <= mem_b[9'(minor1)];
        end
    end
    reg [23:0] pixel_pipe [0:LATENCY-2];
    assign rgb = pixel_pipe[LATENCY-2];
    // diagnostic counts (GB-419)
    reg [15:0] dbg_frames, dbg_lit_l; reg [19:0] dbg_lit;
    always @(posedge display_clk) begin
        if (rgb != 24'd0 && !(&dbg_lit)) dbg_lit <= dbg_lit + 1'b1;
        if (frame_start) begin
            dbg_lit_l <= dbg_lit[19:4]; dbg_lit <= 0;
            if (frame_valid) dbg_frames <= dbg_frames + 1'b1;
        end
        if (display_rst) begin dbg_frames <= 0; dbg_lit_l <= 0; dbg_lit <= 0; end
    end
    assign dbg_b = {dbg_frames, dbg_lit_l};
    always @(posedge display_clk) begin
        bank0_q <= 2'(major);
        bank1_q <= 2'(major == (frame_column ? 319 : 239) ? major : major+1);
        wx_q <= 8'(wx); wy_q <= 8'(wy); column_q <= frame_column;
        picture_q <= in_picture && cache_hit && !frame_start && !below;
        pixel_pipe[0] <= picture_q ?
            {blend(c00[23:16],c01[23:16],c10[23:16],c11[23:16],wx_q,wy_q),
             blend(c00[15:8],c01[15:8],c10[15:8],c11[15:8],wx_q,wy_q),
             blend(c00[7:0],c01[7:0],c10[7:0],c11[7:0],wx_q,wy_q)} : 24'b0;
        for (integer p=1;p<LATENCY-1;p=p+1) pixel_pipe[p] <= pixel_pipe[p-1];
        if (display_rst) begin
            picture_q <= 0; bank0_q <= 0; bank1_q <= 0;
            wx_q <= 0; wy_q <= 0; column_q <= 0;
            for (integer p=0;p<LATENCY-1;p=p+1) pixel_pipe[p] <= 0;
        end
    end
endmodule

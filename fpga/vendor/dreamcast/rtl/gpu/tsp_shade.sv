// Modified for the Game Bub by Florin (florin-byte/gamebub-dreamcast): this file is not the original of pocket-dreamcast 53e71eb. The changes are described in docs/macros-gamebub.md and docs/fixes.md.
// tsp_shade: the back end of the TSP (docs/gpu.md 4.5): bilinear filter of four texels, the texture/shading instruction,
// the offset colour, fog, the alpha test, blending into the tile colour buffer (32 x 32 ARGB8888, two buffers), and the
// write-back's packing of a finished buffer into the frame buffer's pixel format.
//
// One pixel a clock in, its colour written 13 clocks later. Every multiplication has a stage of its own. Products that
// share a factor (the bilinear filter's four channels, fog's three) are made two at a time in one 27 x 10 multiplication
// with nothing around it: P = {d2, 8'b0, d1 + 256} * f. The low 17 bits are (d1 + 256) * f, never negative and under 2^17,
// so the rest is exactly d2 * f. The other operand of each lerp is prepared a stage ahead: A = 256 (a - f) + 128 for
// d1's channel (which takes the 256 f back out), 256 a + 128 for d2's; the result is (A + field) >> 8, one add.
// 20 DSP blocks. Arithmetic (sim/gpu/tb_tsp.cpp's model is the specification):
//   lerp(a, b, f) = a + (((b - a) * f + 128) >> 8)      bilinear: f = 0..255 (in 256ths)
//   blend(a, b, f) = lerp(a, b, f + f[7])               decal alpha, fog: f = 255 gives exactly b
//   mul(x, y)     = (x * (y + y[7])) >> 8               modulate, blend factors: y = 255 is exactly 1
// A pixel in a modifier volume's shadow (in_shd) has its base and offset colours' R, G and B multiplied by shad_f first:
// (c * shad_f) >> 8 (docs/gpu.md 5.7), the products made at stage 2, ahead of the instruction's operands.
// The colour buffer is read at the end of stage 8 and written at the end of stage 13: a pixel in stages 1-5 holds the
// input back (a translucent layer of the same pixel right behind it). HOLD = 0 leaves that check out (in_ready is 1):
// for a producer that never sends a pixel twice within five clocks (gpu_top's sequencer starts a layer on an empty
// TSP); the simulation still reports a pixel that would have been held.
module tsp_shade #(
    parameter bit HOLD = 1'b1
) (
    input  logic        clk,
    input  logic        rst,
    // ---- a pixel to shade
    input  logic        in_valid,
    output logic        in_ready,
    input  logic        in_buf,                 // which colour buffer
    input  logic [9:0]  in_pix,                 // {row, column} in the tile
    input  logic [31:0] in_t00, in_t10, in_t01, in_t11,   // ARGB8888 texels (u, v), (u+1, v), (u, v+1), (u+1, v+1)
    input  logic [7:0]  in_fu, in_fv,           // bilinear fractions (0 for point sampling)
    input  logic [31:0] in_base, in_off,        // base and offset colour, ARGB8888
    input  logic [7:0]  in_fogf,                // fog factor (from the fog table or the offset alpha, upstream)
    input  logic        in_tex,                 // texture on
    input  logic [1:0]  in_inst,                // 0 decal, 1 modulate, 2 decal alpha, 3 modulate alpha
    input  logic        in_ita,                 // ignore the texture's alpha
    input  logic        in_ua,                  // use alpha (else alpha = 255)
    input  logic        in_offs,                // offset colour on
    input  logic        in_fog,                 // fog on
    input  logic        in_fogv,                // its colour: fog_col_vert, else fog_col
    input  logic [2:0]  in_sf, in_df,           // blend factors
    input  logic        in_at,                  // alpha test (punch-through)
    input  logic        in_shd,                 // in a modifier volume's shadow
    input  logic        in_ss, in_ds,           // GB_ACC2: the TSP word's SRC / DST select (the secondary accumulation buffer)
    input  logic        in_fog3,                // GB_FOG3: fog mode 3 (the colour is FOG_COL_RAM, the alpha the table's value in in_fogf; in_fog is 0)
    input  logic        tile_new,               // GB_ACC2: a pulse when the first of a new tile's pixels is about to be sent (the secondary buffer starts at 0)
    input  logic        tile_buf,               //          ... and that tile's colour buffer
    input  logic        in_bump,                // GB_BUMP: a bump-map texel (format 4, decoded as 4444): the texture is white, its alpha the intensity
    input  logic [2:0]  in_tk,                  // GB_TRIL: the weight of a trilinear pass in quarters (4: none); the fog's blend is not weighted
    // ---- global registers
    input  logic [23:0] fog_col,                // FOG_COL_RAM
    input  logic [23:0] fog_col_vert,           // FOG_COL_VERT
    input  logic [7:0]  at_ref,
    input  logic [8:0]  shad_f,                 // the shadow's factor, 0..256 (FPU_SHAD_SCALE's 7:0, 255 made 256)
    // ---- a pixel has left the last stage: its place, and whether it was written (the alpha test)
    output logic        ao_valid,
    output logic [9:0]  ao_pix,
    output logic        ao_pass,
    // ---- write-back: read a finished buffer, one pixel a clock, packed
    input  logic        wb_valid,
    input  logic        wb_buf,
    input  logic [9:0]  wb_pix,
    input  logic [2:0]  wb_mode,                // 0 0555, 1 565, 2 4444, 3 1555, 4 888, 5 0888, 6 8888
    input  logic        wb_dither,
    input  logic [7:0]  wb_athr,                // 1555: alpha threshold
    input  logic        wb_k,                   // 0555 / 0888: the K bit / byte value
    output logic        wo_valid,
    output logic [9:0]  wo_pix,
    output logic [31:0] wo_data,                // packed, in the low 16, 24 or 32 bits
    output logic        idle
);
    localparam int NS = 13;
    function automatic logic [7:0] ch(input logic [31:0] c, input int i); return c[i*8 +: 8]; endfunction
    function automatic logic signed [9:0] s10(input logic [8:0] v); return $signed({1'b0, v}); endfunction
    function automatic logic signed [9:0] dif(input logic [7:0] b, input logic [7:0] a);   // b - a, -255..255
        return $signed({2'b0, b}) - $signed({2'b0, a});
    endfunction
    // a + ((p + 128) >> 8), mod 256: one adder, bits 15:8 of p + 128 + (a << 8) (the 128 and the a do not overlap)
    function automatic logic [7:0] fin(input logic [7:0] a, input logic signed [19:0] p);
        // (p + {a, 1, 7'd0})[15:8]: the carry out of the low byte is p[7] alone (the added low byte is 8'h80), so an 8-bit add with a carry in
        return p[15:8] + a + {7'd0, p[7]};
    endfunction
    function automatic logic [7:0] sat(input logic [8:0] v); return v[8] ? 8'hFF : v[7:0]; endfunction
    // the packed operand of two lerps a1 -> b1, a2 -> b2 (see the header): {b2 - a2, 8'b0, b1 - a1 + 256}
    function automatic logic signed [26:0] pk(input logic [7:0] a1, input logic [7:0] b1, input logic [7:0] a2,
                                              input logic [7:0] b2);
        logic [8:0] lo; logic [9:0] hi;
        lo = {1'b1, b1} - {1'b0, a1};
        hi = {2'b0, b2} - {2'b0, a2};
        return $signed({hi, 8'd0, lo});
    endfunction
    // the other operand: d1's channel (even) 256 (a - f) + 128, d2's (odd) 256 a + 128
    function automatic logic signed [18:0] pa(input logic [7:0] a, input logic [8:0] f, input bit lo);
        return lo ? $signed({($signed({2'b0, a}) - $signed({1'b0, f})), 8'h80}) : $signed({3'b0, a, 8'h80});
    endfunction
    // the result (A + field) >> 8
    function automatic logic [7:0] pr(input logic signed [18:0] A, input logic signed [36:0] p, input bit lo);
        logic signed [20:0] t;
        t = lo ? 21'(A) + $signed({4'd0, p[16:0]}) : 21'(A) + 21'(p >>> 17);
        return t[15:8];
    endfunction

    logic [NS:1] qv;
    logic        qb  [5:1];                 // the pixel of stages 1-5 (the hazard); stages 8 and 13 from delay lines
    logic [9:0]  qp  [5:1];

    logic hit;
    always_comb begin
        hit = 1'b0;
`ifdef GB_ACC2
        for (int s = 1; s <= 5; s++) if (qv[s] && qp[s] == in_pix) hit = 1'b1;                      // (the secondary buffer is one for both tile buffers)
`else
        for (int s = 1; s <= 5; s++) if (qv[s] && qp[s] == in_pix && qb[s] == in_buf) hit = 1'b1;
`endif
    end
    assign in_ready = !(HOLD && hit);
    wire take = in_valid && in_ready;
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst && !HOLD && in_valid && hit) $error("tsp_shade: a pixel that needed holding back (HOLD = 0)");
`endif

    // control carried as far as it is needed, in delay lines (block RAM): the value of input field X at stage k is X_k
    logic [7:0]  base4a, base6a;                // alpha; R, G and B come scaled from stage 2 (s4_b, b6, o6)
    logic [23:0] b6, o6;
    logic [1:0]  inst4, inst6;
    logic        tex6, offs6;
    logic [7:0]  fogf6, fogf7;
    logic        fogv6, fogv7;
    logic        fog8, fog9;
    logic [2:0]  sf8, df8, sf9, df9, sf10, df10;
    logic        at8, at9, at10;
    logic [9:0]  pix8, pix13;
    logic        buf8, buf13;
    // UseAlpha = 0 (as on the chip): the vertex (base) alpha is taken as 255. The texture's alpha is not touched: it still gives the
    // pixel's alpha for the decal and modulate instructions (a font atlas with transparent texels, IgnoreTexA = 0), and it is the factor
    // of modulate alpha. (The alpha used to be forced to 255 at the end, which made every texel of such a texture opaque.)
    wire  [7:0]  in_base_a = in_ua ? in_base[31:24] : 8'hFF;
    gpu_delay #(.W(10), .N(4))  u_d4  (.clk, .d({in_base_a, in_inst}), .q({base4a, inst4}));
    gpu_delay #(.W(21), .N(6))  u_d6  (.clk, .d({in_base_a, in_tex, in_inst, in_offs, in_fogf, in_fogv}),
                                       .q({base6a, tex6, inst6, offs6, fogf6, fogv6}));
    gpu_delay #(.W(19), .N(8))  u_d8  (.clk, .d({in_fog, in_sf, in_df, in_at, in_pix, in_buf}),
                                       .q({fog8, sf8, df8, at8, pix8, buf8}));
    gpu_delay #(.W(11), .N(13)) u_d13 (.clk, .d({in_pix, in_buf}), .q({pix13, buf13}));
    // GB_ACC2 (the secondary accumulation buffer, TSP word bits 25 and 24): the source of the blend is the secondary buffer's pixel instead of the shaded
    // colour (SRC select), the destination read and written is the secondary buffer instead of the tile's (DST select). One buffer for both of the tile
    // buffers; it is not written back. It reads as 0 until it is written in the tile: the word carries
    // the tile's number (20 bits).
    // GB_FOG3 (fog mode 3, "look-up table mode 2"): the pixel's colour is FOG_COL_RAM and its alpha the fog table's value.
    logic        ss8, ds8, f38, ss9, ds9, f39, ss10, ds10, ds11, ds12, ds13;
    logic [7:0]  fogf8, fogf9;
    logic [2:0]  tk8;
    gpu_delay #(.W(6), .N(8)) u_d8x (.clk, .d({in_ss, in_ds, in_fog3, in_tk}), .q({ss8, ds8, f38, tk8}));
    function automatic logic [7:0] trw(input logic [7:0] x, input logic [2:0] k);
        case (k)
            3'd0: return 8'd0;
            3'd1: return {2'b0, x[7:2]};
            3'd2: return {1'b0, x[7:1]};
            3'd3: return 8'(({2'b0, x, 1'b0} + {3'b0, x}) >> 2);
            default: return x;
        endcase
    endfunction
    always_ff @(posedge clk) begin
        ss9 <= ss8; ds9 <= ds8; f39 <= f38; ss10 <= ss9; ds10 <= ds9; ds11 <= ds10; ds12 <= ds11; ds13 <= ds12;
        fogf8 <= fogf7; fogf9 <= fogf8;
    end
`ifdef GB_ACC2
    wire         acc_ss = ss10, acc_ds = ds10, acc_wr = ds13;
`else
    wire         acc_ss = 1'b0, acc_ds = 1'b0, acc_wr = 1'b0;
`endif
`ifdef GB_FOG3
    wire         fog3_9 = f39;
`else
    wire         fog3_9 = 1'b0;
`endif
    always_ff @(posedge clk) begin
        fog9 <= fog8; sf9 <= sf8; df9 <= df8; at9 <= at8; fogf7 <= fogf6; fogv7 <= fogv6;
        sf10 <= sf9; df10 <= df9; at10 <= at9;
    end
    wire [23:0] fogc7 = fogv7 ? fog_col_vert : fog_col;

    // datapath registers
    logic [23:0]         s1_bc, s1_oc, s2_b, s2_o, s3_b, s4_b;     // base and offset R, G, B; from stage 2 on, scaled
    logic [8:0]          s1_sf;
    gpu_delay #(.W(48), .N(4))  u_s6  (.clk, .d({s2_b, s2_o}), .q({b6, o6}));
    logic [7:0]          s1_a [8];          // left texels by channel (0-3 top row, 4-7 bottom row)
    logic signed [26:0]  s1_x [4];          // packed: (ch 0, 1), (ch 2, 3) of the top row, then of the bottom row
    logic [7:0]          s1_fu, s1_fv;
    logic signed [36:0]  s2_p [4];
    logic signed [18:0]  s2_A [8];
    logic [7:0]          s2_fv;
    logic [7:0]          s3_top [4];
    logic signed [26:0]  s3_x [2];
    logic [7:0]          s3_fv;
    logic signed [36:0]  s4_p [2];
    logic signed [18:0]  s4_A [4];
    logic signed [9:0]   s5_x [4], s5_y [4];      // shading operands
    logic [7:0]          s5_tex [4];
    logic signed [19:0]  s6_p [4];
    logic [7:0]          s6_tex [4];
    logic [8:0]          s7_cs [3];         // R, G, B with the offset added, not yet saturated (the saturation is stage 8's: DSP -> lerp add -> add -> sat was a worst path)
    logic [7:0]          s7_a;
    logic [7:0]          s7_col [4];
    always_comb begin for (int i = 0; i < 3; i++) s7_col[i] = sat(s7_cs[i]); s7_col[3] = s7_a; end
    logic signed [26:0]  s8_x [2];
    logic [8:0]          s8_f;
    logic [7:0]          s8_col [4];
    logic signed [36:0]  s9_p [2];
    logic signed [18:0]  s9_A [3];
    logic [7:0]          s9_col [4];
    logic [7:0]          s10_src [4];
    logic signed [9:0]   s11_s [4], s11_fs [4], s11_d [4], s11_fd [4];
    logic                s11_pass;
    logic signed [19:0]  s12_ps [4], s12_pd [4];
    logic                s12_pass, s13_pass;
    logic [31:0]         s13_out;

    // ---- colour buffers: read at the end of stage 8 (registered with stage 10), written at the end of stage 13's
    // both buffers' words go through a register with nothing in front of it (the RAM's own output register); the
    // shading and the write-back pick theirs behind it
    logic [31:0] cq [2], cq_r [2];
    logic        buf8_r, buf8_rr;            // the buffer of the word read at the end of stage 8
    always_ff @(posedge clk) begin buf8_r <= buf8; buf8_rr <= buf8_r; cq_r <= cq; end
    logic        wb_buf_r, wb_buf_rr;
`ifdef GB_ACC2
    logic [51:0] sq, sq_r;
    // the tile's number, one for each of the two colour buffers: the pulse comes while the pixels of the tile before are still on their way here, and
    // those carry their buffer (20 bits: a pixel left alone for a million tiles would be taken as this tile's)
    logic [19:0] acc_tile, acc_tag [2];
    always_ff @(posedge clk) begin
        sq_r <= sq;
        if (rst) begin acc_tile <= '0; acc_tag[0] <= '0; acc_tag[1] <= '0; end
        else if (tile_new) begin acc_tile <= acc_tile + 20'd1; acc_tag[tile_buf] <= acc_tile + 20'd1; end
    end
    gpu_sdpram #(.W(52), .D(1024)) u_c2 (.clk, .we(qv[NS] && s13_pass && acc_wr), .wa(pix13), .wd({acc_tag[buf13], s13_out}), .ra(pix8), .q(sq));
    wire  [31:0] s10_sec = sq_r[51:32] == acc_tag[buf8_rr] ? sq_r[31:0] : 32'd0;
`else
    wire  [31:0] s10_sec = 32'd0;
`endif
    wire  [31:0] s10_dst = acc_ds ? s10_sec : cq_r[buf8_rr];
    wire  [31:0] wb_c2   = cq_r[wb_buf_rr];
    genvar b;
    generate for (b = 0; b < 2; b++) begin : cbuf
        wire wr_here = qv[NS] && s13_pass && buf13 == b && !acc_wr;
        wire rd_wb   = wb_valid && wb_buf == b;
        gpu_sdpram #(.W(32), .D(1024)) u_c (.clk, .we(wr_here), .wa(pix13), .wd(s13_out),
                                            .ra(rd_wb ? wb_pix : pix8), .q(cq[b]));
    end endgenerate

    // ---- (GB-425, GB_BUMP) bump mapping (texture format 4: Mat Hoffman's Pro BMX), as an emulator's shader has it: the texel holds two angles,
    // S (0 .. 90 degrees, the high byte) and R (0 .. 360, the low byte); the offset colour holds K1 (alpha), K2 (red), K3 (green) and the
    // light's angle Q (blue). The texture is white with alpha = clamp(K1 + K2 sin S + K3 cos S cos(R - Q)). The intensity is made beside the
    // filter's stages 1-4 from the nearest of the four texels (the angles are not filtered); the offset colour is not added (tsp_front).
    logic [4:1]  bm_v;
    logic [7:0]  bm_i4;
`ifdef GB_BUMP
    localparam logic [7:0] BM_SIN [256] = '{8'd0, 8'd2, 8'd3, 8'd5, 8'd6, 8'd8, 8'd9, 8'd11, 8'd13, 8'd14, 8'd16, 8'd17, 8'd19, 8'd20, 8'd22, 8'd24, 8'd25, 8'd27, 8'd28, 8'd30, 8'd31, 8'd33, 8'd34, 8'd36, 8'd38, 8'd39, 8'd41, 8'd42, 8'd44, 8'd45, 8'd47, 8'd48, 8'd50, 8'd51, 8'd53, 8'd55, 8'd56, 8'd58, 8'd59, 8'd61, 8'd62, 8'd64, 8'd65, 8'd67, 8'd68, 8'd70, 8'd71, 8'd73, 8'd74, 8'd76, 8'd77, 8'd79, 8'd80, 8'd82, 8'd83, 8'd85, 8'd86, 8'd88, 8'd89, 8'd91, 8'd92, 8'd94, 8'd95, 8'd96, 8'd98, 8'd99, 8'd101, 8'd102, 8'd104, 8'd105, 8'd107, 8'd108, 8'd109, 8'd111, 8'd112, 8'd114, 8'd115, 8'd116, 8'd118, 8'd119, 8'd121, 8'd122, 8'd123, 8'd125, 8'd126, 8'd127, 8'd129, 8'd130, 8'd132, 8'd133, 8'd134, 8'd136, 8'd137, 8'd138, 8'd140, 8'd141, 8'd142, 8'd143, 8'd145, 8'd146, 8'd147, 8'd149, 8'd150, 8'd151, 8'd152, 8'd154, 8'd155, 8'd156, 8'd157, 8'd159, 8'd160, 8'd161, 8'd162, 8'd164, 8'd165, 8'd166, 8'd167, 8'd168, 8'd169, 8'd171, 8'd172, 8'd173, 8'd174, 8'd175, 8'd176, 8'd178, 8'd179, 8'd180, 8'd181, 8'd182, 8'd183, 8'd184, 8'd185, 8'd186, 8'd187, 8'd188, 8'd190, 8'd191, 8'd192, 8'd193, 8'd194, 8'd195, 8'd196, 8'd197, 8'd198, 8'd199, 8'd200, 8'd201, 8'd202, 8'd203, 8'd203, 8'd204, 8'd205, 8'd206, 8'd207, 8'd208, 8'd209, 8'd210, 8'd211, 8'd212, 8'd213, 8'd213, 8'd214, 8'd215, 8'd216, 8'd217, 8'd218, 8'd218, 8'd219, 8'd220, 8'd221, 8'd222, 8'd222, 8'd223, 8'd224, 8'd225, 8'd225, 8'd226, 8'd227, 8'd228, 8'd228, 8'd229, 8'd230, 8'd230, 8'd231, 8'd232, 8'd232, 8'd233, 8'd234, 8'd234, 8'd235, 8'd235, 8'd236, 8'd237, 8'd237, 8'd238, 8'd238, 8'd239, 8'd239, 8'd240, 8'd241, 8'd241, 8'd242, 8'd242, 8'd243, 8'd243, 8'd243, 8'd244, 8'd244, 8'd245, 8'd245, 8'd246, 8'd246, 8'd247, 8'd247, 8'd247, 8'd248, 8'd248, 8'd248, 8'd249, 8'd249, 8'd249, 8'd250, 8'd250, 8'd250, 8'd251, 8'd251, 8'd251, 8'd251, 8'd252, 8'd252, 8'd252, 8'd252, 8'd253, 8'd253, 8'd253, 8'd253, 8'd253, 8'd254, 8'd254, 8'd254, 8'd254, 8'd254, 8'd254, 8'd254, 8'd255, 8'd255, 8'd255, 8'd255, 8'd255, 8'd255, 8'd255, 8'd255, 8'd255, 8'd255, 8'd255};
    localparam logic signed [8:0] BM_COS [256] = '{9'sd255, 9'sd255, 9'sd255, 9'sd254, 9'sd254, 9'sd253, 9'sd252, 9'sd251, 9'sd250, 9'sd249, 9'sd247, 9'sd246, 9'sd244, 9'sd242, 9'sd240, 9'sd238, 9'sd236, 9'sd233, 9'sd231, 9'sd228, 9'sd225, 9'sd222, 9'sd219, 9'sd215, 9'sd212, 9'sd208, 9'sd205, 9'sd201, 9'sd197, 9'sd193, 9'sd189, 9'sd185, 9'sd180, 9'sd176, 9'sd171, 9'sd167, 9'sd162, 9'sd157, 9'sd152, 9'sd147, 9'sd142, 9'sd136, 9'sd131, 9'sd126, 9'sd120, 9'sd115, 9'sd109, 9'sd103, 9'sd98, 9'sd92, 9'sd86, 9'sd80, 9'sd74, 9'sd68, 9'sd62, 9'sd56, 9'sd50, 9'sd44, 9'sd37, 9'sd31, 9'sd25, 9'sd19, 9'sd13, 9'sd6, 9'sd0, -9'sd6, -9'sd13, -9'sd19, -9'sd25, -9'sd31, -9'sd37, -9'sd44, -9'sd50, -9'sd56, -9'sd62, -9'sd68, -9'sd74, -9'sd80, -9'sd86, -9'sd92, -9'sd98, -9'sd103, -9'sd109, -9'sd115, -9'sd120, -9'sd126, -9'sd131, -9'sd136, -9'sd142, -9'sd147, -9'sd152, -9'sd157, -9'sd162, -9'sd167, -9'sd171, -9'sd176, -9'sd180, -9'sd185, -9'sd189, -9'sd193, -9'sd197, -9'sd201, -9'sd205, -9'sd208, -9'sd212, -9'sd215, -9'sd219, -9'sd222, -9'sd225, -9'sd228, -9'sd231, -9'sd233, -9'sd236, -9'sd238, -9'sd240, -9'sd242, -9'sd244, -9'sd246, -9'sd247, -9'sd249, -9'sd250, -9'sd251, -9'sd252, -9'sd253, -9'sd254, -9'sd254, -9'sd255, -9'sd255, -9'sd255, -9'sd255, -9'sd255, -9'sd254, -9'sd254, -9'sd253, -9'sd252, -9'sd251, -9'sd250, -9'sd249, -9'sd247, -9'sd246, -9'sd244, -9'sd242, -9'sd240, -9'sd238, -9'sd236, -9'sd233, -9'sd231, -9'sd228, -9'sd225, -9'sd222, -9'sd219, -9'sd215, -9'sd212, -9'sd208, -9'sd205, -9'sd201, -9'sd197, -9'sd193, -9'sd189, -9'sd185, -9'sd180, -9'sd176, -9'sd171, -9'sd167, -9'sd162, -9'sd157, -9'sd152, -9'sd147, -9'sd142, -9'sd136, -9'sd131, -9'sd126, -9'sd120, -9'sd115, -9'sd109, -9'sd103, -9'sd98, -9'sd92, -9'sd86, -9'sd80, -9'sd74, -9'sd68, -9'sd62, -9'sd56, -9'sd50, -9'sd44, -9'sd37, -9'sd31, -9'sd25, -9'sd19, -9'sd13, -9'sd6, 9'sd0, 9'sd6, 9'sd13, 9'sd19, 9'sd25, 9'sd31, 9'sd37, 9'sd44, 9'sd50, 9'sd56, 9'sd62, 9'sd68, 9'sd74, 9'sd80, 9'sd86, 9'sd92, 9'sd98, 9'sd103, 9'sd109, 9'sd115, 9'sd120, 9'sd126, 9'sd131, 9'sd136, 9'sd142, 9'sd147, 9'sd152, 9'sd157, 9'sd162, 9'sd167, 9'sd171, 9'sd176, 9'sd180, 9'sd185, 9'sd189, 9'sd193, 9'sd197, 9'sd201, 9'sd205, 9'sd208, 9'sd212, 9'sd215, 9'sd219, 9'sd222, 9'sd225, 9'sd228, 9'sd231, 9'sd233, 9'sd236, 9'sd238, 9'sd240, 9'sd242, 9'sd244, 9'sd246, 9'sd247, 9'sd249, 9'sd250, 9'sd251, 9'sd252, 9'sd253, 9'sd254, 9'sd254, 9'sd255, 9'sd255};
    // (the tables in logic, not in a block RAM: a RAM's output straight into the products is a long way)
    (* rom_style = "distributed" *) logic [7:0] bm_sin_m [256];
    (* rom_style = "distributed" *) logic signed [8:0] bm_cos_m [256];
    initial for (int i = 0; i < 256; i++) begin bm_sin_m[i] = BM_SIN[i]; bm_cos_m[i] = BM_COS[i]; end
    logic [7:0]  bm_sin1, bm_cos1, bm_k1 [1:3], bm_k2, bm_k3 [1:2];
    logic signed [8:0]  bm_cr1;
    logic [15:0] bm_p1;
    logic signed [17:0] bm_c2, bm_p2;
    logic [8:0]  bm_s3;
    always_ff @(posedge clk) begin
        logic [31:0] tn; logic [7:0] bs_, br_; logic signed [10:0] sum;
        bm_v <= {bm_v[3:1], in_bump};
        tn = in_fv[7] ? (in_fu[7] ? in_t11 : in_t01) : (in_fu[7] ? in_t10 : in_t00);
        bs_ = {tn[31:28], tn[23:20]}; br_ = {tn[15:12], tn[7:4]};
        bm_sin1 <= bm_sin_m[bs_]; bm_cos1 <= bm_sin_m[~bs_]; bm_cr1 <= bm_cos_m[8'(br_ - in_off[7:0])];   // (the full turn is taken as 256 steps)
        bm_k1[1] <= in_off[31:24]; bm_k2 <= in_off[23:16]; bm_k3[1] <= in_off[15:8];
        bm_p1 <= bm_k2 * bm_sin1; bm_c2 <= $signed({1'b0, bm_cos1}) * bm_cr1; bm_k1[2] <= bm_k1[1]; bm_k3[2] <= bm_k3[1];
        bm_p2 <= $signed({1'b0, bm_k3[2]}) * $signed(bm_c2[16:8]); bm_s3 <= {1'b0, bm_k1[2]} + {1'b0, bm_p1[15:8]};
        sum = $signed({2'b0, bm_s3}) + $signed(bm_p2[17:8]);
        bm_i4 <= sum < 0 ? 8'd0 : sum > 255 ? 8'hFF : 8'(sum);
    end
`else
    assign bm_v = '0; assign bm_i4 = '0;
`endif

    always_ff @(posedge clk) begin
        logic [7:0] tb [4], bb [4];             // the filtered rows, for the differences along v
        if (rst) qv <= '0;
        else qv <= {qv[NS-1:1], take};
        qb[1] <= in_buf; qp[1] <= in_pix;
        for (int s = 2; s <= 5; s++) begin qb[s] <= qb[s-1]; qp[s] <= qp[s-1]; end

        // 1: the differences along u
        for (int i = 0; i < 4; i++) begin
            logic [7:0] a00, a10, a01, a11;
            a00 = (i == 3 && in_ita) ? 8'hFF : ch(in_t00, i); a10 = (i == 3 && in_ita) ? 8'hFF : ch(in_t10, i);
            a01 = (i == 3 && in_ita) ? 8'hFF : ch(in_t01, i); a11 = (i == 3 && in_ita) ? 8'hFF : ch(in_t11, i);
            s1_a[i] <= a00; s1_a[i+4] <= a01;
        end
        for (int j = 0; j < 2; j++) begin
            logic [7:0] a0, b0, a1, b1, c0, d0, c1, d1;
            a0 = (2*j == 3 && in_ita) ? 8'hFF : ch(in_t00, 2*j);   b0 = ch(in_t10, 2*j);
            a1 = (2*j+1 == 3 && in_ita) ? 8'hFF : ch(in_t00, 2*j+1); b1 = (2*j+1 == 3 && in_ita) ? 8'hFF : ch(in_t10, 2*j+1);
            c0 = ch(in_t01, 2*j); d0 = ch(in_t11, 2*j);
            c1 = (2*j+1 == 3 && in_ita) ? 8'hFF : ch(in_t01, 2*j+1); d1 = (2*j+1 == 3 && in_ita) ? 8'hFF : ch(in_t11, 2*j+1);
            s1_x[j] <= pk(a0, b0, a1, b1);
            s1_x[j+2] <= pk(c0, d0, c1, d1);
        end
        s1_fu <= in_fu; s1_fv <= in_fv;
        s1_bc <= in_base[23:0]; s1_oc <= in_off[23:0]; s1_sf <= in_shd ? shad_f : 9'd256;
        // 2: products along u; the shadow's
        for (int i = 0; i < 3; i++) begin
            logic [32:0] pp;                    // base and offset in one multiplication (a product is below 2^16)
            pp = {s1_bc[i*8 +: 8], 8'b0, s1_oc[i*8 +: 8]} * s1_sf;
            s2_b[i*8 +: 8] <= pp[31:24]; s2_o[i*8 +: 8] <= pp[15:8];
        end
        s3_b <= s2_b; s4_b <= s3_b;
        for (int j = 0; j < 4; j++) s2_p[j] <= s1_x[j] * s10({1'b0, s1_fu});
        for (int i = 0; i < 8; i++) s2_A[i] <= pa(s1_a[i], {1'b0, s1_fu}, !i[0]);
        s2_fv <= s1_fv;
        // 3: the rows; the differences along v
        for (int i = 0; i < 4; i++) begin
            logic [7:0] top, bot;
            top = pr(s2_A[i],   s2_p[i/2],     !i[0]);
            bot = pr(s2_A[i+4], s2_p[i/2 + 2], !i[0]);
            s3_top[i] <= top; tb[i] = top; bb[i] = bot;
        end
        for (int j = 0; j < 2; j++) s3_x[j] <= pk(tb[2*j], bb[2*j], tb[2*j+1], bb[2*j+1]);
        s3_fv <= s2_fv;
        // 4: products along v
        for (int j = 0; j < 2; j++) s4_p[j] <= s3_x[j] * s10({1'b0, s3_fv});
        for (int i = 0; i < 4; i++) s4_A[i] <= pa(s3_top[i], {1'b0, s3_fv}, !i[0]);
        // 5: the texel; the shading instruction's operands
        begin
            logic [7:0] tex [4], ta, bs;
            for (int i = 0; i < 4; i++) tex[i] = pr(s4_A[i], s4_p[i/2], !i[0]);
            if (bm_v[4]) begin tex[0] = 8'hFF; tex[1] = 8'hFF; tex[2] = 8'hFF; tex[3] = bm_i4; end
            ta = tex[3];
            for (int i = 0; i < 3; i++) begin
                bs = s4_b[i*8 +: 8];
                if (inst4 == 2'd2) begin s5_x[i] <= dif(tex[i], bs); s5_y[i] <= s10({1'b0, ta} + ta[7]); end
                else begin s5_x[i] <= s10({1'b0, tex[i]}); s5_y[i] <= s10({1'b0, bs} + bs[7]); end
            end
            s5_x[3] <= s10({1'b0, ta}); s5_y[3] <= s10({1'b0, base4a} + base4a[7]);
            for (int i = 0; i < 4; i++) s5_tex[i] <= tex[i];
        end
        // 6: products of the instruction
        for (int i = 0; i < 4; i++) begin s6_p[i] <= s5_x[i] * s5_y[i]; s6_tex[i] <= s5_tex[i]; end
        // 7: the instruction's colour, the offset colour, alpha
        begin
            logic [7:0] c [4];
            for (int i = 0; i < 3; i++) begin
                logic [7:0] bs; bs = b6[i*8 +: 8];
                if (!tex6) c[i] = bs;
                else case (inst6)
                    2'd0: c[i] = s6_tex[i];
                    2'd2: c[i] = fin(bs, s6_p[i]);
                    default: c[i] = s6_p[i][15:8];
                endcase
                s7_cs[i] <= {1'b0, c[i]} + (offs6 ? {1'b0, o6[i*8 +: 8]} : 9'd0);
            end
            if (!tex6 || inst6 == 2'd2) s7_a <= base6a;
            else if (inst6 == 2'd3) s7_a <= s6_p[3][15:8];
            else s7_a <= s6_tex[3];
        end
        // 8: fog operands (the factor f + f[7])
        s8_x[0] <= pk(s7_col[0], fogc7[7:0], s7_col[1], fogc7[15:8]);
        s8_x[1] <= pk(s7_col[2], fogc7[23:16], 8'd0, 8'd0);
        s8_f <= {1'b0, fogf7} + fogf7[7];
        s8_col <= s7_col;
        // 9: fog products
        for (int j = 0; j < 2; j++) s9_p[j] <= s8_x[j] * s10(s8_f);
        for (int i = 0; i < 3; i++) s9_A[i] <= pa(s8_col[i], s8_f, i != 1);
        for (int i = 0; i < 4; i++) s9_col[i] <= trw(s8_col[i], tk8);
        // 10: the source colour; the destination arrives
        s10_src[0] <= fog3_9 ? fog_col[7:0]   : fog9 ? pr(s9_A[0], s9_p[0], 1'b1) : s9_col[0];
        s10_src[1] <= fog3_9 ? fog_col[15:8]  : fog9 ? pr(s9_A[1], s9_p[0], 1'b0) : s9_col[1];
        s10_src[2] <= fog3_9 ? fog_col[23:16] : fog9 ? pr(s9_A[2], s9_p[1], 1'b1) : s9_col[2];
        s10_src[3] <= fog3_9 ? fogf9 : s9_col[3];
        // 11: the blend factors
        begin
            logic [7:0] sa, da; sa = acc_ss ? s10_sec[31:24] : s10_src[3]; da = s10_dst[31:24];
            for (int i = 0; i < 4; i++) begin
                logic [7:0] s, d, fs, fd;
                s = acc_ss ? ch(s10_sec, i) : s10_src[i]; d = ch(s10_dst, i);
                // factors 0..7: 0, 1, d (the destination / source colour), 1 - that, alpha of the source, 1 - that, alpha of the destination, 1 - that
                // = a pick of {0, other colour, sa, da} inverted when the code's bit 0 is set
                case (sf10[2:1])
                    2'd0: fs = 8'd0;   2'd1: fs = d;   2'd2: fs = sa;   default: fs = da;
                endcase
                fs = fs ^ {8{sf10[0]}};
                case (df10[2:1])
                    2'd0: fd = 8'd0;   2'd1: fd = s;   2'd2: fd = sa;   default: fd = da;
                endcase
                fd = fd ^ {8{df10[0]}};
                s11_s[i] <= s10({1'b0, s}); s11_fs[i] <= s10({1'b0, fs} + fs[7]);
                s11_d[i] <= s10({1'b0, d}); s11_fd[i] <= s10({1'b0, fd} + fd[7]);
            end
            s11_pass <= !at10 || s10_src[3] >= at_ref;
        end
        // 12: blend products
        for (int i = 0; i < 4; i++) begin s12_ps[i] <= s11_s[i] * s11_fs[i]; s12_pd[i] <= s11_d[i] * s11_fd[i]; end
        s12_pass <= s11_pass;
        // 13: the sum, saturated; written at the end of the next cycle
        for (int i = 0; i < 4; i++) s13_out[i*8 +: 8] <= sat({1'b0, s12_ps[i][15:8]} + {1'b0, s12_pd[i][15:8]});
        s13_pass <= s12_pass;
        ao_valid <= qv[NS] && !rst; ao_pix <= pix13; ao_pass <= s13_pass;
    end

    // ---- write-back: packing (the packed word three clocks after the read)
    logic        wb_v1;
    logic [9:0]  wb_p1;
    logic [2:0]  wb_m1;
    logic        wb_d1, wb_k1;
    logic [7:0]  wb_t1;
    always_ff @(posedge clk) begin
        wb_v1 <= wb_valid && !rst; wb_p1 <= wb_pix; wb_m1 <= wb_mode; wb_d1 <= wb_dither; wb_k1 <= wb_k; wb_t1 <= wb_athr;
        wb_buf_r <= wb_buf; wb_buf_rr <= wb_buf_r;
    end
    // 4 x 4 ordered dither, added before truncation to 5, 6 or 4 bits (in sixteenths of the 4-bit LSB)
    function automatic logic [3:0] bayer(input logic [1:0] x, input logic [1:0] y);
        case ({y, x})
            4'd0: return 4'd0;   4'd1: return 4'd8;   4'd2: return 4'd2;   4'd3: return 4'd10;
            4'd4: return 4'd12;  4'd5: return 4'd4;   4'd6: return 4'd14;  4'd7: return 4'd6;
            4'd8: return 4'd3;   4'd9: return 4'd11;  4'd10: return 4'd1;  4'd11: return 4'd9;
            4'd12: return 4'd15; 4'd13: return 4'd7;  4'd14: return 4'd13; default: return 4'd5;
        endcase
    endfunction
    function automatic logic [7:0] dith(input logic [7:0] v, input logic [3:0] d, input int bits);
        logic [8:0] t;
        t = {1'b0, v} + ({5'd0, d} >> (bits - 4));     // 5 bits: d/2 (0..7), 6 bits: d/4, 4 bits: d
        return t[8] ? 8'hFF : t[7:0];
    endfunction
    // the buffer's word is registered first (the RAM's output is not on the packing's path)
    logic        wb_v2, wb_d2, wb_k2;
    logic [9:0]  wb_p2;
    logic [2:0]  wb_m2;
    logic [7:0]  wb_t2;
    always_ff @(posedge clk) begin
        wb_v2 <= wb_v1; wb_p2 <= wb_p1; wb_m2 <= wb_m1; wb_d2 <= wb_d1; wb_k2 <= wb_k1; wb_t2 <= wb_t1;
    end
    always_ff @(posedge clk) begin
        logic [31:0] c; logic [7:0] r, g, bl, a, r5, g5, b5, g6, a4, r4, g4, b4; logic [3:0] d;
        c = wb_c2; a = c[31:24]; r = c[23:16]; g = c[15:8]; bl = c[7:0];
        d = wb_d2 ? bayer(wb_p2[1:0], wb_p2[6:5]) : 4'd0;
        r5 = dith(r, d, 5); g5 = dith(g, d, 5); b5 = dith(bl, d, 5); g6 = dith(g, d, 6);
        a4 = dith(a, d, 4); r4 = dith(r, d, 4); g4 = dith(g, d, 4); b4 = dith(bl, d, 4);
        wo_valid <= wb_v2; wo_pix <= wb_p2;
        case (wb_m2)
            3'd0: wo_data <= {16'd0, wb_k2, r5[7:3], g5[7:3], b5[7:3]};
            3'd1: wo_data <= {16'd0, r5[7:3], g6[7:2], b5[7:3]};
            3'd2: wo_data <= {16'd0, a4[7:4], r4[7:4], g4[7:4], b4[7:4]};
            3'd3: wo_data <= {16'd0, a >= wb_t2, r5[7:3], g5[7:3], b5[7:3]};
            3'd4: wo_data <= {8'd0, r, g, bl};
            3'd5: wo_data <= {{8{wb_k2}}, r, g, bl};
            default: wo_data <= c;
        endcase
    end

    assign idle = qv == '0;
endmodule

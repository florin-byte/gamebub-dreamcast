// dc_gb_fb.sv (stub) : the frame writer's ports with a black picture and the SRAM idle, for builds before the real one
// (vendor/dreamcast/gb/dc_gb_fb.sv, GB-419b) exists: DcFb takes this file only when that one is missing.
`default_nettype none
module dc_gb_fb #(parameter int LATENCY = 4) (
    input  wire        clk, clk_sys, clk_disp, rst_disp,
    input  wire        vid_ce, vid_hs, vid_vs, vid_de,
    input  wire [23:0] vid_rgb,
    input  wire        vid_field, vid_il, running,
    input  wire [9:0]  x, y, screen_w, screen_h,
    input  wire        column_major, frame_start,
    output wire [23:0] rgb,
    output reg         vblank_sys,
    output wire [17:0] sram_a,
    output wire [15:0] sram_dq_out,
    output wire        sram_dq_dir,
    input  wire [15:0] sram_dq_in,
    output wire [1:0]  sram_mask_n,
    output wire        sram_ce_n, sram_oe_n, sram_we_n
);
    reg [2:0] vs_q;
    reg vs_c;
    always @(posedge clk) vs_c <= vid_vs;
    always @(posedge clk_sys) begin vs_q <= {vs_q[1:0], vs_c}; vblank_sys <= vs_q[2]; end
    assign rgb = 24'd0;
    assign sram_a = '0; assign sram_dq_out = '0; assign sram_dq_dir = 1'b0; assign sram_mask_n = 2'b11;
    assign sram_ce_n = 1'b1; assign sram_oe_n = 1'b1; assign sram_we_n = 1'b1;
endmodule
`default_nettype wire

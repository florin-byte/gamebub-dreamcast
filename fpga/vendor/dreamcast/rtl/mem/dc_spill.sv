// Written for the Game Bub port by Florin (florin-byte/gamebub-dreamcast); not part of pocket-dreamcast. Apache-2.0, see LICENSE.
// dc_spill (GB-419): the tile accelerator's overflow pool on a board whose video memory is the console's 8 MiB and nothing more.
// TA_SPILL writes the records that do not fit the game's pool to video-memory addresses with bit 23 set (0x800000 +). The SDRAM's video
// lane has 23 address bits: those records landed on the game's own video memory (0x000000 + and 0x400000 +). This module sits between
// dc_vram_arb and the memory's video port and sends every request with address bit 23 set to the aux space instead (a master of dc_bmux),
// beat by beat: 512 KiB at AUX_B, free between the disc ring and the flash image. Everything else passes through untouched.
//   reads   one at a time (the arbiter has one in flight): a single beat, 4 beats or (long, address bit 3) 12 beats from the 32-byte
//           block's start, as the video lane answers them; each beat is a single read of the aux space
//   writes  every beat has its own address: one beat is held until the aux space has taken it
`default_nettype none
module dc_spill #(parameter logic [23:3] AUX_B = 21'h150000) (             // aux 0xA80000 (bank 3, 0x680000 .. 0x6fffff)
    input  wire         clk,
    input  wire         rst,
    // the arbiter's side
    input  wire         v_rd_req,
    input  wire  [23:3] v_rd_addr,
    input  wire         v_rd_burst,
    input  wire         v_rd_long,
    output wire         v_rd_ready,
    output wire         v_rd_valid,
    output wire  [63:0] v_rd_data,
    output wire         v_rd_last,
    input  wire         v_wr_req,
    input  wire  [23:3] v_wr_addr,
    input  wire  [63:0] v_wr_data,
    input  wire  [7:0]  v_wr_be,
    output wire         v_wr_ready,
    // the memory's video port (the requests themselves go straight to it: only these are gated)
    output wire         u_rd_req,
    input  wire         u_rd_ready,
    input  wire         u_rd_valid,
    input  wire  [63:0] u_rd_data,
    input  wire         u_rd_last,
    output wire         u_wr_req,
    input  wire         u_wr_ready,
    // a master of dc_bmux, the aux space
    output logic        m_rd_req,
    output logic [23:3] m_rd_addr,
    input  wire         m_rd_ready,
    input  wire         m_rd_valid,
    input  wire  [63:0] m_rd_data,
    output logic        m_wr_req,
    output logic [23:3] m_wr_addr,
    output logic [63:0] m_wr_data,
    output logic [7:0]  m_wr_be,
    input  wire         m_wr_ready,
    output logic [15:0] cnt                     // records sent here (16-beat writes' first beats), for the diagnostic log
);
    wire rs = v_rd_addr[23], ws = v_wr_addr[23];
    // ---- reads
    logic        r_busy, r_wait, o_v, o_last;
    logic [3:0]  r_left;
    logic [63:0] o_d;
    assign u_rd_req   = v_rd_req && !rs;
    assign v_rd_ready = rs ? !r_busy : u_rd_ready;
    assign v_rd_valid = u_rd_valid || o_v;
    assign v_rd_data  = o_v ? o_d : u_rd_data;
    assign v_rd_last  = o_v ? o_last : u_rd_last;
    always_ff @(posedge clk) begin
        o_v <= 1'b0;
        if (v_rd_req && rs && !r_busy) begin
            r_busy <= 1'b1; m_rd_req <= 1'b1;
            m_rd_addr <= AUX_B | 21'({v_rd_addr[18:5], v_rd_burst ? 2'd0 : v_rd_addr[4:3]});
            r_left <= !v_rd_burst ? 4'd0 : v_rd_long ? 4'd11 : 4'd3;
        end
        if (m_rd_req && m_rd_ready) begin m_rd_req <= 1'b0; r_wait <= 1'b1; end
        if (r_wait && m_rd_valid) begin
            r_wait <= 1'b0; o_v <= 1'b1; o_d <= m_rd_data; o_last <= r_left == 4'd0;
            if (r_left == 4'd0) r_busy <= 1'b0;
            else begin r_left <= r_left - 4'd1; m_rd_addr <= m_rd_addr + 21'd1; m_rd_req <= 1'b1; end
        end
        if (rst) begin r_busy <= 1'b0; r_wait <= 1'b0; m_rd_req <= 1'b0; o_v <= 1'b0; end
    end
    // ---- writes
    assign u_wr_req   = v_wr_req && !ws;
    assign v_wr_ready = ws ? !m_wr_req : u_wr_ready;
    always_ff @(posedge clk) begin
        if (m_wr_req && m_wr_ready) m_wr_req <= 1'b0;
        if (v_wr_req && ws && !m_wr_req) begin
            m_wr_req <= 1'b1; m_wr_addr <= AUX_B | 21'(v_wr_addr[18:3]); m_wr_data <= v_wr_data; m_wr_be <= v_wr_be;
            if (v_wr_addr[6:3] == 4'd0 && cnt != 16'hFFFF) cnt <= cnt + 16'd1;
        end
        if (rst) begin m_wr_req <= 1'b0; cnt <= '0; end
    end
endmodule
`default_nettype wire

// Written for the Game Bub port by Florin (florin-byte/gamebub-dreamcast); not part of pocket-dreamcast. Apache-2.0, see LICENSE.
// Dedicated single-precision multiply. Separate operand and product registers
// allow Vivado to absorb the multiplication pipeline into DSP48E1 registers.
module sh4_fpu_mul
  import sh4_fp_pkg::*;
  #(parameter int STG = 3) (
  input logic clk, rst, in_v,
  input logic [31:0] in_a, in_b,
  input logic in_rm, in_dn,
  output logic out_v,
  output logic [31:0] out_res,
  output logic [5:0] out_flags
);
  initial begin
    if (STG != 3 && STG != 4) $error("STG must be 3 or 4");
  end

  // S1: unpack and DSP input registers.
  logic v1, rm1, s1;
  logic [23:0] ma1, mb1;
  logic signed [9:0] e1;
  logic [7:0] info1;
  always_ff @(posedge clk) begin
    v1 <= in_v & ~rst; rm1 <= in_rm; s1 <= in_a[31] ^ in_b[31];
    ma1 <= in_a[30:23] == 0 ? 24'd0 : {1'b1, in_a[22:0]};
    mb1 <= in_b[30:23] == 0 ? 24'd0 : {1'b1, in_b[22:0]};
    e1 <= $signed({2'd0, in_a[30:23]}) + $signed({2'd0, in_b[30:23]}) - 10'sd127;
    info1 <= term_info(kind(in_a, in_dn), kind(in_b, in_dn), in_a[31] ^ in_b[31]);
  end

  // S2: DSP product and matching metadata.
  logic v2, rm2, s2;
  (* use_dsp = "yes" *) logic [47:0] product2;
  logic signed [9:0] e2;
  logic [7:0] info2;
  always_ff @(posedge clk) begin
    v2 <= v1 & ~rst; rm2 <= rm1; s2 <= s1; e2 <= e1; info2 <= info1;
    product2 <= ma1 * mb1;
  end
  wire z2 = product2 == 48'd0;
  wire [52:0] norm_m = product2[47] ? {product2, 5'd0} : {product2[46:0], 6'd0};
  wire signed [9:0] norm_e = e2 + $signed({9'd0, product2[47]});
  // STG=4 registers normalisation separately from rounding and special selection.
  logic nv, ns, nz, nrm;
  logic signed [9:0] ne;
  logic [52:0] nm;
  logic [7:0] ni;
  generate if (STG == 4) begin : g_norm
    always_ff @(posedge clk) begin
      nv <= v2 & ~rst; ns <= s2; nz <= z2; nrm <= rm2;
      ne <= norm_e; nm <= norm_m; ni <= info2;
    end
  end else begin : g_direct
    assign nv = v2; assign ns = s2; assign nz = z2; assign nrm = rm2;
    assign ne = norm_e; assign nm = norm_m; assign ni = info2;
  end endgenerate
  logic [37:0] packed_result;
  logic [38:0] special_result;
  always_comb begin
    packed_result = rnd_pack(ns, ne, nm[52:29], nm[28], |nm[27:0], nrm);
    special_result = info_result(ni);
  end
  always_ff @(posedge clk) begin
    out_v <= nv & ~rst;
    if (special_result[38]) begin
      out_res <= special_result[31:0]; out_flags <= special_result[37:32];
    end else if (nz) begin
      out_res <= 32'd0; out_flags <= 6'd0;
    end else begin
      out_res <= packed_result[31:0]; out_flags <= packed_result[37:32];
    end
  end
endmodule

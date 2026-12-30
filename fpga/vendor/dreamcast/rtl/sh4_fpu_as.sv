// Written for the Game Bub port by Florin (florin-byte/gamebub-dreamcast); not part of pocket-dreamcast. Apache-2.0, see LICENSE.
// Dedicated single-precision add/subtract. The 53-bit alignment field and
// special summary have the same meaning as in sh4_fpu_fma (no chained sum).
module sh4_fpu_as
  import sh4_fp_pkg::*;
  #(parameter int STG = 3) (
  input logic clk, rst, in_v,
  input logic in_sub,
  input logic [31:0] in_a, in_b,
  input logic in_rm, in_dn,
  output logic out_v,
  output logic [31:0] out_res,
  output logic [5:0] out_flags
);
  initial begin
    if (STG != 3 && STG != 4) $error("STG must be 3 or 4");
  end

  // S1: classify, order by magnitude, align the smaller significand with sticky.
  // The exponents alone choose the operand to shift and the distance: the significands only decide the order when the exponents are equal, and then
  // nothing is shifted. Their compare (a 24-bit carry chain) therefore runs beside the shifter and selects after it, not in front of it.
  logic [23:0] ma, mb;
  logic sa, sb, exp_a, equal_e, m_gt, swap_ab;
  logic [7:0] ea, eb;
  logic [8:0] d_ab, d_ba, difference;
  logic [5:0] distance;
  logic [51:0] small_field, shifted;
  logic [52:0] small_next;
  logic sticky;
  always_comb begin
    ea = in_a[30:23]; eb = in_b[30:23];
    ma = ea == 0 ? 24'd0 : {1'b1, in_a[22:0]};
    mb = eb == 0 ? 24'd0 : {1'b1, in_b[22:0]};
    sa = in_a[31]; sb = in_b[31] ^ in_sub;
    d_ab = {1'b0, ea} - {1'b0, eb}; d_ba = {1'b0, eb} - {1'b0, ea};
    exp_a = ~d_ab[8];                                // ea >= eb
    equal_e = ea == eb;
    m_gt = in_a[22:0] > in_b[22:0];
    // FMA's product is B * 1.0; on equality it remains the larger term (two zero exponents: A, as the FMA's zero product).
    swap_ab = equal_e ? ((eb == 0) | m_gt) : exp_a;
    difference = exp_a ? d_ab : d_ba;
    distance = difference > 9'd63 ? 6'd63 : difference[5:0];
    small_field = {exp_a ? mb : ma, 28'd0};
    shifted = small_field >> distance;
    sticky = |(small_field & ~({52{1'b1}} << distance));
    small_next = equal_e ? {1'b0, m_gt ? mb : ma, 28'd0} : {1'b0, shifted[51:1], shifted[0] | sticky};
  end
  logic v1, rm1, s1, subtract1;
  logic [52:0] large1, small1;
  logic signed [9:0] e1;
  logic [7:0] info1;
  always_ff @(posedge clk) begin
    v1 <= in_v & ~rst; rm1 <= in_rm;
    s1 <= swap_ab ? sa : sb; subtract1 <= sa ^ sb;
    large1 <= {1'b0, swap_ab ? ma : mb, 28'd0};
    small1 <= small_next;
    e1 <= $signed({2'd0, swap_ab ? ea : eb});
    info1 <= info_merge(term_info(kind(in_b, in_dn), 3'd1, sb),
                        term_info(kind(in_a, in_dn), 3'd1, sa));
  end

  // S2: add/subtract, exact zero, leading-zero count.
  logic [52:0] sum;
  logic [5:0] leading;
  always_comb begin
    sum = subtract1 ? large1 - small1 : large1 + small1;
    leading = 6'd53;
    for (int k = 0; k <= 52; k++) if (sum[k]) leading = 6'(52 - k);
  end
  logic v2, rm2, s2, z2;
  logic [52:0] sum2;
  logic [5:0] leading2;
  logic signed [9:0] e2;
  logic [7:0] info2;
  always_ff @(posedge clk) begin
    v2 <= v1 & ~rst; rm2 <= rm1; s2 <= s1; info2 <= info1;
    sum2 <= sum; leading2 <= leading; e2 <= e1;
    z2 <= subtract1 ? large1 == small1 : (large1 | small1) == 53'd0;
  end
  wire [52:0] norm_m = sum2 << leading2;
  wire signed [9:0] norm_e = e2 + 10'sd1 - $signed({4'd0, leading2});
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

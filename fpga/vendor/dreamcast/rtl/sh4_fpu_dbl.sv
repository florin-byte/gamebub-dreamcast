// Written for the Game Bub port by Florin (florin-byte/gamebub-dreamcast); not part of pocket-dreamcast. Apache-2.0, see LICENSE.
// sh4_fpu_dbl: FPSCR.PR = 1 arithmetic in true double precision (macro GB_FPD of sh4_fpu.sv).
// FADD FSUB FMUL FDIV on doubles, FLOAT FPUL,DRn and FTRC DRm,FPUL: IEEE results, rounded to nearest even or toward
// zero (in_rm). One bit per clock (the alignment, the multiply, the divide and the normalising shift are serial): an
// operation takes 22 clocks on average and at most 66. The compilers' library code is what uses these (GCC divides integers
// through FLOAT / FADD / FDIV / FTRC on doubles and needs every bit), and it does so a few thousand times a second.
// Special operands and the range checks follow the single-precision units (sh4_fp_pkg): a denormal operand is zero
// with DN = 1 and the FPU error with DN = 0; a result below the normal range is a signed zero (underflow, inexact);
// the quiet NaN is 7FF7FFFF_FFFFFFFF.
// in_v for one clock with the operands; out_v for one clock with the result, which stays until the next in_v.
module sh4_fpu_dbl
  import sh4_fp_pkg::*;
(
  input  logic        clk,
  input  logic        rst,
  input  logic        in_v,
  input  logic [2:0]  in_op,       // 0 FADD (a + b), 1 FSUB (a - b), 2 FMUL, 3 FDIV (a / b), 4 FLOAT (in_i), 5 FTRC (b)
  input  logic [63:0] in_a,        // DRn
  input  logic [63:0] in_b,        // DRm
  input  logic [31:0] in_i,        // FPUL
  input  logic        in_rm,       // 0 to nearest even, 1 toward zero
  input  logic        in_dn,
  output logic        out_v,
  output logic [63:0] out_res,
  output logic [31:0] out_i,       // FTRC (the high half of out_res)
  output logic [5:0]  out_flags
);
  localparam logic [63:0] QNAN64 = 64'h7FF7FFFF_FFFFFFFF;
  typedef enum logic [3:0] {D_IDLE, D_PRE, D_CLS, D_ALIGN, D_ADD, D_MUL, D_DIV, D_NORM, D_RND, D_TRC} dst_t;
  dst_t        st;
  logic [2:0]  op;
  logic [63:0] a, b;
  logic [31:0] iv;
  logic        rm, dn;
  logic        rs;                          // the result's sign
  logic signed [12:0] ex;                   // the result's biased exponent (of the bit at w[55])
  // the working word: [56] carry, [55] the leading one, [54:3] fraction, [2:0] guard, round, sticky. The multiply keeps the product's high part in
  // [56:4] and the bits shifted out of it in [3:1]; the divide shifts the quotient's bits in at [0]
  logic [56:0] w;
  logic [56:0] y;                           // the smaller addend, shifted into place; FTRC: the mantissa being shifted down; divide: the remainder ([53:0])
  logic [11:0] cnt;                         // the shifts / steps left
  logic        sub;                         // an effective subtraction
  logic        mbit;                        // multiply: the multiplier's bit of this step (picked a clock ahead)

  // classification (in D_CLS, from the registered operands)
  function automatic logic [2:0] kind64(input logic [63:0] x, input logic d);
    if (x[62:52] == 11'h7FF)      kind64 = (x[51:0] == 0) ? 3'd2 : (x[51] ? 3'd4 : 3'd3);
    else if (x[62:52] == 11'd0)   kind64 = (x[51:0] == 0) ? 3'd0 : (d ? 3'd0 : 3'd5);
    else                          kind64 = 3'd1;
  endfunction
  logic [2:0]  ka, kb, ka_c, kb_c;
  logic        sa, sb;
  logic [10:0] ea, eb;
  logic [52:0] ma, mb;
  always_comb begin
    ka_c = kind64(a, dn); kb_c = kind64(b, dn);
    sa = a[63]; sb = b[63] ^ (op == 3'd1);
    ea = a[62:52]; eb = b[62:52];
    ma = {1'b1, a[51:0]}; mb = {1'b1, b[51:0]};
  end
  // (D_PRE: the kinds, the order of the magnitudes and the exponents' difference are registered before the decision in D_CLS)
  logic        a_big, b_i31;                                      // |a| >= |b| (normals); b's fraction below 2^-31 is zero
  logic [11:0] e_dif;
  wire         a_big_c = (ea > eb) || (ea == eb && ma >= mb);

  // the sum, the step of the multiply and of the divide
  wire  [57:0] s_add = sub ? {1'b0, w} - {1'b0, y} : {1'b0, w} + {1'b0, y};
  wire  [63:0] mbx = {11'd0, mb};
  wire  [53:0] m_sum = {1'b0, w[56:4]} + (mbit ? {1'b0, ma} : 54'd0);
  wire  [54:0] d_sub = {1'b0, y[53:0]} - {2'b00, mb};
  // rounding: the increment runs over {exponent, fraction}
  wire         r_up  = ~rm & w[2] & (w[1] | w[0] | w[3]);
  wire         r_cy  = r_up & (&w[54:3]);
  wire  [62:0] r_sm  = {ex[10:0], w[54:3]} + {62'd0, r_up};
  wire         r_ovf = (ex > 13'sd2046) | ((ex == 13'sd2046) & r_cy);
  wire         r_unf = (ex < 13'sd0)    | ((ex == 13'sd0) & ~r_cy);

  task automatic finish(input logic [63:0] r, input logic [5:0] f);
    out_res <= r; out_flags <= f; out_v <= 1'b1; st <= D_IDLE;
  endtask

  assign out_i = out_res[63:32];

  always_ff @(posedge clk) begin
    out_v <= 1'b0;
    if (rst) st <= D_IDLE;
    else begin
      case (st)
        D_PRE: begin
          ka <= ka_c; kb <= kb_c; a_big <= a_big_c; e_dif <= a_big_c ? 12'(ea - eb) : 12'(eb - ea); b_i31 <= (b[51:21] == 31'd0);
          st <= D_CLS;
        end
        D_CLS: begin
          rs <= sa ^ sb; cnt <= 12'd0; sub <= 1'b0;
          case (op)
            3'd0, 3'd1: begin                                                    // a + b (sb already holds FSUB's inversion)
              if (ka == 3'd4 || kb == 3'd4)              finish(QNAN64, 6'b010000);
              else if (ka == 3'd3 || kb == 3'd3)         finish(QNAN64, 6'd0);
              else if (ka == 3'd5 || kb == 3'd5)         finish(64'd0, 6'b100000);
              else if (ka == 3'd2 && kb == 3'd2)         begin if (sa == sb) finish({sa, 11'h7FF, 52'd0}, 6'd0); else finish(QNAN64, 6'b010000); end
              else if (ka == 3'd2)                       finish({sa, 11'h7FF, 52'd0}, 6'd0);
              else if (kb == 3'd2)                       finish({sb, 11'h7FF, 52'd0}, 6'd0);
              else if (ka == 3'd0 && kb == 3'd0)         finish({sa & sb, 63'd0}, 6'd0);
              else if (kb == 3'd0)                       finish(a, 6'd0);
              else if (ka == 3'd0)                       finish({sb, b[62:0]}, 6'd0);
              else begin
                // the larger magnitude in w, the smaller in y (shifted right by the exponents' difference: more than 60 places leave the sticky bit alone)
                rs <= a_big ? sa : sb; sub <= sa ^ sb; ex <= 13'(a_big ? ea : eb);
                w <= {1'b0, a_big ? ma : mb, 3'b000};
                if (e_dif > 12'd60) begin y <= 57'd1; cnt <= 12'd0; end
                else begin y <= {1'b0, a_big ? mb : ma, 3'b000}; cnt <= e_dif; end
                st <= D_ALIGN;
              end
            end
            3'd2: begin
              if (ka == 3'd4 || kb == 3'd4)              finish(QNAN64, 6'b010000);
              else if (ka == 3'd3 || kb == 3'd3)         finish(QNAN64, 6'd0);
              else if (ka == 3'd5 || kb == 3'd5)         finish(64'd0, 6'b100000);
              else if ((ka == 3'd2 && kb == 3'd0) || (ka == 3'd0 && kb == 3'd2)) finish(QNAN64, 6'b010000);
              else if (ka == 3'd2 || kb == 3'd2)         finish({sa ^ sb, 11'h7FF, 52'd0}, 6'd0);
              else if (ka == 3'd0 || kb == 3'd0)         finish({sa ^ sb, 63'd0}, 6'd0);
              else begin
                ex <= 13'(ea) + 13'(eb) - 13'sd1023; w <= 57'd0; cnt <= 12'd53; mbit <= mb[0]; st <= D_MUL;
              end
            end
            3'd3: begin
              if (ka == 3'd4 || kb == 3'd4)              finish(QNAN64, 6'b010000);
              else if (ka == 3'd3 || kb == 3'd3)         finish(QNAN64, 6'd0);
              else if (ka == 3'd5 || kb == 3'd5)         finish(64'd0, 6'b100000);
              else if ((ka == 3'd2 && kb == 3'd2) || (ka == 3'd0 && kb == 3'd0)) finish(QNAN64, 6'b010000);
              else if (ka == 3'd2)                       finish({sa ^ sb, 11'h7FF, 52'd0}, 6'd0);
              else if (kb == 3'd2 || ka == 3'd0)         finish({sa ^ sb, 63'd0}, 6'd0);
              else if (kb == 3'd0)                       finish({sa ^ sb, 11'h7FF, 52'd0}, 6'b001000);
              else begin
                ex <= 13'(ea) - 13'(eb) + 13'sd1023; y <= {4'd0, ma}; w <= 57'd0; cnt <= 12'd56; st <= D_DIV;
              end
            end
            3'd4: begin                                                          // FLOAT: exact
              if (iv == 32'd0) finish(64'd0, 6'd0);
              else begin
                rs <= iv[31]; ex <= 13'sd1054; w <= {1'b0, iv[31] ? (~iv + 32'd1) : iv, 24'd0}; st <= D_NORM;
              end
            end
            default: begin                                                       // FTRC of b
              rs <= b[63];
              if (kb == 3'd5)                            finish(64'd0, 6'b100000);
              else if (kb == 3'd3 || kb == 3'd4)         begin finish({32'h80000000, 32'd0}, 6'b010000); end
              else if (kb == 3'd2 || eb > 11'd1054)      begin finish({b[63] ? 32'h80000000 : 32'h7FFFFFFF, 32'd0}, 6'b010000); end
              else if (eb == 11'd1054)                   begin                    // 2^31 <= |b| < 2^32: only -2^31 itself (and what truncates to it) is in range
                finish({b[63] ? 32'h80000000 : 32'h7FFFFFFF, 32'd0}, (b[63] && b_i31) ? 6'd0 : 6'b010000);
              end
              else if (kb == 3'd0 || eb < 11'd1023)      begin finish({32'd0, 32'd0}, 6'd0); end
              else begin y <= {4'd0, mb}; cnt <= 12'd1075 - {1'b0, eb}; st <= D_TRC; end     // the mantissa shifted right by 52 - (eb - 1023)
            end
          endcase
        end
        D_ALIGN: begin
          if (cnt == 12'd0) st <= D_ADD;
          else begin y <= {1'b0, y[56:2], y[1] | y[0]}; cnt <= cnt - 12'd1; end
        end
        D_ADD: begin
          // (|w| >= |y|: the difference is not negative; an exact zero is +0)
          w <= s_add[56:0]; st <= D_NORM;                 // (a zero is seen in D_NORM, from the register: not behind the adder)
        end
        D_MUL: begin
          if (cnt == 12'd0) st <= D_NORM;
          else begin w <= {m_sum[53:1], m_sum[0], w[3], w[2] | w[1], 1'b0}; cnt <= cnt - 12'd1; mbit <= mbx[6'(12'd54 - cnt)]; end
        end
        D_DIV: begin
          if (cnt == 12'd0) begin w <= {1'b0, w[55:1], w[0] | (y[53:0] != 54'd0)}; st <= D_NORM; end
          else begin
            w <= {w[55:0], ~d_sub[54]};
            y[53:0] <= d_sub[54] ? {y[52:0], 1'b0} : {d_sub[52:0], 1'b0};
            cnt <= cnt - 12'd1;
          end
        end
        D_NORM: begin
          if (w == 57'd0)  finish(64'd0, 6'd0);            // (only a difference can be zero)
          else if (w[56])  begin w <= {1'b0, w[56:2], w[1] | w[0]}; ex <= ex + 13'sd1; end
          else if (!w[55]) begin w <= {w[55:0], 1'b0}; ex <= ex - 13'sd1; end
          else st <= D_RND;
        end
        D_RND: begin
          if (r_unf)      finish({rs, 63'd0}, 6'b000011);
          else if (r_ovf) finish(rm ? {rs, 11'h7FE, {52{1'b1}}} : {rs, 11'h7FF, 52'd0}, 6'b000101);
          else            finish({rs, r_sm}, {5'd0, |w[2:0]});
        end
        D_TRC: begin
          if (cnt == 12'd0) begin finish({rs ? (~y[31:0] + 32'd1) : y[31:0], 32'd0}, 6'd0); end
          else begin y <= {1'b0, y[56:1]}; cnt <= cnt - 12'd1; end
        end
        default: ;
      endcase
      if (in_v) begin
        st <= D_PRE; op <= in_op; a <= in_a; b <= in_b; iv <= in_i; rm <= in_rm; dn <= in_dn; out_v <= 1'b0;
      end
    end
  end
endmodule

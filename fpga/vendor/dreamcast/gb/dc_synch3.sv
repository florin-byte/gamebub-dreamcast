// dc_synch3.sv : a three-flop synchronizer with the ports dc_discfeed.sv uses (the APF platform's synch_3 is not part of this tree).
// o is the input after two flops; rise / fall compare it with one flop more.
`default_nettype none
module synch_3 #(parameter int WIDTH = 1) (
    input  wire [WIDTH-1:0] i,
    output reg  [WIDTH-1:0] o,
    input  wire             clk,
    output wire             rise,
    output wire             fall
);
    (* ASYNC_REG = "TRUE" *) reg [WIDTH-1:0] stage_1, stage_2;
    reg [WIDTH-1:0] stage_3;
    assign rise = (WIDTH == 1) ? (o[0] & ~stage_3[0]) : 1'b0;
    assign fall = (WIDTH == 1) ? (~o[0] & stage_3[0]) : 1'b0;
    always @(posedge clk) begin
        stage_1 <= i; stage_2 <= stage_1; o <= stage_2; stage_3 <= o;
    end
endmodule
`default_nettype wire

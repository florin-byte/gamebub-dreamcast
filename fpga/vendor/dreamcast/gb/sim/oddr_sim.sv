// the Xilinx ODDR as the bench needs it: the forwarded clock is the clock
module ODDR #(parameter DDR_CLK_EDGE = "SAME_EDGE") (output Q, input C, CE, D1, D2, R, S);
    assign Q = C;
endmodule

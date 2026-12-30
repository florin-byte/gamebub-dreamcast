// Modified for the Game Bub by Florin (florin-byte/gamebub-dreamcast): this file is not the original of pocket-dreamcast 53e71eb. The changes are described in docs/macros-gamebub.md and docs/fixes.md.
// gpu_tdpram: true dual-port block RAM (two ports, each reads or writes), one clock. Each port's read data comes out the
// clock after its address (registered address, as gpu_sdpram). A read of the word being written on the other port at
// the same edge is undefined (the users never do it).
module gpu_tdpram #(
    parameter int W  = 20,
    parameter int D  = 512,
    parameter     STYLE = "auto",       // Vivado's ram_style: "distributed" for a small one whose words are compared at once (a flip-flop's
                                        // clock-to-output in place of a block RAM's; one of the two ports must then only read)
    parameter int AW = $clog2(D)
) (
    input  logic          clk,
    input  logic          we_a,
    input  logic [AW-1:0] a_a,
    input  logic [W-1:0]  d_a,
    output logic [W-1:0]  q_a,
    input  logic          we_b,
    input  logic [AW-1:0] a_b,
    input  logic [W-1:0]  d_b,
    output logic [W-1:0]  q_b
);
    (* ramstyle = "M10K, no_rw_check", ram_style = STYLE *) logic [W-1:0] mem [D];
    always_ff @(posedge clk) begin
        if (we_a) mem[a_a] <= d_a;
        q_a <= mem[a_a];
    end
    always_ff @(posedge clk) begin
        if (we_b) mem[a_b] <= d_b;
        q_b <= mem[a_b];
    end
endmodule

// gpu_sdpram_m: gpu_sdpram forced into M10K blocks (shallow, wide buffers that Quartus would otherwise put in MLABs).
module gpu_sdpram_m #(
    parameter int W  = 40,
    parameter int D  = 256,
    parameter int AW = $clog2(D)
) (
    input  logic          clk,
    input  logic          we,
    input  logic [AW-1:0] wa,
    input  logic [W-1:0]  wd,
    input  logic [AW-1:0] ra,
    output logic [W-1:0]  q
);
`ifdef XILINX
    // shallow buffers (64 entries or fewer) cost little as LUT RAM; block RAM is the scarce resource here
    localparam STYLE = (D <= 64) ? "distributed" : "block";
    (* ram_style = STYLE *)
`endif
    (* ramstyle = "M10K, no_rw_check" *) logic [W-1:0] mem [D];
    always_ff @(posedge clk) begin
        if (we) mem[wa] <= wd;
        q <= mem[ra];
    end
endmodule

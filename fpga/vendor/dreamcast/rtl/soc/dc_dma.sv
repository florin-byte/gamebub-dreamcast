// Modified for the Game Bub by Florin (florin-byte/gamebub-dreamcast): this file is not the original of pocket-dreamcast 53e71eb. The changes are described in docs/macros-gamebub.md and docs/fixes.md.
// dc_dma.sv : the two DMA engines the games use to feed Holly, from public sources (docs/periph.md 4):
//   PVR DMA  the SH-4's DMAC channel 2 (external request, memory to device, 32-byte units, burst) with Holly's three registers
//            0x005F6800 destination (a system-bus address: the TA FIFO 0x10000000, YUV 0x10800000, the texture memory 0x11000000 /
//            0x13000000, or video memory 0x04000000 / 0x05000000), 0x005F6804 length in bytes, 0x005F6808 start / busy.
//            KallistiOS `pvr_dma.c`/`dmac.c`: SAR2 = the source (physical, 32-byte aligned), DMATCR2 = length / 32, CHCR2 =
//            SM 1 (increment) << 12 | RS 2 << 8 | TM 1 << 7 | TS 4 << 4 | IE << 2 | DE, DMAOR = 0x8201 (the BIOS sets it).
//            The transfer starts when Holly's start is written and CHCR2.DE and DMAOR.DME are set; it reads 32 bytes at a time
//            from main RAM and writes them as a burst to the destination through dc_top's write queue. At its end DMATCR2 = 0,
//            CHCR2.TE = 1 (software clears CHCR2; with IE the DMTE2 interrupt, INTEVT 0x680), ISTNRM bit 19.
//   G2 DMA   channel 0 of Holly's G2 DMA (the sound RAM), registers 0x005F7800 + 4 n: G2 address (sound RAM 0x00800000 + x, 32-byte
//            aligned), SH-4 address, size (bit 31: clear the enable at the end), direction (0 = SH-4 to G2), trigger select,
//            enable, start, suspend. Written as KallistiOS `g2dma.c` does: enable 1, start 1. The data goes to the sound block's
//            main-CPU port as 32-bit words. Direction 1 (sound RAM to SH-4) is not built. The end is ISTNRM bit 15.
// Not built: the other G2 channels, the suspend and protection registers' effects, the DMAC's other channels, DMAOR's AE / NMIF,
// the DMAC's cycle-steal and byte/word unit modes (the unit is the 32-byte burst, as the games use it).
`default_nettype none
module dc_dma (
    input  wire logic        clk,
    input  wire logic        rst,
    // Holly's registers (page 0x5F68 / 0x5F78): strobe, write, 0x5F6800..: address bits 15:2
    input  wire logic        h_sel,
    input  wire logic        h_we,
    input  wire logic [15:2] h_addr,                 // a write's (from the write register)
    input  wire logic [15:2] h_raddr,                // a read's (from the read register)
    input  wire logic [3:0]  h_be,
    input  wire logic [31:0] h_wdata,
    output logic [31:0] h_rdata,
    output logic        h_hit,
    // the SH-4's DMAC registers (0xFFA000xx): word index 7:2 from the block
    input  wire logic        c_sel,
    input  wire logic        c_we,
    input  wire logic [7:2]  c_addr,                 // a write's
    input  wire logic [7:2]  c_raddr,                // a read's
    input  wire logic [3:0]  c_be,
    input  wire logic [31:0] c_wdata,
    output logic [31:0] c_rdata,
    output logic        c_hit,
    output logic        dmte2,                  // CHCR2.TE with IE: the DMAC's interrupt (a level)
    // interrupts of Holly
    output logic        pvr_end,                // a pulse: ISTNRM bit 19
    output logic        g2_end,                 // a pulse: ISTNRM bit 15
    // main RAM reads (bursts of four beats, dc_bmux master)
    output logic        m_rd_req,
    output logic [23:3] m_rd_addr,
    output logic        m_rd_burst,             // the PVR DMA reads its 32-byte unit as one burst (four beats), the G2 DMA a beat
    input  wire logic        m_rd_ready,
    input  wire logic        m_rd_valid,
    input  wire logic [63:0] m_rd_data,
    input  wire logic        m_rd_last,
    // writes to the destination (dc_top's second write source)
    output logic        w_req,
    output logic [28:3] w_addr,
    output logic [63:0] w_data,
    output logic        w_burst,
    output logic        w_last,
    input  wire logic        w_ready,
    // the sound block's main-CPU port (words)
    output logic        s_req,
    output logic [1:0]  s_sel,
    output logic [20:2] s_addr,
    output logic [31:0] s_wdata,
    input  wire logic        s_ack,
    // PV_EARLY (the TA FIFO's transfer reported done when its stream has been scanned, the copy then goes on behind the CPU; dc_top fences it)
    input  wire logic [9:0]  ta_pst,             // the TA parser's state (gpu_ta pst): {a packet partly in, list_open, list, is_sprite, g_tex, g_ct, g_vol}
    input  wire logic        ta_quiet,           // the TA is idle, its input FIFO and dc_top's write queue hold no TA beat
    input  wire logic        rf_busy,            // dc_top's queue of deferred Holly register writes is not empty
    output logic        pv_out,                 // the PVR DMA has work: a start waiting, a scan, or units of a range not yet copied
    output logic        pv_act,                 // the same without a start that only waits for dc_top's deferred register writes (GB-419)
    output logic        pv_eon,                 // a pulse: a transfer to the TA FIFO started early
`ifdef GB_RHOLD
    output logic [15:0] dbg_d,                  // (GB-423) for the console's log: {pv_busy, pv_go, sc_act, qn, tn, d, g_busy, g_go, g_en, CHCR2.DE, DMAOR.DME}
`endif
    output logic [4:0]  le_early,               // a pulse: the lists whose end the scan found (raised a clock after the transfer's end)
    output logic [1:0]  fen_v,                  // the main-RAM ranges not yet copied: [fen_lo, fen_hi) of the ring's entries (32-byte units)
    output logic [23:5] fen_lo0, fen_hi0, fen_lo1, fen_hi1
);
    function automatic logic [31:0] merge(input logic [31:0] o, input logic [31:0] n, input logic [3:0] be);
        return {be[3] ? n[31:24] : o[31:24], be[2] ? n[23:16] : o[23:16], be[1] ? n[15:8] : o[15:8], be[0] ? n[7:0] : o[7:0]};
    endfunction
    // ---------------------------------------------------------------------------------------- registers
    // (the registers keep only the bits that do something: addresses are 32-byte aligned and below 2^29, lengths below 2^25, the control
    //  registers' defined bits; the rest read as zero. DAR2 is not used by the DMA to Holly: it reads back what is written, 32 bits wide.)
    logic [28:5] sar2s;
    // (DAR2 and the G2 trigger select are accepted and not kept: nothing here uses them and the boot code and KallistiOS only write them; area)
    logic [23:0] tcr2s;
    logic [15:0] chcr2s, dmaors;
    logic [28:5] pv_dsts;
    logic [24:5] pv_lens;
    wire  [31:0] sar2 = {3'd0, sar2s, 5'd0}, tcr2 = {8'd0, tcr2s}, chcr2 = {16'd0, chcr2s}, dmaor = {16'd0, dmaors};
    wire  [31:0] pv_dst = {3'd0, pv_dsts, 5'd0}, pv_len = {7'd0, pv_lens, 5'd0};
    logic        pv_go, pv_busy;
    logic [28:5] g_g2as, g_sh4s;
    logic        g_size31;
    logic [24:0] g_sizel;
    wire  [31:0] g_size = {g_size31, 6'd0, g_sizel};     // bit 31 (clear the enable at the end) and the length (the other bits are not kept)
    wire  [31:0] g_g2a = {3'd0, g_g2as, 5'd0}, g_sh4 = {3'd0, g_sh4s, 5'd0};
    logic        g_dir, g_en, g_go, g_busy;
    wire pv_hit = h_addr[15:2] == 14'h1A00 || h_addr[15:2] == 14'h1A01 || h_addr[15:2] == 14'h1A02;       // 0x5F6800 / 04 / 08 (the write's)
    wire g2_hit = h_addr[15:5] == 11'h3C0;                                                                // 0x5F7800 - 0x5F781F
    wire pv_rhit = h_raddr[15:2] == 14'h1A00 || h_raddr[15:2] == 14'h1A01 || h_raddr[15:2] == 14'h1A02;   // the read's
    wire g2_rhit = h_raddr[15:5] == 11'h3C0;
    assign h_hit = pv_rhit || g2_rhit;
    always_comb begin
        h_rdata = 32'd0;
        if (pv_rhit) case (h_raddr[3:2]) 2'd0: h_rdata = pv_dst; 2'd1: h_rdata = pv_len; default: h_rdata = {31'd0, pv_busy}; endcase
        else if (g2_rhit) case (h_raddr[4:2])
            3'd0: h_rdata = g_g2a; 3'd1: h_rdata = g_sh4; 3'd2: h_rdata = g_size; 3'd3: h_rdata = {31'd0, g_dir};
            3'd5: h_rdata = {31'd0, g_en}; 3'd6: h_rdata = {31'd0, g_busy}; default: h_rdata = 32'd0;
        endcase
    end
    assign c_hit = c_raddr == 6'd8 || c_raddr == 6'd9 || c_raddr == 6'd10 || c_raddr == 6'd11 || c_raddr == 6'd16;
    always_comb begin
        c_rdata = 32'd0;
        case (c_raddr) 6'd8: c_rdata = sar2; 6'd10: c_rdata = tcr2; 6'd11: c_rdata = chcr2; 6'd16: c_rdata = dmaor; default: ; endcase
    end
    assign dmte2 = chcr2[1] && chcr2[2];

    // ---------------------------------------------------------------------------------------- the engine
    typedef enum logic [2:0] { D_IDLE, D_RD, D_RDW, D_GW, D_NEXT, D_PV, D_GA, D_GB } d_t;   // D_PV: the PVR DMA (the ring's logic); the others are the G2 DMA's
    d_t          d;
    logic        who;                           // 0 PVR DMA, 1 G2 DMA
`ifndef PV_EARLY
    assign m_rd_burst = !who;
`endif                   // the PVR DMA reads 32-byte units as bursts of four beats, the G2 DMA a beat at a time
    // The PVR DMA's reads and writes overlap: the main RAM's 32-byte units come into an 8-beat ring (a block RAM; the beats of the next unit are asked
    // for while the beats of this one go out, and dc_bmux takes a second read while the first one's data is on its way), the writer takes a beat from it
    // every second clock (an output register in front of the port, as the TA's input FIFO has it). `res` beats are reserved for requests made or in the
    // ring or at the port, so a request is made only when 4 are free. (Before, a unit was read one beat at a time: 16 clocks a beat, the TA's input
    // starved at 0.5 byte a clock, docs/profile-jsr.md 4.2; then as one burst but not overlapped with its writes: docs/prof-soc.md.)
    logic [1:0]  wb;                            // its place in the unit
    logic [2:0]  rw, rr;                        // the ring's pointers
    logic [3:0]  fn;                            // the beats in the ring
    logic [3:0]  res;                           // beats asked for, in the ring or at the port
    logic        fpend;                         // a read of the ring is under way (the first clock of it)
    logic [63:0] fq;
    logic [1:0]  infl;                          // units being read (accepted, their last beat not yet back)
    logic [19:0] ru;                            // units still to ask for (the port's address m_rd_addr is the next unit's, advanced when a request is taken; the end is the last beat of the last unit)
    logic        pe;                            // the PVR engine is running
`ifdef TA_MVSKIP
    // TA_MVSKIP: a transfer that starts with the header of a modifier-volume list (list type 1 or 3) is what the tile accelerator drops (gpu_top MODVOL = 0: the list is one of no
    // blocks): after the first two units (the header, and the unit already asked for) only its last unit is read, the end-of-list parameter that raises the list's interrupt.
    // JSR's two volume lists are 266 KB and 233 KB a picture, 0.28 M clocks of the SDRAM's 16 clocks a unit that nothing used.
    logic        mv_first, mv_skip;             // the transfer's first beat has not been looked at; the transfer is a volume list
    logic [23:3] mv_last;                       // its last unit's address
`endif
    wire         take = pe && w_req && w_ready;
`ifdef PV_EARLY
  `ifdef TA_MVSKIP
    initial $fatal(1, "PV_EARLY: TA_MVSKIP is not built with it (the scan reads every unit)");
  `endif
    // PV_EARLY: a transfer to the TA FIFO is read twice. The scan reads the first beat (the parameter control word) of every 32-byte unit and follows
    // the TA's parser (gpu_ta w0_64 / M_GO / M_CLOSE: the sizes of the parameters, the list that is open), so it knows which lists the stream ends;
    // when the range has been scanned the transfer is reported done (DMATCR2 = 0, TE, ISTNRM 19, the busy bit down) and the list-end interrupts are
    // raised a clock later, as the TA would raise them. The copy (the ring, as before) goes on behind, from a queue of two ranges with their own source,
    // length and destination; the TA's own list-end pulses for those lists are dropped by dc_top, which also holds the CPU's writes that could see the
    // difference (pv_out, fen_*, dc_top PV_EARLY). A transfer to another destination, or one that starts in the middle of a TA packet, is not early:
    // it waits for the queue to empty and runs through it as before (its end at the end of its copy).
    logic [1:0]  qn;                            // ranges in the ring's queue (entry 0 is the one the ring copies)
    logic [23:5] q_src [2], q_end [2];
    logic [19:0] q_len [2];
    logic [28:5] q_dst [2];
    logic        q_rep [2];                     // the end is reported when the copy ends (not an early transfer)
    logic [23:5] ra, rcv;                       // the ring's next unit to ask for; its oldest unit not yet received
    logic        sc_act, sc_skip;               // a range is being scanned; the next unit is the second half of a 64-byte parameter
    logic [23:5] sc_a;                          // the scan's next unit to ask for
    logic [19:0] sc_ru, sc_rv;                  // its units to ask for, to receive
    logic        s_lo, s_spr, s_tex, s_vol;     // the shadow of the TA parser's state
    logic [2:0]  s_l;
    logic [1:0]  s_ct;
    logic [5:0]  le_pend [5], le_out [5];   // the list ends the scan found in this transfer; those still to be raised (one a clock)
    logic        rq_s;                          // the request at the port is the scan's (a single beat)
`ifdef PV_TQ4
    localparam int TQ = 4;                      // the requests in flight: the scan's single beats are bound by the read's latency, not by the port
`else
    localparam int TQ = 2;
`endif
    logic [TQ-1:0] tq;                          // the requests taken and not yet answered, oldest in bit 0: 1 = the scan's
    logic [2:0]  tn;
    wire         rpush = pe && m_rd_valid && tn != 3'd0 && !tq[0];
    wire         spush = m_rd_valid && tn != 3'd0 && tq[0];
    wire         pv_ta = pv_dst[28:23] == 6'b100000;                 // 0x10000000 - 0x107FFFFF: the TA FIFO
    assign pv_out = pv_busy || sc_act || qn != 2'd0;
    // GB-419: a start is taken only when dc_top's deferred register writes are applied (!rf_busy), they are applied only after the early
    // transfer's end (dc_top `ear`), and `ear` fell only with pv_out low, which the waiting start itself kept high: with a register written
    // during an early copy and the next start behind it, none of the three could move (the BIOS's second picture). The end of the early
    // transfer does not wait for a start held by those writes; the CPU's gate (pv_out) still does.
    assign pv_act = (pv_busy && !(pv_go && rf_busy)) || sc_act || qn != 2'd0;
    assign fen_v  = {qn == 2'd2, qn != 2'd0};
    assign fen_lo0 = pe ? rcv : q_src[0]; assign fen_hi0 = q_end[0];
    assign fen_lo1 = q_src[1];            assign fen_hi1 = q_end[1];
    // the scan's beat: the TA parser's rules on the shadow
    wire  [31:0] sw   = m_rd_data[31:0];
    wire  [2:0]  sw_pt = sw[31:29], sw_l = sw[26:24];
    wire         s_mvp = s_lo && (s_l == 3'd1 || s_l == 3'd3);
    wire         sw_mv = s_lo ? s_mvp : (sw_l == 3'd1 || sw_l == 3'd3);
    wire         sw_64 = sw_pt == 3'd4 ? (!sw_mv && sw[5:4] == 2'd2 && ((sw[3] && sw[2]) || sw[6])) :
                         sw_pt == 3'd7 ? (s_mvp || s_spr || (s_tex && (s_ct == 2'd1 || s_vol))) : 1'b0;
    wire         sw_gok = (sw_pt == 3'd4 || sw_pt == 3'd5) && (s_lo || sw_l <= 3'd4);
    assign m_rd_burst = !who && !rq_s;
`else
    wire         rpush = pe && m_rd_valid;
    assign pv_out = 1'b0; assign pv_act = 1'b0; assign pv_eon = 1'b0; assign le_early = '0; assign fen_v = '0;
    assign fen_lo0 = '0; assign fen_hi0 = '0; assign fen_lo1 = '0; assign fen_hi1 = '0;
`endif
    // The ring RAM's own output register is the port register (no `od`: 64 registers less), at a beat every third clock (12 clocks a unit,
    // the reads' own floor is 16) and the G2 DMA's beat goes through slot 0 of the same RAM (no `dbuf`: 64 registers less); the engines never run together.
    wire         rrd  = 1'b0;
    wire         g2push = (d == D_RDW) && m_rd_valid;
    gpu_sdpram #(.W(64), .D(8), .OREG(1'b1)) u_ring (.clk, .we(rpush || g2push), .wa(pe ? rw : 3'd0), .wd(m_rd_data), .ra(pe ? rr : 3'd0), .q(fq));
    logic        wh;                            // the G2 DMA's word of the beat
    logic [28:3] dst;
    logic [24:0] left;
    logic [23:3] src;                           // the G2 DMA's next beat of main RAM
    logic [20:2] gw;                            // the next sound-block word of the G2 DMA
    logic        te_set;
    wire pv_ready = pv_go && chcr2[0] && dmaor[0];
    wire g2_ready = g_go && g_en && !g_dir;
    assign w_addr  = dst;
    assign w_data  = fq;
    assign w_burst = 1'b1;
    assign w_last  = wb == 2'd3;
    assign s_sel   = g_g2a[23] ? 2'd2 : 2'd0;
    assign s_addr  = gw;
    assign s_wdata = wh ? fq[63:32] : fq[31:0];
    wire [31:0] chcr_n = merge(chcr2, c_wdata, c_be);
    always_ff @(posedge clk) begin
        pvr_end <= 1'b0; g2_end <= 1'b0;
        // ---- Holly's registers
        if (h_sel && h_we) begin
            if (pv_hit) case (h_addr[3:2])
                2'd0: pv_dsts <= merge(pv_dst, h_wdata, h_be) >> 5;
                2'd1: pv_lens <= merge(pv_len, h_wdata, h_be) >> 5;
                default: if (h_be[0] && h_wdata[0]) begin pv_go <= 1'b1; pv_busy <= 1'b1; end
            endcase
            if (g2_hit) case (h_addr[4:2])
                3'd0: g_g2as <= merge(g_g2a, h_wdata, h_be) >> 5;
                3'd1: g_sh4s <= merge(g_sh4, h_wdata, h_be) >> 5;
                3'd2: begin g_size31 <= merge(g_size, h_wdata, h_be) >> 31; g_sizel <= merge(g_size, h_wdata, h_be); end
                3'd3: if (h_be[0]) g_dir <= h_wdata[0];
                3'd5: if (h_be[0]) g_en <= h_wdata[0];
                3'd6: if (h_be[0] && h_wdata[0]) begin g_go <= 1'b1; g_busy <= 1'b1; end
                default: ;
            endcase
        end
        // ---- the DMAC's
        if (c_sel && c_we) case (c_addr)
            6'd8:  sar2s <= merge(sar2, c_wdata, c_be) >> 5;
            6'd10: tcr2s <= merge(tcr2, c_wdata, c_be);
            6'd11: begin
                chcr2s <= {chcr_n[15:2], chcr_n[1] & chcr2[1], chcr_n[0]};                     // TE only falls (a 0 written)
                if (c_be[0] && !c_wdata[0] && d != D_IDLE && !who) begin d <= D_IDLE; pv_busy <= 1'b0; pv_go <= 1'b0; m_rd_req <= 1'b0; w_req <= 1'b0; pe <= 1'b0; end    // DE cleared: stop
            end
            6'd16: dmaors <= merge(dmaor, c_wdata, c_be);
            default: ;
        endcase
`ifdef PV_EARLY
        for (int l = 0; l < 5; l++) begin le_early[l] <= le_out[l] != 6'd0; if (le_out[l] != 6'd0) le_out[l] <= le_out[l] - 6'd1; end
        pv_eon <= 1'b0;
        begin : early_blk
            logic acc, dn, r_want, s_want, pk_r, pk_s, pop, psh;
            logic [23:5] n_src, n_end;
            logic [19:0] n_len;
            logic [28:5] n_dst;
            logic        n_rep;
            // ---- the port: the scan's single beats and the ring's bursts, at most two requests taken and not answered, answered in order
            acc = m_rd_req && m_rd_ready && !who;
            dn  = m_rd_valid && m_rd_last && tn != 3'd0;
            r_want = pe && ru != 20'd0 && res <= 4'd4;
            s_want = sc_act && sc_ru != 20'd0;
            pk_r = !m_rd_req && !who && tn != 3'(TQ) && r_want && (
`ifndef PV_SCANP
                   res == 4'd0 ||
`endif
                   !s_want);     // (the ring first when it is empty: the TA would wait)
            pk_s = !m_rd_req && !who && tn != 3'(TQ) && s_want && !pk_r;
            if (acc) m_rd_req <= 1'b0;
            if (pk_r || pk_s) begin m_rd_req <= 1'b1; rq_s <= pk_s; m_rd_addr <= pk_s ? {sc_a, 2'b00} : {ra, 2'b00}; end
            if (pk_r) begin ra <= ra + 19'd1; ru <= ru - 20'd1; end
            if (pk_s) begin sc_a <= sc_a + 19'd1; sc_ru <= sc_ru - 20'd1; end
            begin
                logic [TQ-1:0] t;
                t = dn ? tq >> 1 : tq;
                if (acc) t[dn ? tn - 3'd1 : tn] = rq_s;
                tq <= t;
                tn <= tn + 3'(acc) - 3'(dn);
            end
            // ---- the scan: a unit's first beat through the TA parser's rules (the second unit of a 64-byte parameter is not looked at)
            if (spush) begin
                sc_rv <= sc_rv - 20'd1;
                if (sc_skip) sc_skip <= 1'b0;
                else begin
                    sc_skip <= sw_64;
                    if (sw_gok) begin
                        s_tex <= sw[3]; s_ct <= sw[5:4]; s_vol <= sw[6]; s_spr <= sw_pt == 3'd5 && !sw_mv;
                        if (!s_lo) begin s_lo <= 1'b1; s_l <= sw_l; end
                    end
                    if (sw_pt == 3'd0) begin
                        if (s_lo) begin if (le_pend[s_l] != 6'd63) le_pend[s_l] <= le_pend[s_l] + 6'd1; s_lo <= 1'b0; end
`ifdef TA_BEOL
                        // an end of list with no list open ends the list its own word names (gpu_ta, TA_BEOL): one interrupt each
                        else if (sw_l <= 3'd4 && le_pend[sw_l] != 6'd63) le_pend[sw_l] <= le_pend[sw_l] + 6'd1;
`endif
                    end
                end
            end
            if (sc_act && sc_ru == 20'd0 && sc_rv == 20'd0) begin                // the range is scanned: the transfer is done for the software
                sc_act <= 1'b0; pv_go <= 1'b0; pv_busy <= 1'b0; pvr_end <= 1'b1; tcr2s <= 24'd0; chcr2s[1] <= 1'b1; sar2s <= {sar2s[28:24], sc_a};
                for (int l = 0; l < 5; l++) begin
                    le_out[l] <= (7'(le_out[l]) - 7'(le_out[l] != 6'd0) + 7'(le_pend[l])) > 7'd63 ? 6'd63 : 6'(7'(le_out[l]) - 7'(le_out[l] != 6'd0) + 7'(le_pend[l]));
                    le_pend[l] <= 6'd0;
                end
            end
            // ---- the ring: copies the queue's first range to its destination
            pop = 1'b0;
            if (pe) begin
                res <= res + (pk_r ? 4'd4 : 4'd0) - (take ? 4'd1 : 4'd0);
                if (rpush) rw <= rw + 3'd1;
                if (rpush && m_rd_last) rcv <= rcv + 19'd1;
                fn <= fn + (rpush ? 4'd1 : 4'd0) - (take ? 4'd1 : 4'd0);
                if (take) rr <= rr + 3'd1;
                fpend <= fn != 4'd0 && !w_req && !fpend;
                if (take) begin
                    w_req <= 1'b0; wb <= wb + 2'd1; dst <= dst + 26'd1;
                    if (wb == 2'd3) begin
                        if (q_rep[0]) tcr2s <= tcr2s - 24'd1;
                        if (ru == 20'd0 && res == 4'd1) begin
                            pe <= 1'b0; pop = 1'b1;
                            if (q_rep[0]) begin pv_go <= 1'b0; pv_busy <= 1'b0; pvr_end <= 1'b1; tcr2s <= 24'd0; chcr2s[1] <= 1'b1; sar2s <= {sar2s[28:24], ra}; end
                        end
                    end
                end
                if (fpend) w_req <= 1'b1;
            end else if (qn != 2'd0) begin
                pe <= 1'b1; who <= 1'b0; ru <= q_len[0]; ra <= q_src[0]; rcv <= q_src[0]; dst <= {q_dst[0], 2'b00};
                wb <= 2'd0; rw <= 3'd0; rr <= 3'd0; fn <= 4'd0; res <= 4'd0; fpend <= 1'b0;
            end
            // ---- a start (Holly's 0x5F6808)
            psh = 1'b0; n_rep = 1'b0;
            n_src = sar2s[23:5]; n_len = pv_lens; n_end = sar2s[23:5] + pv_lens[23:5]; n_dst = pv_dsts;
            if (d == D_IDLE && pv_ready && !sc_act) begin
                if (pv_len[24:0] == 25'd0) begin pv_go <= 1'b0; pv_busy <= 1'b0; pvr_end <= 1'b1; tcr2s <= 24'd0; chcr2s[1] <= 1'b1; sar2s <= {sar2s[28:24], 19'((sar2[23:3] + 21'd1) >> 2)}; end
                else if (pv_ta && !rf_busy && ((qn == 2'd0 && ta_quiet && !ta_pst[9]) || (qn == 2'd1 && !q_rep[0]) || (qn == 2'd2 && pop))) begin
                    psh = 1'b1; pv_go <= 1'b0; pv_eon <= 1'b1;
                    sc_act <= 1'b1; sc_a <= n_src; sc_ru <= n_len; sc_rv <= n_len; for (int l = 0; l < 5; l++) le_pend[l] <= 6'd0;
                    if (qn == 2'd0) begin                                         // (else the shadow goes on from the range before: an early one, nothing between them)
                        {s_lo, s_l, s_spr, s_tex, s_ct, s_vol} <= ta_pst[8:0]; sc_skip <= 1'b0;
                    end
                end else if (qn == 2'd0 && !rf_busy && tn == 3'd0 && (!pv_ta || (ta_quiet && ta_pst[9]))) begin
                    psh = 1'b1; n_rep = 1'b1; pv_go <= 1'b0;                     // (busy stays up to the copy's end)
                end
            end
            // ---- the queue
            if (pop && psh) begin
                if (qn == 2'd1) begin q_src[0] <= n_src; q_len[0] <= n_len; q_end[0] <= n_end; q_dst[0] <= n_dst; q_rep[0] <= n_rep; end
                else begin
                    q_src[0] <= q_src[1]; q_len[0] <= q_len[1]; q_end[0] <= q_end[1]; q_dst[0] <= q_dst[1]; q_rep[0] <= q_rep[1];
                    q_src[1] <= n_src; q_len[1] <= n_len; q_end[1] <= n_end; q_dst[1] <= n_dst; q_rep[1] <= n_rep;
                end
            end else if (pop) begin
                q_src[0] <= q_src[1]; q_len[0] <= q_len[1]; q_end[0] <= q_end[1]; q_dst[0] <= q_dst[1]; q_rep[0] <= q_rep[1]; qn <= qn - 2'd1;
            end else if (psh) begin
                q_src[qn[0]] <= n_src; q_len[qn[0]] <= n_len; q_end[qn[0]] <= n_end; q_dst[qn[0]] <= n_dst; q_rep[qn[0]] <= n_rep; qn <= qn + 2'd1;
            end
        end
`else
        // ---- the PVR DMA: the ring (reader, ring, writer)
        infl <= infl + ((pe && m_rd_req && m_rd_ready) ? 2'd1 : 2'd0) - ((m_rd_valid && m_rd_last) ? 2'd1 : 2'd0);
        if (pe) begin
            begin : ring_blk
                logic issue;
                issue = !m_rd_req && ru != 20'd0 && res <= 4'd4;
                if (m_rd_req && m_rd_ready) m_rd_req <= 1'b0;
                if (m_rd_req && m_rd_ready) m_rd_addr <= m_rd_addr + 21'd4;
                if (issue) begin m_rd_req <= 1'b1; ru <= ru - 20'd1; end
`ifdef TA_MVSKIP
                if (rpush && mv_first) begin
                    mv_first <= 1'b0;
                    if (m_rd_data[31:29] == 3'd4 && (m_rd_data[26:24] == 3'd1 || m_rd_data[26:24] == 3'd3)) mv_skip <= 1'b1;
                end
                if (issue && mv_skip && ru > 20'd1) begin m_rd_addr <= mv_last; ru <= 20'd0; end
`endif
                res <= res + (issue ? 4'd4 : 4'd0) - (take ? 4'd1 : 4'd0);
                if (rpush) rw <= rw + 3'd1;
                fn <= fn + (rpush ? 4'd1 : 4'd0) - (take ? 4'd1 : 4'd0);
                if (take) rr <= rr + 3'd1;
                fpend <= fn != 4'd0 && !w_req && !fpend;             // the ring's output is at the head's address from the clock before this one, the beat is in the output register two clocks later
                if (take) begin
                    w_req <= 1'b0; wb <= wb + 2'd1; dst <= dst + 26'd1;
                    if (wb == 2'd3) begin
                        tcr2s <= tcr2s - 24'd1;
                        if (ru == 20'd0 && res == 4'd1) begin                           // (nothing left to ask for, and this is the only beat asked for that is not yet gone)
                            pe <= 1'b0; d <= D_IDLE; pv_go <= 1'b0; pv_busy <= 1'b0; pvr_end <= 1'b1; tcr2s <= 24'd0; chcr2s[1] <= 1'b1; sar2s <= {sar2s[28:24], 19'(m_rd_addr >> 2)};
                        end
                    end
                end
                if (fpend) w_req <= 1'b1;
            end
        end
`endif
        // ---- the transfer
        case (d)
            D_IDLE: begin
`ifdef PV_EARLY
                if (g2_ready && !pv_ready && !pv_out && !pe && tn == 3'd0) begin who <= 1'b1; src <= g_sh4[23:3]; wh <= 1'b0; gw <= g_g2a[20:2]; left <= g_sizel; d <= g_sizel == 25'd0 ? D_NEXT : D_RD; end
`else
                if (pv_ready && infl == 2'd0) begin
                    who <= 1'b0; dst <= pv_dst[28:3];
                    if (pv_len[24:0] == 25'd0) begin pv_go <= 1'b0; pv_busy <= 1'b0; pvr_end <= 1'b1; tcr2s <= 24'd0; chcr2s[1] <= 1'b1; sar2s <= {sar2s[28:24], 19'((sar2[23:3] + 21'd1) >> 2)}; end   // (nothing to send)
                    else begin
`ifdef TA_MVSKIP
                        mv_first <= 1'b1; mv_skip <= 1'b0; mv_last <= sar2[23:3] + {pv_lens - 20'd1, 2'b00};
`endif
                        d <= D_PV; pe <= 1'b1; ru <= pv_len[24:5]; m_rd_addr <= sar2[23:3]; wb <= 2'd0; rw <= 3'd0; rr <= 3'd0; fn <= 4'd0; res <= 4'd0; fpend <= 1'b0;
                    end
                end
                else if (g2_ready) begin who <= 1'b1; src <= g_sh4[23:3]; wh <= 1'b0; gw <= g_g2a[20:2]; left <= g_sizel; d <= g_sizel == 25'd0 ? D_NEXT : D_RD; end
`endif
            end
            D_RD: begin m_rd_req <= 1'b1; m_rd_addr <= src; d <= D_RDW; end
            D_RDW: begin
                if (m_rd_req && m_rd_ready) m_rd_req <= 1'b0;
                if (m_rd_valid) begin wh <= 1'b0; d <= D_GA; end          // (the beat is written to slot 0; it is in the output register three clocks after)
            end
            D_GA: d <= D_GB;
            D_GB: begin s_req <= 1'b1; d <= D_GW; end
            D_GW: if (s_req && s_ack) begin
                wh <= 1'b1; gw <= gw + 19'd1;
                if (wh) begin s_req <= 1'b0; d <= D_NEXT; end
            end
            D_NEXT: begin
                if (left <= 32'd8) begin
                    d <= D_IDLE; g_go <= 1'b0; g_busy <= 1'b0; g2_end <= 1'b1; if (g_size[31]) g_en <= 1'b0;
                end else begin left <= left - 32'd8; src <= src + 21'd1; d <= D_RD; end
            end
            D_PV: ;                                     // (the ring's logic above runs the PVR transfer)
            default: d <= D_IDLE;
        endcase
        if (rst) begin
            d <= D_IDLE; m_rd_req <= 1'b0; w_req <= 1'b0; s_req <= 1'b0;
            pe <= 1'b0; infl <= 2'd0; fpend <= 1'b0; fn <= 4'd0; res <= 4'd0;
`ifdef PV_EARLY
            qn <= 2'd0; sc_act <= 1'b0; sc_skip <= 1'b0; tn <= 3'd0; rq_s <= 1'b0; for (int l = 0; l < 5; l++) begin le_pend[l] <= 6'd0; le_out[l] <= 6'd0; end le_early <= 5'd0; pv_eon <= 1'b0;
`endif
            pv_go <= 1'b0; pv_busy <= 1'b0; g_go <= 1'b0; g_busy <= 1'b0; g_en <= 1'b0; g_dir <= 1'b0;
            sar2s <= '0; tcr2s <= '0; chcr2s <= '0; dmaors <= '0; pv_dsts <= '0; pv_lens <= '0; g_g2as <= '0; g_sh4s <= '0; g_size31 <= 1'b0; g_sizel <= '0;
        end
    end
`ifdef GB_RHOLD
    assign dbg_d = {pv_busy, pv_go, sc_act, qn, tn, d, g_busy, g_go, g_en, chcr2[0], dmaor[0]};
`endif
endmodule
`default_nettype wire

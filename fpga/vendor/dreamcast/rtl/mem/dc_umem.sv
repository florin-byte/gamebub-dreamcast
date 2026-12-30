// Written for the Game Bub port by Florin (florin-byte/gamebub-dreamcast); not part of pocket-dreamcast. Apache-2.0, see LICENSE.
// Unified W9825G6KH-6 SDRAM: 4 banks x 8192 rows x 512 columns x 16 bits.
// 100 MHz, CL3, BL1. S > M > V at command granularity; video aging reserves
// the shared DQ turnaround and a bounded write group. Registered commands precede
// IOB output registers, and returned tags include both pipeline stages (RL=6).
// Main: banks 0/1, bank=A[10], row=A[23:11], col=A[9:1].
// Video: bank 2, physical 64-bit view order, with the 32-bit view permuted below.
// Bank 3: sound 0..2 MiB, BIOS 2..4 MiB, disc ring 4..0x64c000,
// flash 0x700000..0x720000, VMU 0x720000..0x740000, INFO 0x7ff000.
`default_nettype none
`ifndef DC_MHZ
 `define DC_MHZ 100                              // the system clock in MHz, 100 to 150 (docs/macros.md)
`endif

module dc_umem #(
    parameter int T_INIT = 200 * `DC_MHZ,
    parameter int T_REFI = 7 * `DC_MHZ,
    parameter int RL     = 6,
    parameter int V_MAX_AGE = 32,
    parameter int V_GROUP = 8
) (
    input  wire         clk,
    input  wire         rst,
    output logic        ready,
    output logic [15:0] dbg,                    // {state, ready, refresh due, open banks, a sound request held, issued, the M lane's operation}
    // ---- S: the sound RAM
    input  wire         snd_req,
    input  wire         snd_we,
    input  wire  [1:0]  snd_be,
    input  wire  [19:0] snd_addr,
    input  wire  [15:0] snd_wdata,
    output logic        snd_ack,
    output logic [15:0] snd_rdata,
    // ---- M, client A: main RAM, the CPU's
    input  wire         a_rd_req,
    input  wire  [23:3] a_rd_addr,
    input  wire         a_rd_burst,
    input  wire         a_rd_kind,                  // Compatibility input: no stream buffers in this controller.
    output logic        a_rd_ready,
    output logic        a_rd_valid,
    output logic [63:0] a_rd_data,
    output logic        a_rd_last,
    input  wire         a_wr_req,
    input  wire  [23:3] a_wr_addr,
    input  wire  [63:0] a_wr_data,
    input  wire  [7:0]  a_wr_be,
    output logic        a_wr_ready,
    // ---- M, client B: the others
    input  wire         b_rd_req,
    input  wire         b_rd_main,
    input  wire  [23:3] b_rd_addr,
    input  wire         b_rd_burst,
    output logic        b_rd_ready,
    output logic        b_rd_valid,
    output logic [63:0] b_rd_data,
    output logic        b_rd_last,
    input  wire         b_wr_req,
    input  wire         b_wr_main,
    input  wire  [23:3] b_wr_addr,
    input  wire  [63:0] b_wr_data,
    input  wire  [7:0]  b_wr_be,
    output logic        b_wr_ready,
    input  wire         vram_rd_req,
    input  wire  [23:3] vram_rd_addr,
    input  wire         vram_rd_burst,
    input  wire         vram_rd_v32,
    input  wire         vram_rd_long,
`ifdef UM_PRI
 `ifndef UM_PRI_SIM
    input  wire  [1:0]  v_pri,                      // GB-419, a setting: how soon a waiting video word goes ahead of main memory: 0 = V_MAX_AGE / V_GROUP, 1 = 8 clocks / 16 words, 2 or 3 = 4 / 32
 `endif
`endif
    output logic        vram_rd_ready,
    output logic        vram_rd_valid,
    output logic [63:0] vram_rd_data,
    output logic        vram_rd_last,
    input  wire         vram_wr_req,
    input  wire  [23:3] vram_wr_addr,
    input  wire  [63:0] vram_wr_data,
    input  wire  [7:0]  vram_wr_be,
    input  wire         vram_wr_burst,
    input  wire         vram_wr_last,
    input  wire         vram_wr_v32,
    input  wire         vram_wr_long,
    output logic        vram_wr_ready,
    // ---- the pads (registered)
    (* IOB = "TRUE" *) output logic [12:0] pad_a,
    (* IOB = "TRUE" *) output logic [1:0]  pad_ba,
    (* IOB = "TRUE" *) output logic        pad_ras_n, pad_cas_n, pad_we_n, pad_cke,
    (* IOB = "TRUE" *) output logic [1:0]  pad_dqm,
    (* IOB = "TRUE" *) output logic [15:0] pad_dq_o,
    (* IOB = "TRUE" *) output logic        pad_dq_oe,
    input  wire  [15:0] pad_dq_i
);
    localparam logic [2:0] C_NOP = 3'b111, C_ACT = 3'b011, C_RD = 3'b101, C_WR = 3'b100, C_PRE = 3'b010,
                           C_REF = 3'b001, C_MRS = 3'b000;
    // W9825G6KH-6 (datasheet A04, 9.5): tRCD 15, tRP 15, tRAS 42, tRC 60 ns, tRRD and tWR 2 clocks; the refresh as at 100 MHz, 70 ns
    function automatic int clks(input int ns); return (ns * `DC_MHZ + 999) / 1000; endfunction
    localparam logic [3:0] T_RCD = 4'(clks(15)), T_RP = 4'(clks(15)), T_RAS = 4'(clks(42)), T_RC = 4'(clks(60)), T_RRD = 4'd2, T_WRP = 4'd3, T_R2W = 4'd4;
    localparam int         T_RFC = clks(70);

    // ---------------------------------------------------------------------------------------- state of the banks
    logic [3:0]  open;
    logic [12:0] row [4];
    logic [3:0]  ca [4];                        // clocks since the ACTIVATE, the PRECHARGE, the last WRITE of the bank
    logic [3:0]  cp [4];
    logic [3:0]  cw [4];
    logic [3:0]  cr, cact;                      // since a READ (any bank), since an ACTIVATE (any bank)
    function automatic logic [3:0] sat(input logic [3:0] v); return v == 4'hF ? v : v + 4'd1; endfunction
    // the timers' compares, registered: every decision below starts from these (the timers' next values are known a clock ahead)
    logic [3:0]  f_rc;
    logic [3:0]  f_rcd, f_rp;                   // open && ca >= T_RCD, cp >= T_RP of each bank
    logic        f_r2w, f_rrd;                  // cr >= T_R2W, cact >= T_RRD
    // The timers do not see a command until the clock after it (they load from these registers, not from the decision: the
    // decision is the deepest path of the module and the timers and their compares were its longest tail). So in the clock
    // after a command the registered compares of the timer it restarts are stale: the commands' registers below mask them
    // (the masked flags, e_*, are the compares the decisions use, and are the compares of a timer that had loaded at once).
    logic [3:0]  act_q, pre_q, wr_q;            // the command of the last clock: an ACTIVATE, a PRECHARGE (or all), a WRITE, of the bank
    logic        rd_q, acta_q;                  // a READ, an ACTIVATE (any bank)
    // (f_rcd and f_cl hold `open` of the clock before: an ACTIVATE goes out with its bank closed, so both are 0 in the clock after it without act_q's mask;
    //  a bank just closed: every user asks for `open` too)
    logic [3:0]  f_cl;                          // open && ca >= T_RAS && cw >= T_WRP: the bank may be precharged (but for a WRITE of the last clock)
    wire  [3:0]  e_rcd = f_rcd, e_rp = f_rp & ~pre_q, e_cl = f_cl & ~wr_q;
    wire         e_r2w = f_r2w & ~rd_q, e_rrd = f_rrd & ~acta_q;

    // ---------------------------------------------------------------------------------------- the lanes' operations
    logic        s_v, m_v;
    logic        s_we, m_we;
    logic [12:0] s_row, m_row;
    logic [1:0]  m_bank;
    logic [8:0]  s_col, m_col;
    logic [15:0] s_wd, m_wd;
    logic [1:0]  s_dqm, m_dqm;
    logic        taken_s, taken_m;              // the operation goes out in this cycle (set below)

    // ---------------------------------------------------------------------------------------- init, refresh
    typedef enum logic [2:0] { S_POWER, S_REF1, S_REF2, S_MRS, S_RUN } st_t;
    logic [2:0]  ref_n;
    st_t         st;
    logic [14:0] wait_c;                        // clocks left before the next command of the sequence
    logic [10:0] refi_c;                        // (T_REFI is above 1,023 from 147 MHz on)
    logic        ref_due;
    logic        wait_z;                        // wait_c == 0, a register (every command decision starts from it)
    wire         idle_ok = wait_z;
    logic        pwr_z;                         // the power-up wait is over (wait_c == 0), registered: wait_c only counts down in S_POWER
    wire         run_ok  = st == S_RUN && idle_ok;
    wire [3:0]   closable = ~open | e_cl;
    wire         none_open = open == 4'd0;
    wire         all_pre   = &e_rp;

    // ---------------------------------------------------------------------------------------- command choice
    logic        s_rm_q;                                // row[3] == s_row, a register (below, next to the sound lane's request registers)
    wire         s_hit = open[3] && s_rm_q;
    wire         s_cas = run_ok && !ref_due && s_v && s_hit && e_rcd[3] && (!s_we || e_r2w);
    wire         s_pre = run_ok && !ref_due && s_v && open[3] && !s_hit && e_cl[3];
    wire         s_act = run_ok && !ref_due && s_v && !open[3] && e_rp[3] && f_rc[3] && e_rrd;
    // (the open row of the bank asked, by a case: indexed by a variable Quartus made a RAM of the four registers, and its read
    //  was a path of the pads)
    // (the compare against each bank's row in parallel, the bank's pick after it: the row mux was in front of the 13-bit compare in the chain m_hit -> m_cas -> taken_m -> the beat's registers)
    // Compare each possible next request in parallel, then select the one that
    // is loaded. Neither the command grant nor a request mux precedes a row
    // comparator. A closed bank predicts its ACT candidate (S owns bank 3's
    // candidate whenever it is pending); an open bank keeps its actual row.
    wire [12:0] row_candidate [4];
    for (genvar b = 0; b < 4; b++) begin : candidates
        assign row_candidate[b] = open[b] ? row[b] :
            b == 3 && s_v ? s_row : b == 2 ? v_row : m_bank == 2'(b) ? m_row : row[b];
    end
    logic [3:0] m_roweq;
    logic       m_eqv;                          // m_roweq is of the beat in q_m (lane B's reads: its address comes late, the compare is made from q_m a clock after)
    wire [21:0] a_read_map = map(1'b1, a_rd_addr), b_read_map = map(b_rd_main, b_rd_addr);
    wire [3:0] eq_current, eq_posted, eq_a;
    for (genvar b = 0; b < 4; b++) begin : compares
        assign eq_current[b] = row_candidate[b] == m_row;
        assign eq_posted[b] = row_candidate[b] == pf_m[19:7];
        assign eq_a[b] = row_candidate[b] == a_read_map[19:7];
    end
    always_ff @(posedge clk) begin
        m_eqv <= 1'b1;
        if ((!q_run || (taken_m && q_we && !q_more)) && pf_v) m_roweq <= eq_posted;
        else if (!q_run && a_rd_req && a_rd_ready) m_roweq <= eq_a;
        else if (!q_run && b_rd_req && b_rd_ready) begin m_roweq <= '0; m_eqv <= 1'b0; end
        else m_roweq <= eq_current;
    end
    wire         m_hit = open[m_bank] && m_roweq[m_bank];
    wire         m_cas = run_ok && !ref_due && m_v && m_hit && e_rcd[m_bank] && (!m_we || e_r2w);
    wire         m_pre = run_ok && !ref_due && m_v && open[m_bank] && !m_hit && m_eqv && e_cl[m_bank];
    wire         m_act = run_ok && !ref_due && m_v && !open[m_bank] && e_rp[m_bank] && f_rc[m_bank] && e_rrd;
    // A due video word reserves read-to-write turnaround as well as command slots.
    // Sound reads yield during a due video write group and its DQ drain.
`ifdef UM_PRI
 `ifdef UM_PRI_SIM
    wire [1:0] v_pri = `UM_PRI_SIM;
 `endif
    wire        v_due = v_pri == 2'd0 ? v_age >= V_MAX_AGE : v_pri == 2'd1 ? v_age >= 8 : v_age >= 4;
    wire [15:0] v_grp = v_pri == 2'd0 ? 16'(V_GROUP - 1) : v_pri == 2'd1 ? 16'd15 : 16'd31;
`else
    wire        v_due = v_age >= V_MAX_AGE;
    wire [15:0] v_grp = 16'(V_GROUP - 1);
`endif
    wire v_force = v_v && (v_due || v_group != 0);
    wire drain = v_force && v_we;
    // A ready high-priority write must be allowed to drain preceding READs;
    // otherwise a lower-priority read stream can postpone it indefinitely.
    wire s_drain = s_v && s_we;
    wire m_drain = m_v && m_we && !v_force;
    wire v_hit = open[2] && v_rm_q;
    wire v_cas = run_ok && !ref_due && v_v && v_hit && e_rcd[2] && (!v_we || e_r2w) && (v_we || !(s_drain || m_drain));
    wire v_pre = run_ok && !ref_due && v_v && open[2] && !v_hit && e_cl[2];
    wire v_act = run_ok && !ref_due && v_v && !open[2] && e_rp[2] && f_rc[2] && e_rrd;
    wire v_can = v_cas || v_pre || v_act;
    wire g_scas = s_cas && !(v_force && v_we && !s_we);
    wire g_sprep = !g_scas && (s_pre || s_act);
    wire g_v = !g_scas && !g_sprep && v_can && (v_force || !(m_cas || m_pre || m_act));
    wire g_mcas = !g_scas && !g_sprep && !g_v && m_cas && !((drain || s_drain) && !m_we);
    wire g_mprep = !g_scas && !g_sprep && !g_v && !g_mcas && (m_pre || m_act);
    wire taken_v = g_v && v_cas;
    wire         g_rpre = run_ok && ref_due && !none_open && &closable;
    wire         g_rref = run_ok && ref_due && none_open && all_pre;
    assign taken_s = g_scas;
    assign taken_m = g_mcas;

    // the command of this cycle
    logic [2:0]  cmd;
    logic [12:0] cmd_a;
    logic [1:0]  cmd_ba;
    logic [15:0] cmd_wd;
    logic [1:0]  cmd_dqm;
    logic        cmd_wr, cmd_rd, cmd_act, cmd_pre1, cmd_preall, cmd_ref;
    logic [1:0]  cmd_bank;
    always_comb begin
        cmd = C_NOP; cmd_a = '0; cmd_ba = '0; cmd_wd = '0; cmd_dqm = '0;
        cmd_wr = 1'b0; cmd_rd = 1'b0; cmd_act = 1'b0; cmd_pre1 = 1'b0; cmd_preall = 1'b0; cmd_ref = 1'b0; cmd_bank = '0;
        if (idle_ok) case (st)
            S_REF1, S_REF2: begin cmd = C_REF; cmd_ref = 1'b1; end
            S_MRS:  begin cmd = C_MRS; cmd_a = 13'h030; end
            default: ;
        endcase
        if (st == S_POWER && pwr_z) begin cmd = C_PRE; cmd_a = 13'h400; cmd_preall = 1'b1; end
        if (g_scas) begin
            cmd = s_we ? C_WR : C_RD; cmd_ba = 2'd3; cmd_a = {4'b0, s_col}; cmd_wd = s_wd; cmd_dqm = s_dqm;
            cmd_wr = s_we; cmd_rd = !s_we; cmd_bank = 2'd3;
        end else if (g_sprep) begin
            cmd_ba = 2'd3; cmd_bank = 2'd3;
            if (s_pre) begin cmd = C_PRE; cmd_pre1 = 1'b1; end
            else begin cmd = C_ACT; cmd_a = s_row; cmd_act = 1'b1; end
        end else if (g_mcas) begin
            cmd = m_we ? C_WR : C_RD; cmd_ba = m_bank; cmd_a = {4'b0, m_col}; cmd_wd = m_wd; cmd_dqm = m_dqm;
            cmd_wr = m_we; cmd_rd = !m_we; cmd_bank = m_bank;
        end else if (g_mprep) begin
            cmd_ba = m_bank; cmd_bank = m_bank;
            if (m_pre) begin cmd = C_PRE; cmd_pre1 = 1'b1; end
            else begin cmd = C_ACT; cmd_a = m_row; cmd_act = 1'b1; end
        end else if (g_v) begin
            cmd_ba = 2'd2; cmd_bank = 2'd2;
            if (v_cas) begin
                cmd = v_we ? C_WR : C_RD; cmd_a = {4'b0, v_col};
                cmd_wd = v_wd; cmd_dqm = v_dqm; cmd_wr = v_we; cmd_rd = !v_we;
            end else if (v_pre) begin cmd = C_PRE; cmd_pre1 = 1'b1; end
            else begin cmd = C_ACT; cmd_a = v_row; cmd_act = 1'b1; end
        end else if (g_rpre) begin
            cmd = C_PRE; cmd_a = 13'h400; cmd_preall = 1'b1;
        end else if (g_rref) begin
            cmd = C_REF; cmd_ref = 1'b1;
        end
    end

`ifdef VERILATOR
    // (the testbench's view of the command choice)
    logic [13:0] dbg_um /* verilator public_flat_rd */;
    assign dbg_um = {g_v, s_v, m_we, v_we, m_v, v_v, ref_due, cmd_ref || cmd_preall, cmd_act || cmd_pre1, cmd_wr, cmd_rd, g_mcas, g_scas, idle_ok};
`endif
    logic [2:0]  cmd_q;
    logic [12:0] cmd_a_q;
    logic [1:0]  cmd_ba_q, cmd_dqm_q;
    logic [15:0] cmd_wd_q;
    logic        cmd_wr_q;
    // next values of the timers: count, restarting the ones the last clock's command restarted (they load 2, not 1: the clock
    // of the command itself has gone by), and the compares of those values (the same compares as of timers loaded at once)
    logic [3:0]  ca_n [4], cp_n [4], cw_n [4];
    logic [3:0]  cr_n, cact_n;
    always_comb begin
        for (int b = 0; b < 4; b++) begin
            ca_n[b] = act_q[b] ? 4'd2 : sat(ca[b]);
            cp_n[b] = pre_q[b] ? 4'd2 : sat(cp[b]);
            cw_n[b] = wr_q[b]  ? 4'd2 : sat(cw[b]);
        end
        cr_n = rd_q ? 4'd2 : sat(cr);
        cact_n = acta_q ? 4'd2 : sat(cact);
    end
    always_ff @(posedge clk) begin
        for (int b = 0; b < 4; b++) begin
            f_rc[b] <= ca_n[b] >= T_RC; f_rcd[b] <= open[b] && ca_n[b] >= T_RCD; f_rp[b] <= cp_n[b] >= T_RP;
            f_cl[b] <= open[b] && ca_n[b] >= T_RAS && cw_n[b] >= T_WRP;
            ca[b] <= ca_n[b]; cp[b] <= cp_n[b]; cw[b] <= cw_n[b];
            act_q[b] <= cmd_act && cmd_bank == 2'(b);
            pre_q[b] <= (cmd_pre1 && cmd_bank == 2'(b)) || cmd_preall;
            wr_q[b]  <= cmd_wr && cmd_bank == 2'(b);
        end
        f_r2w <= cr_n >= T_R2W; f_rrd <= cact_n >= T_RRD;
        cr <= cr_n; cact <= cact_n;
        rd_q <= cmd_rd; acta_q <= cmd_act;
        if (rst) begin
            f_rc <= '1; f_rcd <= '0; f_cl <= '0; f_rp <= '1; f_r2w <= 1'b1; f_rrd <= 1'b1;
            act_q <= '0; pre_q <= '0; wr_q <= '0; rd_q <= 1'b0; acta_q <= 1'b0;
            for (int b = 0; b < 4; b++) begin ca[b] <= 4'hF; cp[b] <= 4'hF; cw[b] <= 4'hF; end
            cr <= 4'hF; cact <= 4'hF;
        end
    end

    always_ff @(posedge clk) begin
        // the pads
        // (the command goes through a register of its own before the pads: the decision above is several levels, and the pads' registers
        //  sit in the I/O cells -- the extra clock is in RL)
        cmd_q <= cmd; cmd_a_q <= cmd_a; cmd_ba_q <= cmd_ba; cmd_wd_q <= cmd_wd; cmd_wr_q <= cmd_wr; cmd_dqm_q <= cmd_dqm;
        pad_ras_n <= cmd_q[2]; pad_cas_n <= cmd_q[1]; pad_we_n <= cmd_q[0];
        pad_a <= cmd_a_q; pad_ba <= cmd_ba_q;
        pad_dq_o <= cmd_wd_q; pad_dq_oe <= cmd_wr_q; pad_dqm <= cmd_wr_q ? cmd_dqm_q : 2'b00;
        if (wait_c != 15'd0) wait_c <= wait_c - 15'd1;
        wait_z <= wait_c <= 15'd1;                              // (the loads below say 0 for it: they all load a non-zero count)
        pwr_z <= st == S_POWER && wait_c <= 15'd1 && !rst;
        if (refi_c != 11'd0 && st == S_RUN) refi_c <= refi_c - 11'd1;
        if (st == S_RUN && refi_c == 11'd0) ref_due <= 1'b1;
        // a closed bank's row follows its ACTIVATE candidate (an ACTIVATE's address is always that) and stays when the bank opens: the decision is not in front of it
        for (int b = 0; b < 4; b++) if (!open[b]) row[b] <= row_candidate[b];
`ifdef VERILATOR
        if (!rst && cmd_act && cmd_a != row_candidate[cmd_bank]) $error("dc_umem: an ACTIVATE's row is not the candidate");
        if (!rst && m_v && m_bank == 2'd2) $error("dc_umem: lane M on bank 2");
        if (!rst && g_mprep && m_pre && row[m_bank] == m_row) $error("dc_umem: a PRECHARGE of the row asked");
`endif
        if (cmd_act) open[cmd_bank] <= 1'b1;
        if (cmd_pre1) open[cmd_bank] <= 1'b0;
        if (cmd_preall) open <= 4'd0;
        case (st)
            S_POWER: if (pwr_z) begin st <= S_REF1; wait_c <= 15'(T_RP - 1); wait_z <= 1'b0; end
            S_REF1: if (idle_ok) begin st <= S_REF2; ref_n <= 3'd0; wait_c <= 15'(T_RFC - 1); wait_z <= 1'b0; end
            S_REF2: if (idle_ok) begin if (ref_n == 3'd6) st <= S_MRS; ref_n <= ref_n + 3'd1;     // eight refreshes in all before the mode register
                                   wait_c <= 15'(T_RFC - 1); wait_z <= 1'b0; end
            S_MRS:  if (idle_ok) begin st <= S_RUN; wait_c <= 15'd1; wait_z <= 1'b0; refi_c <= 11'(T_REFI); ready <= 1'b1; end
            default: ;
        endcase
        if (g_rref) begin ref_due <= 1'b0; refi_c <= 11'(T_REFI); wait_c <= 15'(T_RFC - 1); wait_z <= 1'b0; end
        if (rst) begin
            st <= S_POWER; wait_c <= 15'(T_INIT); wait_z <= 1'b0; open <= 4'd0; ready <= 1'b0; ref_due <= 1'b0; refi_c <= 11'(T_REFI);
            cmd_q <= C_NOP; cmd_wr_q <= 1'b0;
            pad_cke <= 1'b1; pad_ras_n <= 1'b1; pad_cas_n <= 1'b1; pad_we_n <= 1'b1; pad_dq_oe <= 1'b0; pad_dqm <= 2'b11;
        end
    end

    // ---------------------------------------------------------------------------------------- lane S: the sound RAM
    // The request is taken into registers first (a clock): the sound block's request is the output of its arbitration, a
    // path of several levels, and the decision below also reads the open rows.
    logic s_busy, s_wack;                       // issued and not answered; a write's answer is a clock after it goes out
    assign dbg = {st, ready, ref_due, open, s_have, s_busy, m_v, s_v, 3'd0};
    logic s_have, s_we_q;
    logic [1:0]  s_be_q;
    logic [19:0] s_addr_q;
    logic [15:0] s_wd_q;
    wire  s_take = snd_req && !s_have && !s_busy && ready;
    always_ff @(posedge clk) begin
        if (s_take) begin s_have <= 1'b1; s_we_q <= snd_we; s_be_q <= snd_be; s_addr_q <= snd_addr; s_wd_q <= snd_wdata; end
        if (taken_s) s_have <= 1'b0;
        if (rst) s_have <= 1'b0;
    end
    assign s_v   = s_have;
    // (row[3] == s_row as a register: its next value from the next values of both; the compare was in front of the whole decision)
    wire [12:0] row3_n = row_candidate[3];
    wire [12:0] srow_n = s_take ? {2'b00, snd_addr[19:9]} : s_row;
    always_ff @(posedge clk) s_rm_q <= row3_n == srow_n;
    assign s_we  = s_we_q;
    assign s_row = {2'b00, s_addr_q[19:9]};
    assign s_col = s_addr_q[8:0];
    assign s_wd  = s_wd_q;
    assign s_dqm = ~s_be_q;

    // ---------------------------------------------------------------------------------------- lane M: the beats
    function automatic logic [21:0] map(input logic main, input logic [23:3] a);      // {bank, row, column of the beat}
        logic [22:0] x;
        x = a[23] ? {1'b1, a[21:3], 3'b000} :
            a[23:21] == 3'b000 ? {2'b01, a[20:3], 3'b000} : {3'b111, a[19:3], 3'b000};
        return main ? {1'b0, a[10], a[23:11], a[9:3]} : {2'd3, x[22:10], x[9:3]};
    endfunction
    // a write beat waits in pf until the expander has room
    logic        pf_v, pf_cl;
    logic [21:0] pf_m;
    logic [63:0] pf_d;
    logic [7:0]  pf_be;
    // the beat being turned into four words
    logic        q_run, q_we, q_cl;
    logic [21:0] q_m;                           // {bank, row, column of the beat (7 bits)}
    logic [1:0]  q_h, q_nb;                     // the word, the beats left after this one
    logic [63:0] q_d;
    logic [7:0]  q_be;
    logic        last_b;
    assign m_v    = q_run;
    assign m_we   = q_we;
    assign m_bank = q_m[21:20];
    assign m_row  = q_m[19:7];
    assign m_col  = {q_m[6:0], q_h};
    assign m_wd   = q_d[{q_h, 4'b0} +: 16];
    assign m_dqm  = ~q_be[{q_h, 1'b0} +: 2];

    wire         rd_free = ready && !q_run && !pf_v;
    wire         a_sel   = a_rd_req && (!b_rd_req || last_b);
    assign a_rd_ready = rd_free && a_sel;
    assign b_rd_ready = rd_free && b_rd_req && !a_sel;
    assign a_wr_ready = !pf_v && ready;
    assign b_wr_ready = !pf_v && ready && !a_wr_req && !a_rd_req;     // (a stream of B's writes must not hold A's reads)
    wire         a_wr_in = a_wr_req && a_wr_ready;
    wire         b_wr_in = b_wr_req && b_wr_ready;

    // ---------------------------------------------------------------------------------------- read data back
    (* IOB = "TRUE" *) logic [15:0] dq_q;
    logic [63:0] asm;
    // a tag: bit 7 video, bit 6 valid, bit 5 lane M, bit 4 client B, bits 3:2 word, bit 1 last beat
    logic [7:0]  tg [RL];
    wire  [7:0]  t_new = g_scas && !s_we ? 8'b01000000 :
                         g_mcas && !m_we ? {1'b0, 1'b1, 1'b1, q_cl, q_h, q_nb == 2'd0, 1'b0} :
                         taken_v && !v_we ? {1'b1, 1'b1, 1'b0, 1'b0, v_h, v_last, 1'b0} : 8'd0;
    wire  [7:0]  t_out = tg[RL-1];
    always_ff @(posedge clk) begin
        dq_q <= pad_dq_i;
        tg[0] <= t_new;
        for (int i = 1; i < RL; i++) tg[i] <= tg[i-1];
        if (!t_out[7] && t_out[6] && t_out[5] && t_out[3:2] != 2'd3) asm[{t_out[3:2], 4'b0} +: 16] <= dq_q;
        a_rd_valid <= !t_out[7] && t_out[6] && t_out[5] && !t_out[4] && t_out[3:2] == 2'd3;
        b_rd_valid <= !t_out[7] && t_out[6] && t_out[5] && t_out[4] && t_out[3:2] == 2'd3;
        a_rd_last  <= t_out[1];
        b_rd_last  <= t_out[1];
        a_rd_data  <= {dq_q, asm[47:0]};
        b_rd_data  <= {dq_q, asm[47:0]};
        vram_rd_valid <= t_out[7] && t_out[6] && t_out[3:2] == 2'd3;
        vram_rd_last <= t_out[1];
        vram_rd_data <= {dq_q, v_asm[47:0]};
        if (t_out[7] && t_out[6] && t_out[3:2] != 2'd3)
            v_asm[{t_out[3:2], 4'b0} +: 16] <= dq_q;
        s_wack <= taken_s && s_we;
        if (taken_s) s_busy <= 1'b1;
        if (snd_ack) s_busy <= 1'b0;
        if (rst) begin
            for (int i = 0; i < RL; i++) tg[i] <= 8'd0;
            vram_rd_valid <= 1'b0;
            s_busy <= 1'b0; s_wack <= 1'b0; a_rd_valid <= 1'b0; b_rd_valid <= 1'b0;
        end
    end
    // The sound block's answer and word leave through registers of their own (a clock later than the pads' register has them): dq_q
    // fed the whole sound block (the channels, the CPU's register file and instruction register) as well as the other lane: -0.96 ns in a
    // whole-system fit, all of it wire. A sound access is one clock slower.
    logic        snd_ack_q;
    logic [15:0] snd_rdata_q;
    always_ff @(posedge clk) begin
        snd_ack_q   <= (s_wack || (!t_out[7] && t_out[6] && !t_out[5])) && !rst;
        snd_rdata_q <= dq_q;
    end
    assign snd_ack   = snd_ack_q;
    assign snd_rdata = snd_rdata_q;

    // ---------------------------------------------------------------------------------------- the expander
    // A write beat is only as long as its words with byte enables: a 32-bit store takes two clocks of the data bus, a byte one (the four words of an
    // all-enabled beat, a store-queue beat, take four). The words with no byte enable are skipped (no WRITE command: the chip keeps them).
    wire  [3:0]  q_wv = {|q_be[7:6], |q_be[5:4], |q_be[3:2], |q_be[1:0]};          // the beat's words with a byte enable
    wire  [3:0]  pf_wv = {|pf_be[7:6], |pf_be[5:4], |pf_be[3:2], |pf_be[1:0]};
    wire  [3:0]  q_after = q_wv & ~((4'd2 << q_h) - 4'd1);                          // ... after the current word
    wire         q_more = |q_after;
    wire  [1:0]  q_next = q_after[0] ? 2'd0 : q_after[1] ? 2'd1 : q_after[2] ? 2'd2 : 2'd3;
    wire  [1:0]  pf_first = pf_wv[0] ? 2'd0 : pf_wv[1] ? 2'd1 : pf_wv[2] ? 2'd2 : 2'd3;     // (a beat with no byte enable at all sends word 3: one clock, no change)
    task automatic load_write();
        q_run <= 1'b1; q_we <= 1'b1; q_cl <= pf_cl; q_m <= pf_m; q_d <= pf_d; q_be <= pf_be; q_h <= pf_first; pf_v <= 1'b0;
    endtask
    always_ff @(posedge clk) begin
        // a write beat is taken into pf
        if (a_wr_in) begin pf_v <= 1'b1; pf_cl <= 1'b0; pf_m <= map(1'b1, a_wr_addr); pf_d <= a_wr_data; pf_be <= a_wr_be; end
        else if (b_wr_in) begin pf_v <= 1'b1; pf_cl <= 1'b1; pf_m <= map(b_wr_main, b_wr_addr); pf_d <= b_wr_data; pf_be <= b_wr_be; end
        // the expander
        if (!q_run) begin
            if (pf_v) load_write();
            else if (a_rd_req && a_rd_ready) begin
                q_run <= 1'b1; q_we <= 1'b0; q_cl <= 1'b0; q_m <= map(1'b1, a_rd_addr); q_h <= 2'd0; q_nb <= a_rd_burst ? 2'd3 : 2'd0; last_b <= 1'b0;
            end else if (b_rd_req && b_rd_ready) begin
                q_run <= 1'b1; q_we <= 1'b0; q_cl <= 1'b1; q_m <= map(b_rd_main, b_rd_addr); q_h <= 2'd0; q_nb <= b_rd_burst ? 2'd3 : 2'd0; last_b <= 1'b1;
            end
        end else if (taken_m) begin
            if (q_we) begin
                if (q_more) q_h <= q_next;
                else if (pf_v) load_write(); else q_run <= 1'b0;
            end else begin
                q_h <= q_h + 2'd1;
                if (q_h == 2'd3) begin
                    if (q_nb != 2'd0) begin
                        q_nb <= q_nb - 2'd1; q_m[1:0] <= q_m[1:0] + 2'd1;     // (the line's beats wrap: a read may start at the beat it needs first)
                    end else q_run <= 1'b0;
                end
            end
        end
        if (rst) begin q_run <= 1'b0; pf_v <= 1'b0; last_b <= 1'b0; end
    end
    // ---------------------------------------------------------------------------------------- video lane
`ifdef UM_VPOST
    // Two buffers of 16 beats: one is written to the chip (v_rs), the other collects the next job (p_cs) and waits,
    // posted (p_v), for the lane. Reads wait until nothing is posted or collecting: the order of the port is kept.
    logic [63:0] v_buf [32];                    // {buffer, slot}
    logic [7:0]  v_be  [32];
    logic [15:0] v_slots, p_slots;
    logic        v_busy, v_run, v_we, v_v32, v_rs;
    logic        p_cs, p_act, p_v, p_v32, p_long, p_i2;
    logic [22:0] v_base, p_base;
    logic [7:0]  v_words, p_words;
    logic [6:0]  v_i;
    logic [47:0] v_asm;
    logic [15:0] v_age, v_group;
    wire v_v = v_run;
    wire [1:0]  v_h = v_i[1:0];
    wire v_last = {1'b0, v_i} == v_words - 8'd1;
    wire [22:0] v_logical = v_base + {15'd0, v_i, 1'b0};
    wire [22:0] v_phys = v_v32 ? {v_logical[21:2], v_logical[22], v_logical[1:0]} : v_logical;
    wire [12:0] v_row = v_phys[22:10];
    wire [8:0]  v_col = v_phys[9:1];
    wire [4:0]  v_ra  = {v_rs, v_i[5:2]};
    wire [63:0] v_rq  = v_buf[v_ra];
    wire [7:0]  v_rbe = v_be[v_ra];
    wire [15:0] v_wd  = v_rq[{v_h, 4'b0} +: 16];
    wire [1:0]  v_dqm = v_slots[v_i[5:2]] ? ~v_rbe[{v_h, 1'b0} +: 2] : 2'b11;
    logic v_rm_q;
    wire v_prom = p_v && !v_busy;               // registers only: the posted job takes the lane
    assign vram_wr_ready = ready && !p_v;
    assign vram_rd_ready = ready && !v_busy && !vram_wr_req && !p_v && !p_act;
    wire v_wrin = vram_wr_req && vram_wr_ready;
    wire v_rdin = vram_rd_req && vram_rd_ready;
    wire [3:0] w_slot = vram_wr_burst ? ((p_act ? p_long : vram_wr_long) ? vram_wr_addr[6:3] : {2'd0, vram_wr_addr[4:3]}) : 4'd0;

    function automatic logic [22:0] v_start(input logic [23:3] a, input logic burst, lng, v32);
        if (!burst) return {a[22:3], 3'b000};
        if (lng && !v32) return {a[22:7], 7'd0};
        if (lng && v32 && !a[3]) return {a[22:8], 8'd0};
        return {a[22:5], 5'd0};
    endfunction
    logic [22:0] v_base_next, v_phys_next;
    logic        v_n32;
    always_comb begin
        v_base_next = v_base; v_n32 = v_v32;
        if (v_rdin) begin v_base_next = v_start(vram_rd_addr, vram_rd_burst, vram_rd_long, vram_rd_v32); v_n32 = vram_rd_v32; end
        if (v_prom) begin v_base_next = p_base; v_n32 = p_v32; end          // (never with v_rdin: a read wants !p_v)
        v_phys_next = v_n32 ? {v_base_next[21:2], v_base_next[22], v_base_next[1:0]} : v_base_next;
    end
    always_ff @(posedge clk) if (v_wrin) begin v_buf[{p_cs, w_slot}] <= vram_wr_data; v_be[{p_cs, w_slot}] <= vram_wr_be; end
    always_ff @(posedge clk) begin
        v_rm_q <= row_candidate[2] == v_phys_next[22:10];
        if (!v_v || taken_v) v_age <= 0;
        else if (v_age != 16'hffff) v_age <= v_age + 1'b1;
        if (!v_v) v_group <= 0;
        else if (taken_v) begin
            if (v_group != 0) v_group <= v_group - 1'b1;
            else if (v_force) v_group <= v_grp;
        end
        // ---- the collecting side
        if (v_wrin) begin
            if (!p_act) begin
                p_slots <= 16'b1 << w_slot; p_v32 <= vram_wr_v32; p_long <= vram_wr_long;
                p_base  <= vram_wr_burst && vram_wr_long ? {vram_wr_addr[22:7], 7'd0} :
                           v_start(vram_wr_addr, vram_wr_burst, 1'b0, vram_wr_v32);
                p_i2    <= !vram_wr_burst && vram_wr_be[3:0] == 4'd0 && vram_wr_be[7:4] != 4'd0;
                p_words <= vram_wr_burst ? (vram_wr_long ? 8'd64 : 8'd16) : vram_wr_be[7:4] == 4'd0 ? 8'd2 : 8'd4;
            end else p_slots[w_slot] <= 1'b1;
            p_act <= vram_wr_burst && !vram_wr_last;
            if (!vram_wr_burst || vram_wr_last) p_v <= 1'b1;
        end
        // ---- the posted job takes the lane (never in a clock with v_wrin: that wants !p_v)
        if (v_prom) begin
            p_v <= 1'b0; p_cs <= ~p_cs; v_rs <= p_cs;
            v_busy <= 1'b1; v_run <= 1'b1; v_we <= 1'b1; v_v32 <= p_v32;
            v_base <= p_base; v_i <= p_i2 ? 7'd2 : 7'd0; v_words <= p_words; v_slots <= p_slots;
        end
        if (v_rdin) begin
            v_busy <= 1'b1; v_run <= 1'b1; v_we <= 1'b0; v_v32 <= vram_rd_v32;
            v_base <= v_base_next; v_i <= 0;
            v_words <= !vram_rd_burst ? 8'd4 : !vram_rd_long ? 8'd16 :
                       !vram_rd_v32 ? 8'd64 : vram_rd_addr[3] ? 8'd48 : 8'd128;
        end
        if (taken_v) begin
            v_i <= v_i + 1'b1;
            if (v_last) begin v_run <= 1'b0; if (v_we) v_busy <= 1'b0; end
        end
        if (vram_rd_valid && vram_rd_last) v_busy <= 1'b0;
        if (rst) begin
            v_busy <= 1'b0; v_run <= 1'b0; v_slots <= 0; p_slots <= 0; v_rs <= 1'b0;
            p_cs <= 1'b0; p_act <= 1'b0; p_v <= 1'b0; v_age <= 0; v_group <= 0;
        end
    end
`else
    // Up to sixteen posted write beats. A burst can populate arbitrary slots;
    // untouched slots keep both byte masks clear, as in dc_vmem's j_sv.
    logic [63:0] v_buf [16];
    logic [7:0] v_be [16];
    logic [15:0] v_slots;
    logic v_busy, v_collect, v_run, v_we, v_v32, v_long;
    logic [22:0] v_base;
    logic [7:0] v_words;
    logic [6:0] v_i;
    logic [47:0] v_asm;
    logic [15:0] v_age, v_group;
    wire v_v = v_run;
    wire [1:0] v_h = v_i[1:0];
    wire v_last = {1'b0, v_i} == v_words - 8'd1;
    wire [22:0] v_logical = v_base + {15'd0, v_i, 1'b0};
    wire [22:0] v_phys = v_v32 ? {v_logical[21:2], v_logical[22], v_logical[1:0]} : v_logical;
    wire [12:0] v_row = v_phys[22:10];
    wire [8:0] v_col = v_phys[9:1];
    wire [15:0] v_wd = v_buf[v_i[5:2]][{v_h, 4'b0} +: 16];
    wire [1:0] v_dqm = v_slots[v_i[5:2]] ? ~v_be[v_i[5:2]][{v_h, 1'b0} +: 2] : 2'b11;
    logic v_rm_q;
    wire v_wrin = vram_wr_req && vram_wr_ready;
    wire v_rdin = vram_rd_req && vram_rd_ready;
    assign vram_wr_ready = ready && (!v_busy || v_collect);
    assign vram_rd_ready = ready && !v_busy && !vram_wr_req;

    function automatic logic [22:0] v_start(input logic [23:3] a, input logic burst, lng, v32);
        if (!burst) return {a[22:3], 3'b000};
        if (lng && !v32) return {a[22:7], 7'd0};
        if (lng && v32 && !a[3]) return {a[22:8], 8'd0};
        return {a[22:5], 5'd0};
    endfunction
    logic [22:0] v_base_next, v_phys_next;
    always_comb begin
        v_base_next = v_base;
        if (v_rdin) v_base_next = v_start(vram_rd_addr, vram_rd_burst, vram_rd_long, vram_rd_v32);
        // (a long write is a 128-byte block; only a long read of the 32-bit view is a 256-byte one)
        if (v_wrin && !v_busy) v_base_next = vram_wr_burst && vram_wr_long ? {vram_wr_addr[22:7], 7'd0} :
                                             v_start(vram_wr_addr, vram_wr_burst, 1'b0, vram_wr_v32);
        v_phys_next = (v_rdin ? vram_rd_v32 : v_wrin && !v_busy ? vram_wr_v32 : v_v32) ?
                     {v_base_next[21:2], v_base_next[22], v_base_next[1:0]} : v_base_next;
    end
    always_ff @(posedge clk) begin
        v_rm_q <= row_candidate[2] == v_phys_next[22:10];
        if (!v_v || taken_v) v_age <= 0;
        else if (v_age != 16'hffff) v_age <= v_age + 1'b1;
        // (reads too: one aged word at a time would make a 128-word read last V_MAX_AGE * 128 clocks under full load)
        if (!v_v) v_group <= 0;
        else if (taken_v) begin
            if (v_group != 0) v_group <= v_group - 1'b1;
            else if (v_force) v_group <= v_grp;
        end
        if (v_wrin) begin
            logic [3:0] slot;
            slot = vram_wr_burst ? ((v_busy ? v_long : vram_wr_long) ? vram_wr_addr[6:3] : {2'd0, vram_wr_addr[4:3]}) : 4'd0;
            v_buf[slot] <= vram_wr_data; v_be[slot] <= vram_wr_be;
            if (!v_busy) begin
                v_slots <= 16'b1 << slot;
                v_busy <= 1'b1; v_we <= 1'b1; v_v32 <= vram_wr_v32; v_long <= vram_wr_long;
                v_base <= v_base_next;
                // (a single beat skips a half with no byte to write: the lists' words come one half at a time)
                v_i <= !vram_wr_burst && vram_wr_be[3:0] == 4'd0 && vram_wr_be[7:4] != 4'd0 ? 7'd2 : 7'd0;
                v_words <= vram_wr_burst ? (vram_wr_long ? 8'd64 : 8'd16) : vram_wr_be[7:4] == 4'd0 ? 8'd2 : 8'd4;
            end else v_slots[slot] <= 1'b1;
            v_collect <= vram_wr_burst && !vram_wr_last;
            if (!vram_wr_burst || vram_wr_last) v_run <= 1'b1;
        end
        if (v_rdin) begin
            v_busy <= 1'b1; v_run <= 1'b1; v_we <= 1'b0; v_v32 <= vram_rd_v32;
            v_base <= v_base_next; v_i <= 0;
            v_words <= !vram_rd_burst ? 8'd4 : !vram_rd_long ? 8'd16 :
                       !vram_rd_v32 ? 8'd64 : vram_rd_addr[3] ? 8'd48 : 8'd128;
        end
        if (taken_v) begin
            v_i <= v_i + 1'b1;
            if (v_last) begin v_run <= 1'b0; if (v_we) v_busy <= 1'b0; end
        end
        if (vram_rd_valid && vram_rd_last) v_busy <= 1'b0;
        if (rst) begin
            v_busy <= 1'b0; v_collect <= 1'b0; v_run <= 1'b0; v_slots <= 0;
            v_age <= 0; v_group <= 0;
        end
    end
`endif
endmodule
`default_nettype wire

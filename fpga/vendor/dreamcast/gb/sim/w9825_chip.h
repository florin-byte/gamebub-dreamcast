// W9825G6KH-6: 32 MiB, 9 column bits, CL3 at 100 MHz.
// Datasheet limits: tRCD=2, tRP=2, tRAS=5, tRC=6, tRRD=2, tWR=2, tRFC=7.
// Refresh: 8192 commands / 64 ms, maximum command interval 781 clocks.
#pragma once
#include <cstdint>
#include <cstdio>
#include <vector>

struct W9825Chip {
    std::vector<uint16_t> mem = std::vector<uint16_t>(1u << 24, 0);
    int rows[4] = {}; bool opened[4] = {};
    long t_act[4], t_pre[4], t_wr[4], t_ref = -1000, t_actany = -1000, t_mrs = -1000, t_lastref = 0, t_read = -1000;
    bool mode_set = false;
    uint16_t rd_v[16]; long rd_c[16]; int rd_b[16];
    long n_act = 0, n_pre = 0, n_rd = 0, n_wr = 0, n_ref = 0, errors = 0;
    W9825Chip() { for (int i = 0; i < 16; i++) rd_c[i] = -1; for (int b = 0; b < 4; b++) t_act[b] = t_pre[b] = t_wr[b] = -1000; }
    static uint32_t key(int ba, int row, int col) { return (uint32_t)ba << 22 | (uint32_t)row << 9 | (col & 0x1ff); }
    // Logical byte addresses, independently transcribed from dc_umem.sv's map.
    static uint32_t k_main(uint32_t a) { return key((a >> 10) & 1, (a >> 11) & 8191, (a >> 1) & 511); }
    static uint32_t k_snd(uint32_t h) { return key(3, h >> 9, h & 511); }
    static uint32_t k_aux(uint32_t a) {
        uint32_t x = (a & 0x800000) ? 0x400000 | (a & 0x3fffff) :
                     a < 0x200000 ? 0x200000 | a : 0x700000 | (a & 0xfffff);
        return key(3, x >> 10, (x >> 1) & 511);
    }
    // Input is the logical 32-bit video view; bank 2 stores the 64-bit view.
    static uint32_t k_video(uint32_t a) {
        uint32_t x = ((a & 0x3ffffc) << 1) | ((a >> 20) & 4) | (a & 3);
        return key(2, x >> 10, (x >> 1) & 511);
    }
    uint8_t rd8(uint32_t k, uint32_t a) const { return mem[k] >> (8 * (a & 1)); }
    void wr8(uint32_t k, uint32_t a, uint8_t v) {
        uint16_t &w = mem[k]; unsigned sh = 8 * (a & 1);
        w = (w & ~(255u << sh)) | (uint16_t(v) << sh);
    }
    uint8_t rd8_main(uint32_t a) const { return rd8(k_main(a), a); }
    uint8_t rd8_aux(uint32_t a) const { return rd8(k_aux(a), a); }
    uint8_t rd8_video(uint32_t a) const { return rd8(k_video(a), a); }
    void wr8_aux(uint32_t a, uint8_t v) { wr8(k_aux(a), a, v); }
    void wr8_main(uint32_t a, uint8_t v) { wr8(k_main(a), a, v); }
    void wr8_video(uint32_t a, uint8_t v) { wr8(k_video(a), a, v); }
    // CL3 model with programmable BL1/2/4/8, sequential/interleaved order,
    // programmed or single-location writes, READ replacement and BURST STOP.
    // Auto-precharge and clock suspend are rejected rather than approximated.
    int burst_length = 1;
    bool interleaved = false, write_single = false;
    int read_left = 0, read_index = 0, read_bank = 0, read_row = 0, read_col = 0;
    int write_left = 0, write_index = 0, write_bank = 0, write_row = 0, write_col = 0;
    int dqm_1 = 0, dqm_2 = 0;
    long n_read_words = 0, n_write_words = 0;
    int burst_col(int base, int index) const {
        int mask = burst_length - 1;
        return (base & ~mask) | (interleaved ? (base ^ index) & mask : (base + index) & mask);
    }
    template <class F> void step(long cyc, bool cke, int ras_n, int cas_n, int we_n, int ba, int a, int dqm, bool oe, uint16_t dq_o, uint16_t &dq_i, F err)
    {
#ifndef DC_MHZ
#define DC_MHZ 100
#endif
        // the datasheet's limits (-6, A04 9.5) in clocks of DC_MHZ
        auto ck = [](long ns) { return (ns * DC_MHZ + 999) / 1000; };
        static const long N_RCD = ck(15), N_RP = ck(15), N_RAS = ck(42), N_RC = ck(60), N_RFC = ck(60), N_RRD = 2, N_WR = 2, N_MRD = 2, N_REFI = 7810L * DC_MHZ / 1000;
        auto E = [&](const char *m) { err(m); errors++; };
        // Read DQM has two clocks of latency; write DQM is immediate.
        bool driving = false;
        dq_i = 0xDEAD ^ (uint16_t)cyc;
        for (int i = 0; i < 16; i++) if (rd_c[i] == cyc && dqm_2 != 3) {
            uint16_t mask = (dqm_2 & 1 ? 0 : 0x00ff) | (dqm_2 & 2 ? 0 : 0xff00);
            dq_i = (dq_i & ~mask) | (rd_v[i] & mask);
            driving = true;
        }
        if (driving && oe) E("DQ contention");
        dqm_2 = dqm_1; dqm_1 = dqm;
        if (!cke) { E("clock suspend is outside this model"); return; }
        int c = ras_n << 2 | cas_n << 1 | we_n;
        if (c != 7 && cyc - t_ref < N_RFC) E("command inside tRFC");
        if (c != 7 && c != 0 && c != 1 && c != 2 && !mode_set) E("command before the mode register");
        if (c != 7 && mode_set && cyc - t_mrs < N_MRD) E("command inside tMRD");
        // READ replaces the old read after CL clocks. Scheduling one word
        // per command clock naturally preserves the already queued CL tail.
        if (c == 5 || c == 6) read_left = 0;
        if (c == 4 || c == 5 || c == 6 || (c == 2 && ((a & 0x400) || ba == write_bank))) write_left = 0;
        switch (c) {
        case 3:
            if (opened[ba]) E("ACT to an open bank");
            if (cyc - t_pre[ba] < N_RP) E("tRP before ACT");
            if (cyc - t_actany < N_RRD) E("tRRD");
            if (cyc - t_act[ba] < N_RC) E("tRC");
            opened[ba] = true; rows[ba] = a; t_act[ba] = cyc; t_actany = cyc; n_act++; break;
        case 2:
            for (int b = 0; b < 4; b++) if ((a & 0x400) || b == ba) {
                if (opened[b] && cyc - t_act[b] < N_RAS) E("tRAS");
                if (opened[b] && cyc - t_wr[b] < N_WR) E("tWR");
                if (read_left && read_bank == b) E("PRECHARGE cuts an active burst short");
                for (int i = 0; i < 16; i++) if (rd_c[i] >= cyc + 3 && rd_b[i] == b) E("PRECHARGE cuts a read short");
                opened[b] = false; t_pre[b] = cyc;
            }
            n_pre++; break;
        case 4:
            if (cyc - t_read < 4) E("read-to-write turnaround");
            if (!opened[ba]) E("WRITE to a closed bank");
            if (cyc - t_act[ba] < N_RCD) E("tRCD (write)");
            if (a & ~0x1ff) E("auto-precharge or invalid WRITE column is unsupported");
            if (read_left) E("WRITE before read burst termination");
            write_left = write_single ? 1 : burst_length;
            write_bank = ba; write_row = rows[ba]; write_col = a & 511; write_index = 0;
            n_wr++; break;
        case 5:
            if (!opened[ba]) E("READ from a closed bank");
            if (cyc - t_act[ba] < N_RCD) E("tRCD (read)");
            if (oe) E("READ while DQ driven");
            if (a & ~0x1ff) E("auto-precharge or invalid READ column is unsupported");
            read_left = burst_length; read_index = 0;
            read_bank = ba; read_row = rows[ba]; read_col = a & 511;
            n_rd++; break;
        case 1:
            for (int b = 0; b < 4; b++) {
                if (opened[b]) E("REF with a bank open");
                if (cyc - t_pre[b] < N_RP) E("REF inside tRP");
            }
            if (mode_set && cyc - t_lastref > N_REFI) E("refresh interval over 7.81 us");
            t_ref = cyc; t_lastref = cyc; n_ref++; break;
        case 0: {
            for (int b = 0; b < 4; b++) if (opened[b]) E("MRS with a bank open");
            if ((a & ~0x20b) != 0x030 || (a & 7) > 3) E("unsupported mode register (requires CL3, BL1/2/4/8)");
            burst_length = 1 << (a & 3); interleaved = a & 8; write_single = a & 0x200;
            mode_set = true; t_mrs = cyc; break;
        }
        default: break;
        }
        if (read_left) {
            int slot = (cyc + 3) & 15;
            rd_c[slot] = cyc + 3; rd_b[slot] = read_bank;
            rd_v[slot] = mem[key(read_bank, read_row, burst_col(read_col, read_index))];
            read_index++; read_left--; t_read = cyc; n_read_words++;
        }
        if (write_left) {
            if (!oe) E("WRITE burst without DQ driven");
            uint16_t &v = mem[key(write_bank, write_row, burst_col(write_col, write_index))];
            if (!(dqm & 1)) v = (v & 0xff00) | (dq_o & 0x00ff);
            if (!(dqm & 2)) v = (v & 0x00ff) | (dq_o & 0xff00);
            t_wr[write_bank] = cyc; write_index++; write_left--; n_write_words++;
        } else if (oe) E("DQ driven outside a WRITE burst");
        if (mode_set && n_ref > 0 && cyc - t_lastref > N_REFI) { E("no refresh for 7.81 us"); t_lastref = cyc; }
    }
};

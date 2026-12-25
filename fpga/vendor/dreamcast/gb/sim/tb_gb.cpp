// tb_gb.cpp : dc_gb_top with the W9825 chip model on its pads, driven as the Retro Bub firmware drives a core (GB-419).
//   tb_gb <boot.bin> <flash.bin> <clocks of 150 MHz> [picture.ppm] [disc dir] : loads both files through HostV0 writes, reads words back, SETUP_COMPLETE,
//   CORE_RUN, sets the clock, then runs and prints the diagnostic registers. PASS needs the read-back, the CPU running and frames.
#include "Vdc_gb_top.h"
#include "verilated.h"
#include "w9825_chip.h"
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>
static Vdc_gb_top t;
static W9825Chip chip;
static long cyc = 0, model_errors = 0;
static bool sys_phase = false, run_started = false;
static long bank_wr[4] = {};
// the core's picture: the pixels of vid_ce && vid_de, a line from each rising vid_hs, a frame from each rising vid_vs; the last whole frame is kept
static std::vector<uint32_t> cur, last; static int cur_w = 0, cur_h = 0, last_w = 0, last_h = 0, line_px = 0; static bool hs_q = false, vs_q = false;
static long frames_seen = 0, nonblack_last = 0;
static void video() {
    if (!t.vid_ce) return;
    if (t.vid_hs && !hs_q) { if (line_px) { if (line_px > cur_w) cur_w = line_px; cur_h++; } line_px = 0; }
    if (t.vid_vs && !vs_q) {
        if (cur_h > 0) { last = cur; last_w = cur_w; last_h = cur_h; frames_seen++;
            nonblack_last = 0; for (auto v : last) if (v & 0xFFFFFF) nonblack_last++; }
        cur.assign(1024 * 640, 0); cur_w = cur_h = 0; line_px = 0;
    }
    hs_q = t.vid_hs; vs_q = t.vid_vs;
    if (t.vid_de) { if (cur.empty()) cur.assign(1024 * 640, 0); if (line_px < 1024 && cur_h < 640) cur[cur_h * 1024 + line_px] = t.vid_rgb; line_px++; }
}
static void save_ppm(const char *path) {
    FILE *f = std::fopen(path, "wb"); if (!f) return;
    std::fprintf(f, "P6 %d %d 255\n", last_w, last_h);
    for (int y = 0; y < last_h; y++) for (int x = 0; x < last_w; x++) { uint32_t v = last[y * 1024 + x]; uint8_t c[3] = {(uint8_t)(v >> 16), (uint8_t)(v >> 8), (uint8_t)v}; std::fwrite(c, 1, 3, f); }
    std::fclose(f);
}
// one clock of 150 MHz; clk_sys rises on every second one
static void tick() {
    t.clk = 1; t.clk_sdram = 1;
    sys_phase = !sys_phase;
    if (sys_phase) t.clk_sys = 1;
    t.eval();
    uint16_t in = 0;
    static bool cke_seen = false; cke_seen |= t.sdram_cke;
    int cmd = t.sdram_ras_n * 4 + t.sdram_cas_n * 2 + t.sdram_we_n;
    if (cke_seen && cmd == 4 && run_started) bank_wr[t.sdram_ba]++;
    if (cke_seen) chip.step(cyc, t.sdram_cke, t.sdram_ras_n, t.sdram_cas_n, t.sdram_we_n, t.sdram_ba, t.sdram_a, t.sdram_dqm,
              t.sdram_dq_oe, t.sdram_dq_out, in, [](const char *s) { if (model_errors++ < 5) std::printf("model cycle %ld: %s\n", cyc, s); });
    t.sdram_dq_in = in;
    video();
    t.clk = 0; t.clk_sdram = 0;
    if (!sys_phase) t.clk_sys = 0;
    t.eval();
    cyc++;
}
static void sys_tick() { do tick(); while (sys_phase); tick(); }   // to the next rising edge of clk_sys and past it
static void ps_model() { t.ps_done = t.ps_en; }
static uint32_t host(uint32_t a, bool wr, uint32_t d = 0) {
    t.host_address = a; t.host_write = wr; t.host_wdata = d; t.host_enable = 1;
    for (int n = 0; n < 4000; n++) { sys_tick(); ps_model(); if (t.host_done) { t.host_enable = 0; return t.host_rdata; } }
    std::printf("FAIL: host access %08x not answered\n", a); std::exit(1);
}
static uint32_t command(std::vector<uint32_t> w, bool want_ok = true) {
    for (size_t i = 0; i < w.size(); i++) host(0xF0000000 + 4 * i, true, w[i]);
    t.host_cmd_request = 1;
    for (int n = 0; n < 4000; n++) {
        sys_tick();
        if (t.host_cmd_done || t.host_cmd_error) {
            bool err = t.host_cmd_error;
            t.host_cmd_request = 0; sys_tick(); sys_tick();
            uint32_t r = host(0xF0000000, false);
            if (err == want_ok) { std::printf("FAIL: command %04x %s\n", w[0], err ? "error" : "accepted"); std::exit(1); }
            return r;
        }
    }
    std::printf("FAIL: command %04x not answered\n", w[0]); std::exit(1);
}
static std::vector<uint32_t> load(const char *path) {
    FILE *f = std::fopen(path, "rb"); if (!f) { std::printf("FAIL: %s\n", path); std::exit(1); }
    std::vector<uint32_t> v; uint32_t w; while (std::fread(&w, 4, 1, f) == 1) v.push_back(w); std::fclose(f); return v;
}
static void write_file(uint32_t id, uint32_t addr, const std::vector<uint32_t> &v) {
    command({0x0300, id});
    for (size_t i = 0; i < v.size(); i++) {
        host(addr + 4 * i, true, v[i]);
        for (int g = 0; g < 6; g++) sys_tick();          // the firmware's pace: a word every few microseconds at most
    }
    command({0x0301, id, (uint32_t)(v.size() * 4)});
}
static uint32_t reg(int i) { return host(4 * i, false); }
// ---- the firmware's side of the core's requests (core/command.rs handle_core_request): the disc table and the disc's reads
static FILE *disc_img = nullptr; static std::vector<uint32_t> disc_tbl;
static long n_table = 0, n_reads = 0, read_bytes = 0;
static void serve_core() {
    if (!t.core_cmd_request || t.core_cmd_done || t.core_cmd_error) return;
    uint32_t w[6]; for (int i = 0; i < 6; i++) w[i] = host(0xF0001000 + 4 * i, false);
    bool ok = false;
    if (w[0] == 0x8401 && w[1] == 0 && disc_img) {                    // DISC_GET_GDROM_TABLE (file, address)
        for (int i = 0; i < 264; i++) host(w[2] + 4 * i, true, disc_tbl[i]);
        host(w[2] + 0x800, true, disc_tbl[0x200]); host(w[2] + 0xFFC, true, disc_tbl[0x3FF]);
        n_table++; ok = true;
    } else if (w[0] == 0x0402 && w[1] == 0 && disc_img) {             // FILE_READ (file, address, offset lo, offset hi, length)
        std::vector<uint8_t> b(w[5]); std::fseek(disc_img, (long)w[3], SEEK_SET);
        size_t got = std::fread(b.data(), 1, b.size(), disc_img); (void)got;
        for (uint32_t i = 0; i + 3 < w[5]; i += 4) {
            host(w[2] + i, true, b[i] | b[i + 1] << 8 | b[i + 2] << 16 | (uint32_t)b[i + 3] << 24);
            for (int g = 0; g < 4; g++) sys_tick();                    // about the firmware's pace
        }
        n_reads++; read_bytes += w[5]; ok = true;
    }
    for (int i = 0; i < 3; i++) host(0xF0001000 + 4 * i, true, 0);
    if (ok) t.core_cmd_done = 1; else t.core_cmd_error = 1;
    while (t.core_cmd_request) sys_tick();
    t.core_cmd_done = 0; t.core_cmd_error = 0;
    if (n_reads <= 3 || n_reads % 50 == 0) { std::printf("request %04x: %s (offset %u = FAD %u, %u bytes, to %08x)\n", w[0], ok ? "done" : "error", w[3], w[3] / 2352 + 150, w[5], w[2]); std::fflush(stdout); }
}
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    if (argc > 5) {                                                     // <disc dir>: image.bin and table.bin (the .bin and .gdt of tools/make_dreamcast_image.py, renamed)
        std::string d = argv[5]; disc_img = std::fopen((d + "/image.bin").c_str(), "rb");
        FILE *f = std::fopen((d + "/table.bin").c_str(), "rb"); disc_tbl.resize(1024);
        if (!disc_img || !f || std::fread(disc_tbl.data(), 4, 1024, f) != 1024) { std::printf("FAIL: disc %s\n", d.c_str()); return 2; }
        std::fclose(f);
    }
    if (argc < 4) { std::printf("usage: tb_gb boot.bin flash.bin clocks\n"); return 2; }
    auto boot = load(argv[1]), flash = load(argv[2]);
    long run_clocks = std::atol(argv[3]);
    t.reset = 1; for (int i = 0; i < 40; i++) tick(); t.reset = 0;
    if (reg(0) != 0x44433031) { std::printf("FAIL: id %08x\n", reg(0)); return 1; }
    // wait for the SDRAM to be ready (status 1 until then)
    long w0 = cyc; while (command({0x0000}) == 1) { for (int i = 0; i < 2000; i++) sys_tick(); if (cyc - w0 > 4000000) { std::printf("FAIL: SDRAM never ready\n"); return 1; } }
    std::printf("ready after %ld clocks, status %u\n", cyc - w0, command({0x0000}));
    command({0x0100}, false);                            // CORE_RUN before the BIOS: refused
    write_file(1, 0x10000000, boot);
    write_file(2, 0x10200000, flash);
    std::printf("loaded at clock %ld: %u words written, bios_bytes %08x\n", cyc, reg(0x0C), reg(0x11));
    int bad = 0;
    for (int i = 0; i < 64; i++) {
        uint32_t k = (i * 8191u) % boot.size(); uint32_t r = host(0x10000000 + 4 * k, false);
        if (r != boot[k] && bad++ < 4) std::printf("read-back boot word %u: %08x, file %08x\n", k, r, boot[k]);
        uint32_t f = (i * 509u) % flash.size(); r = host(0x10200000 + 4 * f, false);
        if (r != flash[f] && bad++ < 4) std::printf("read-back flash word %u: %08x, file %08x\n", f, r, flash[f]);
    }
    std::printf("read-back: %d of 128 words wrong\n", bad);
    command({0x0102});
    uint32_t st = command({0x0000});
    if (st != 3) { std::printf("FAIL: status after setup %u\n", st); return 1; }
    // RTC 2026-12-21 10:20:30 as firmware's rtc::pack, toggle
    host(0x10, true, 0x21102030); host(0x14, true, 0x2612); host(0x18, true, reg(6) ^ 1);
    command({0x0100});
    for (int i = 0; i < 20000 && !(reg(8) & 0x10); i++) { sys_tick(); serve_core(); }
    run_started = true;
    long start = cyc;
    while (cyc - start < run_clocks) {
        for (int i = 0; i < 250000; i++) { sys_tick(); serve_core(); }
        std::printf("clock %9ld: status %03x frames %u samples %u treads %u (served %ld reads, %ld KB, table %ld) disc %08x, writes by bank %ld %ld %ld %ld, picture %dx%d with %ld lit pixels\n",
                    cyc - start, reg(8), reg(10), reg(11), reg(14), n_reads, read_bytes >> 10, n_table, reg(0x13), bank_wr[0], bank_wr[1], bank_wr[2], bank_wr[3], last_w, last_h, nonblack_last);
        if (argc > 4) save_ppm(argv[4]);
        std::fflush(stdout);
    }
    uint32_t frames = reg(10), status = reg(8);
    // 2026-12-21 10:20:30 = 28,113 days after 1950-01-01 (Python datetime) * 86400 + 37230
    bool rtc_ok = reg(0x12) == 28113u * 86400u + 37230u;
    // the CPU runs the BIOS: it writes the main RAM (banks 0 and 1)
    bool cpu = bank_wr[0] + bank_wr[1] > 1000;
    bool ok = bad == 0 && (status & 0x10) && cpu && frames >= 2 && model_errors == 0 && rtc_ok;
    std::printf("%s: read-back %d wrong, running %d, main RAM writes %ld, frames %u, model errors %ld, rtc %s\n", ok ? "PASS" : "FAIL",
                bad, (status >> 4) & 1, bank_wr[0] + bank_wr[1], frames, model_errors, rtc_ok ? "ok" : "wrong");
    return ok ? 0 : 1;
}

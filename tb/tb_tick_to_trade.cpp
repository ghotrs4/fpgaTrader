// =============================================================================
// tb_tick_to_trade.cpp - Verilator testbench / scoreboard for tick_to_trade
//
// 1. Reads the stimulus (feed.txt) produced by sim/gen_feed.py and expands it
//    into a per-cycle schedule of (in_valid, in_data).
// 2. Drives the DUT one cycle at a time.
// 3. Monitors every pipeline stage and compares each output record against the
//    golden files written by the Python reference model:
//        parser  -> expected_events.txt
//        book    -> expected_tob.txt
//        risk    -> expected_risk.txt
//        encoder -> expected_orders.txt
// 4. Measures tick-to-trade latency independently and cross-checks the
//    latency_unit hardware counters.
// 5. Prints a report and returns exit code 0 on PASS, 1 on FAIL.
//
// Cycle convention: cycle c is the interval before the c-th rising clock edge
// after reset is released. Inputs for cycle c are driven, the design settles,
// outputs are SAMPLED (they show what is visible "during" cycle c), and only
// then the clock edge is applied. The DUT's free-running counter equals c
// during cycle c, which is the timestamp contract used by the Python model.
//
// Usage: sim_tick_to_trade [datadir]      (datadir defaults to "out")
// =============================================================================
#include <cstdint>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#include "Vtick_to_trade.h"
#include "verilated.h"
#ifdef TRACE
#include "verilated_vcd_c.h"
#endif

#ifndef CLK_MHZ
#define CLK_MHZ 250.0
#endif

#ifndef IMB_K
#define IMB_K 2
#endif

typedef std::vector<long long> Rec;
static FILE *g_log = NULL;

static void reportf(const char *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    va_list log_args;
    va_copy(log_args, args);
    vprintf(fmt, args);
    if (g_log) {
        vfprintf(g_log, fmt, log_args);
        fflush(g_log);
    }
    va_end(log_args);
    va_end(args);
}

static void write_logf(const char *fmt, ...) {
    if (!g_log) return;
    va_list args;
    va_start(args, fmt);
    vfprintf(g_log, fmt, args);
    fflush(g_log);
    va_end(args);
}

static const char *risk_reason(unsigned reason) {
    switch (reason) {
    case 0: return "PASS";
    case 1: return "KILL";
    case 2: return "SIZE";
    case 3: return "COLLAR";
    case 4: return "POSITION";
    case 5: return "RATE";
    default: return "UNKNOWN";
    }
}

// ---------------------------------------------------------------------------
// helpers: file loading
// ---------------------------------------------------------------------------
static bool load_records(const std::string &path, std::vector<Rec> &out) {
    std::ifstream f(path.c_str());
    if (!f) {
        fprintf(stderr, "ERROR: cannot open %s (run `make gen` first)\n", path.c_str());
        return false;
    }
    std::string line;
    while (std::getline(f, line)) {
        if (line.empty() || line[0] == '#') continue;
        std::istringstream ss(line);
        Rec r;
        long long v;
        while (ss >> v) r.push_back(v);
        if (!r.empty()) out.push_back(r);
    }
    return true;
}

static bool load_summary(const std::string &path, std::map<std::string, long long> &m) {
    std::ifstream f(path.c_str());
    if (!f) {
        fprintf(stderr, "ERROR: cannot open %s\n", path.c_str());
        return false;
    }
    std::string k;
    long long v;
    while (f >> k >> v) m[k] = v;
    return true;
}

// ---------------------------------------------------------------------------
// helpers: per-stage mismatch bookkeeping
// ---------------------------------------------------------------------------
struct Stage {
    const char *name;
    long long   errors;
    long long   checked;
    Stage(const char *n) : name(n), errors(0), checked(0) {}
};

static void cmp(Stage &s, size_t rec, const char *field, long long got, long long exp,
                long long cycle) {
    if (got != exp) {
        s.errors++;
        if (s.errors <= 10)
            reportf("  MISMATCH [%s] record %zu field %-8s got %lld expected %lld (cycle %lld)\n",
                    s.name, rec, field, got, exp, cycle);
    }
}

static void count_check(Stage &s, const char *what, long long got, long long exp) {
    if (got != exp) {
        s.errors++;
        reportf("  MISMATCH [%s] %s: got %lld expected %lld\n", s.name, what, got, exp);
    }
}

// ---------------------------------------------------------------------------
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    std::string dir = (argc > 1 && argv[1][0] != '+') ? argv[1] : "out";

    // ---- load stimulus and golden data -------------------------------------
    std::vector<Rec> exp_ev, exp_tob, exp_rg, exp_ord;
    std::map<std::string, long long> exp_sum;
    if (!load_records(dir + "/expected_events.txt", exp_ev)) return 2;
    if (!load_records(dir + "/expected_tob.txt", exp_tob)) return 2;
    if (!load_records(dir + "/expected_risk.txt", exp_rg)) return 2;
    if (!load_records(dir + "/expected_orders.txt", exp_ord)) return 2;
    if (!load_summary(dir + "/expected_summary.txt", exp_sum)) return 2;

    struct Slot { bool valid; uint8_t data; };
    std::vector<Slot> sched;
    long long kill_lo = 0, kill_hi = 0, n_messages = 0;
    {
        std::ifstream f((dir + "/feed.txt").c_str());
        if (!f) {
            fprintf(stderr, "ERROR: cannot open %s/feed.txt (run `make gen` first)\n", dir.c_str());
            return 2;
        }
        f >> n_messages >> kill_lo >> kill_hi;
        for (long long i = 0; i < n_messages; i++) {
            int gap;
            f >> gap;
            for (int g = 0; g < gap; g++) sched.push_back({false, 0});
            for (int b = 0; b < 8; b++) {
                int byte;
                f >> byte;
                sched.push_back({true, (uint8_t)byte});
            }
        }
        if (!f) {
            fprintf(stderr, "ERROR: feed.txt is truncated or malformed\n");
            return 2;
        }
    }
    const long long DRAIN = 64;                       // let the pipeline empty
    const long long total_cycles = (long long)sched.size() + DRAIN;
    const std::string log_path = dir + "/simulation.log";
    g_log = fopen(log_path.c_str(), "w");
    if (!g_log) {
        fprintf(stderr, "ERROR: cannot create simulation log %s\n", log_path.c_str());
        return 2;
    }
    reportf("tick_to_trade simulation log\n");
    reportf("input directory          : %s\n", dir.c_str());
    reportf("market-data messages    : %lld\n", n_messages);
    reportf("feed cycles + drain     : %zu + %lld = %lld\n",
            sched.size(), DRAIN, total_cycles);
    reportf("kill switch window      : cycles [%lld, %lld)\n", kill_lo, kill_hi);
    reportf("strategy rule           : top-of-book imbalance threshold %d:1\n", IMB_K);
    reportf("per-decision detail follows in this file.\n\n");

    // ---- build the DUT -----------------------------------------------------
    Vtick_to_trade *top = new Vtick_to_trade;
#ifdef TRACE
    Verilated::traceEverOn(true);
    VerilatedVcdC *tfp = new VerilatedVcdC;
    top->trace(tfp, 99);
    tfp->open("build/wave.vcd");
    uint64_t sim_time = 0;
#define DUMP() tfp->dump(sim_time++)
#else
#define DUMP() do {} while (0)
#endif

    // ---- reset -------------------------------------------------------------
    top->in_valid = 0;
    top->in_data = 0;
    top->kill = 0;
    top->hist_sel = 0;
    top->rst = 1;
    for (int i = 0; i < 4; i++) {
        top->clk = 0; top->eval(); DUMP();
        top->clk = 1; top->eval(); DUMP();
    }
    top->rst = 0;

    // ---- scoreboards -------------------------------------------------------
    Stage st_ev("parser"), st_tob("order_book"), st_rg("risk_gate"),
          st_ord("encoder"), st_lat("latency");
    size_t ev_i = 0, tob_i = 0, rg_i = 0, ord_i = 0;
    long long sig_n = 0;
    struct BookContext {
        bool bb_valid;
        uint16_t bb_price;
        uint32_t bb_qty;
        bool ba_valid;
        uint16_t ba_price;
        uint32_t ba_qty;
    };
    std::map<long long, BookContext> tob_by_ts;
    std::map<unsigned, size_t> reason_counts;

    uint8_t  tx_buf[8];
    int      tx_n = 0;
    long long tx_ts_cur = 0;

    long long tb_lat_min = -1, tb_lat_max = -1, tb_lat_cnt = 0, tb_lat_sum = 0;

    // ---- main simulation loop ----------------------------------------------
    for (long long cyc = 0; cyc < total_cycles; cyc++) {
        // 1. drive inputs for this cycle
        if (cyc < (long long)sched.size()) {
            top->in_valid = sched[cyc].valid;
            top->in_data  = sched[cyc].data;
        } else {
            top->in_valid = 0;
            top->in_data  = 0;
        }
        top->kill = (cyc >= kill_lo && cyc < kill_hi) ? 1 : 0;

        // 2. settle with clock low, then sample outputs for this cycle
        top->clk = 0;
        top->eval();
        DUMP();

        // -- parser --
        if (top->ev_valid) {
            if (ev_i < exp_ev.size()) {
                const Rec &e = exp_ev[ev_i];
                cmp(st_ev, ev_i, "type",  top->ev_type,  e[0], cyc);
                cmp(st_ev, ev_i, "side",  top->ev_side,  e[1], cyc);
                cmp(st_ev, ev_i, "oid",   top->ev_oid,   e[2], cyc);
                cmp(st_ev, ev_i, "price", top->ev_price, e[3], cyc);
                cmp(st_ev, ev_i, "qty",   top->ev_qty,   e[4], cyc);
                cmp(st_ev, ev_i, "ts",    top->ev_ts,    e[5], cyc);
                st_ev.checked++;
            }
            ev_i++;
        }

        // -- order book (top of book) --
        if (top->tob_valid) {
            BookContext context;
            context.bb_valid = top->bb_valid;
            context.bb_price = top->bb_price;
            context.bb_qty = top->bb_qty;
            context.ba_valid = top->ba_valid;
            context.ba_price = top->ba_price;
            context.ba_qty = top->ba_qty;
            tob_by_ts[(long long)top->tob_ts] = context;

            if (tob_i < exp_tob.size()) {
                const Rec &e = exp_tob[tob_i];
                cmp(st_tob, tob_i, "ts",   top->tob_ts,   e[0], cyc);
                cmp(st_tob, tob_i, "bbv",  top->bb_valid, e[1], cyc);
                cmp(st_tob, tob_i, "bbp",  top->bb_price, e[2], cyc);
                cmp(st_tob, tob_i, "bbq",  top->bb_qty,   e[3], cyc);
                cmp(st_tob, tob_i, "bav",  top->ba_valid, e[4], cyc);
                cmp(st_tob, tob_i, "bap",  top->ba_price, e[5], cyc);
                cmp(st_tob, tob_i, "baq",  top->ba_qty,   e[6], cyc);
                st_tob.checked++;
            }
            tob_i++;
        }

        // -- strategy (count only; its output is checked through the risk records) --
        if (top->sig_valid) sig_n++;

        // -- risk gate --
        if (top->rg_valid) {
            reason_counts[(unsigned)top->rg_reason]++;
            if (rg_i < exp_rg.size()) {
                const Rec &e = exp_rg[rg_i];
                cmp(st_rg, rg_i, "ts",     top->rg_ts,     e[0], cyc);
                cmp(st_rg, rg_i, "pass",   top->rg_pass,   e[1], cyc);
                cmp(st_rg, rg_i, "reason", top->rg_reason, e[2], cyc);
                cmp(st_rg, rg_i, "side",   top->rg_side,   e[3], cyc);
                cmp(st_rg, rg_i, "price",  top->rg_price,  e[4], cyc);
                cmp(st_rg, rg_i, "qty",    top->rg_qty,    e[5], cyc);
                st_rg.checked++;
            }
            std::map<long long, BookContext>::const_iterator book =
                tob_by_ts.find((long long)top->rg_ts);
            if (book == tob_by_ts.end()) {
                st_rg.errors++;
                reportf("  MISMATCH [decision log] no top-of-book context for timestamp %u\n",
                        top->rg_ts);
                write_logf("Decision %zu | cycle %lld | timestamp %u | ERROR: no matching top-of-book record\n",
                           rg_i + 1, cyc, top->rg_ts);
            } else {
                const BookContext &b = book->second;
                const uint16_t ref = (uint16_t)((b.bb_price + b.ba_price) >> 1);
                const char *outcome = top->rg_pass ? "ACCEPTED" : "REJECTED";
                const char *reason = risk_reason(top->rg_reason);
                if (top->rg_side) {
                    write_logf("Decision %zu | cycle %lld | input ts %u | BUY %u @ %u | "
                               "book bid %u x %u / ask %u x %u | "
                               "basis: bid qty %u >= %d x ask qty %u and %u+1 < %u; "
                               "improve bid by 1, midpoint ref %u | risk: %s (%s)\n",
                               rg_i + 1, cyc, top->rg_ts, (unsigned)top->rg_qty,
                               (unsigned)top->rg_price, (unsigned)b.bb_price, (unsigned)b.bb_qty,
                               (unsigned)b.ba_price, (unsigned)b.ba_qty,
                               (unsigned)b.bb_qty, IMB_K, (unsigned)b.ba_qty,
                               (unsigned)b.bb_price, (unsigned)b.ba_price, (unsigned)ref,
                               outcome, reason);
                } else {
                    write_logf("Decision %zu | cycle %lld | input ts %u | SELL %u @ %u | "
                               "book bid %u x %u / ask %u x %u | "
                               "basis: ask qty %u >= %d x bid qty %u and %u-1 > %u; "
                               "improve ask by 1, midpoint ref %u | risk: %s (%s)\n",
                               rg_i + 1, cyc, top->rg_ts, (unsigned)top->rg_qty,
                               (unsigned)top->rg_price, (unsigned)b.bb_price, (unsigned)b.bb_qty,
                               (unsigned)b.ba_price, (unsigned)b.ba_qty,
                               (unsigned)b.ba_qty, IMB_K, (unsigned)b.bb_qty,
                               (unsigned)b.ba_price, (unsigned)b.bb_price, (unsigned)ref,
                               outcome, reason);
                }
            }
            rg_i++;
        }

        // -- order encoder (reassemble 8-byte orders from the byte stream) --
        if (top->tx_valid) {
            if (top->tx_start) {
                tx_n = 0;
                tx_ts_cur = top->tx_ts;
                long long lat = cyc - tx_ts_cur;      // independent latency measurement
                if (tb_lat_min < 0 || lat < tb_lat_min) tb_lat_min = lat;
                if (lat > tb_lat_max) tb_lat_max = lat;
                tb_lat_cnt++;
                tb_lat_sum += lat;
            }
            if (tx_n < 8) tx_buf[tx_n++] = top->tx_data;
            if (tx_n == 8) {
                if (ord_i < exp_ord.size()) {
                    const Rec &e = exp_ord[ord_i];
                    long long oid   = (tx_buf[2] << 8) | tx_buf[3];
                    long long price = (tx_buf[4] << 8) | tx_buf[5];
                    long long qty   = (tx_buf[6] << 8) | tx_buf[7];
                    cmp(st_ord, ord_i, "type",  tx_buf[0], 0x4F, cyc);
                    cmp(st_ord, ord_i, "ts",    tx_ts_cur, e[0], cyc);
                    cmp(st_ord, ord_i, "oid",   oid,       e[1], cyc);
                    cmp(st_ord, ord_i, "side",  tx_buf[1] == 0x42 ? 1 : 0, e[2], cyc);
                    cmp(st_ord, ord_i, "price", price,     e[3], cyc);
                    cmp(st_ord, ord_i, "qty",   qty,       e[4], cyc);
                    st_ord.checked++;
                }
                ord_i++;
                tx_n = 9;                              // order complete; wait for next tx_start
            }
        }

        // 3. rising edge
        top->clk = 1;
        top->eval();
        DUMP();
    }

    // ---- end-of-run checks ---------------------------------------------------
    count_check(st_ev,  "record count",  (long long)ev_i,  exp_sum["n_events"]);
    count_check(st_tob, "record count",  (long long)tob_i, exp_sum["n_events"]);
    count_check(st_tob, "rejected events", top->book_rej_count, exp_sum["book_rej"]);
    count_check(st_rg,  "signal count",  sig_n,            exp_sum["n_signals"]);
    count_check(st_rg,  "decision count", (long long)rg_i, exp_sum["n_signals"]);
    count_check(st_rg,  "final position", (int32_t)top->position, exp_sum["position"]);
    count_check(st_ord, "order count",   (long long)ord_i, exp_sum["n_orders"]);
    count_check(st_ord, "sent_count",    top->sent_count,  exp_sum["n_orders"]);
    count_check(st_ord, "overruns",      top->overrun_count, 0);

    count_check(st_lat, "sample count (hw)",  top->lat_count, tb_lat_cnt);
    if (tb_lat_cnt > 0) {
        count_check(st_lat, "min (hw vs tb)", top->lat_min, tb_lat_min);
        count_check(st_lat, "max (hw vs tb)", top->lat_max, tb_lat_max);
        count_check(st_lat, "sum (hw vs tb)", (long long)top->lat_sum, tb_lat_sum);
    }
    const bool deterministic = (tb_lat_cnt > 0) && (tb_lat_min == tb_lat_max);

    // ---- report ----------------------------------------------------------------
    const double ns_per_cycle = 1000.0 / CLK_MHZ;
    reportf("\n================ tick_to_trade simulation report ================\n");
    reportf("cycles simulated        : %lld (feed %zu + drain %lld)\n", total_cycles, sched.size(), DRAIN);
    reportf("kill switch window      : cycles [%lld, %lld)\n", kill_lo, kill_hi);
    reportf("\n%-12s %10s %10s\n", "stage", "checked", "errors");
    Stage *all[] = {&st_ev, &st_tob, &st_rg, &st_ord, &st_lat};
    long long total_err = 0;
    for (size_t i = 0; i < 5; i++) {
        reportf("%-12s %10lld %10lld\n", all[i]->name, all[i]->checked, all[i]->errors);
        total_err += all[i]->errors;
    }
    reportf("\nparsed events           : %zu\n", ev_i);
    reportf("book rejects            : %u\n", (unsigned)top->book_rej_count);
    reportf("strategy signals        : %lld\n", sig_n);
    reportf("risk decisions made     : %zu   (accepted %zu, rejected %zu)\n",
            rg_i, ord_i, rg_i - ord_i);
    reportf("decision outcomes       :");
    for (std::map<unsigned, size_t>::const_iterator it = reason_counts.begin();
         it != reason_counts.end(); ++it) {
        reportf(" %s=%zu", risk_reason(it->first), it->second);
    }
    reportf("\norders transmitted      : %zu\n", ord_i);
    reportf("final position          : %d\n", (int)(int32_t)top->position);

    if (tb_lat_cnt > 0) {
        reportf("\ntick-to-trade latency   : min %lld / max %lld cycles over %lld orders\n",
                tb_lat_min, tb_lat_max, tb_lat_cnt);
        reportf("                          = %.1f ns at an ASSUMED %.0f MHz clock (%.2f ns/cycle)\n",
                tb_lat_min * ns_per_cycle, (double)CLK_MHZ, ns_per_cycle);
        reportf("                          deterministic: %s\n", deterministic ? "YES" : "NO");
        reportf("latency histogram (cycles : count)\n");
        for (int b = 0; b < 16; b++) {
            top->hist_sel = b;
            top->eval();
            if (top->hist_val) reportf("  %2d%s : %u\n", b, b == 15 ? "+" : " ", (unsigned)top->hist_val);
        }
    } else {
        reportf("\nNo orders were transmitted, so no latency was measured.\n");
    }

    bool pass = (total_err == 0) && deterministic;
    reportf("\nRESULT: %s\n", pass ? "PASS" : "FAIL");
    reportf("detailed log             : %s\n", log_path.c_str());
    reportf("=================================================================\n");

#ifdef TRACE
    tfp->close();
    delete tfp;
#endif
    top->final();
    delete top;
    fclose(g_log);
    g_log = NULL;
    return pass ? 0 : 1;
}

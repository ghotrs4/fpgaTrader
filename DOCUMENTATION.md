# FPGA Tick-to-Trade Demo: Project Documentation

A baseline, end-to-end hardware trading pipeline written in Verilog, with a Python feed generator and golden reference model, and a Verilator testbench that checks every pipeline stage against that model. It is intentionally simple: each module is a working starting point to build on, not a production design.

```
 feed.txt            +--------+   +--------+   +----------+   +------+   +---------+
 (Python generator)->| Parser |-->|  Order |-->| Strategy |-->| Risk |-->|  Order  |--> order bytes
 one byte / cycle    | (ITCH) |   |  Book  |   | (imbal.) |   | Gate |   | Encoder |
                     +--------+   +--------+   +----------+   +------+   +---------+
                          |                                       ^            |
                          | ingress timestamp (sideband)          | kill       |
                          +---------------------------------------+------------+--> Latency unit
```

---

## 1. Verification status (read this first)

| Item | Status |
|---|---|
| Python generator and reference model (`sim/`) | Generates seeded feeds, asserts the book never crosses, and produces all expected-output files. |
| Verilog and C++ testbench (`rtl/`, `tb/`) | The default 2,000-message `make sim` run builds with Verilator and passes all parser, book, risk, encoder, counter, and latency checks. The run log is `out/simulation.log`. |
| Lint and synthesis (`make lint`, `make synth`, `make synth_ecp5`) | All targets run. Lint reports width, sequential blocking-assignment, and unused-signal warnings; Yosys reports no structural problems. |

Run the normal verification flow with:

```bash
make lint
make sim       # builds with Verilator and writes OUT/simulation.log
```

---

## 2. Quick start

Requirements: Python 3, Verilator (4.210+, 5.x recommended), a C++17 compiler, GNU make. Optional: Yosys (and nextpnr-ecp5 for Fmax), GTKWave.

```bash
make sim                              # generate feed + build + run + scoreboard
make sim NMSG=10000 SEED=7            # bigger / different random feed
make sim CLK_MHZ=300                  # change the clock used to convert cycles to ns
python3 sim/gen_feed.py --n 2000 --seed 1 --outdir out
                                        # generate the feed and golden files only
make wave                             # same run, also writes build/wave.vcd
make synth                            # Yosys generic synthesis, per-module stats
make synth_ecp5                       # Yosys synth_ecp5 (LUT/FF/BRAM counts)
make clean
```

`make sim` also writes `out/simulation.log`. It contains the run summary and one
line per risk decision, including the input timestamp, proposed order, exact
top-of-book quantities and prices behind the signal, the imbalance/spread
condition, and the risk-gate result. Set `OUT=...` to move both generated
inputs and the log to another directory.

Expected final lines of a passing run:

```
RESULT: PASS
```

with a latency report showing a single non-zero histogram bin (deterministic latency).

---

## 3. Directory layout

```
fpga_trading/
├── Makefile                 build / run / lint / synth entry points
├── DOCUMENTATION.md         this file
├── rtl/
│   ├── tt_defs.vh           shared constants (event types, wire bytes, reason codes)
│   ├── itch_parser.v        byte stream -> decoded events
│   ├── order_book.v         limit order book, top-of-book output
│   ├── strategy.v           imbalance-based trade signal
│   ├── risk_gate.v          pre-trade risk checks + kill switch
│   ├── order_encoder.v      accepted orders -> outgoing byte stream
│   ├── latency_unit.v       tick-to-trade latency stats and histogram
│   └── tick_to_trade.v      top level that wires everything together
├── sim/
│   ├── config.py            single source of truth for numeric parameters
│   ├── ref_model.py         Python golden model of the whole pipeline
│   └── gen_feed.py          synthetic feed generator + golden file writer
├── tb/
│   └── tb_tick_to_trade.cpp Verilator testbench and scoreboard
├── synth/
│   ├── synth_generic.ys     Yosys generic synthesis, per-module report
│   └── synth_ecp5.ys        Yosys ECP5 synthesis (+ nextpnr instructions)
└── out/                     generated data (created by `make gen`)
    ├── feed.txt                 stimulus
    ├── expected_events.txt      golden parser output
    ├── expected_tob.txt         golden top-of-book output
    ├── expected_risk.txt        golden risk decisions
    ├── expected_orders.txt     golden transmitted orders
    ├── expected_summary.txt    golden end-of-run counters
    └── simulation.log          per-decision details and run report (`make sim`)
```

---

## 4. Data formats

### 4.1 Wire message (input feed and output orders), 8 bytes, big-endian

| Byte | Field | Values |
|---|---|---|
| 0 | type | `'A'` (0x41) add, `'X'` (0x58) cancel, `'E'` (0x45) execute. Outgoing orders use `'O'` (0x4F). |
| 1 | side | `'B'` (0x42) buy, `'S'` (0x53) sell |
| 2-3 | order id | 16-bit |
| 4-5 | price | 16-bit, integer ticks |
| 6-7 | quantity | 16-bit |

The feed is delivered **one byte per clock cycle** (`in_valid`/`in_data`), with optional idle cycles between messages. Cancel and execute messages use the order id; their price and side fields are ignored by the book.

### 4.2 Golden / stimulus files (`out/`)

All are whitespace-separated decimal numbers, one record per line.

| File | Columns |
|---|---|
| `feed.txt` | line 1: `num_messages kill_lo kill_hi`; then per message: `idle_gap b0 b1 ... b7` |
| `expected_events.txt` | `type side oid price qty ts` (type 1=add, 2=cancel, 3=exec) |
| `expected_tob.txt` | `ts bb_valid bb_price bb_qty ba_valid ba_price ba_qty` (zeros when a side is empty) |
| `expected_risk.txt` | `ts pass reason side price qty` (reason: 0 pass, 1 kill, 2 size, 3 collar, 4 position, 5 rate) |
| `expected_orders.txt` | `ts oid side price qty` (side: 1=buy, 0=sell) |
| `expected_summary.txt` | `key value` lines: `n_events`, `n_signals`, `n_orders`, `book_rej`, `position` |

`ts` is the **ingress timestamp**: the cycle index (counted from the first clock edge after reset) of the *last byte* of the market-data message that started the chain.

---

## 5. RTL module reference

All modules use one clock, synchronous active-high reset, Verilog-2005 style (Yosys native frontend friendly), and have **no back-pressure**: every stage must keep up with the input rate.

### 5.1 `rtl/tt_defs.vh`: shared constants
Macros for internal event types (`EV_ADD/CANCEL/EXEC`), wire bytes (`WIRE_*`), and risk reason codes (`RSN_*`). Included by the RTL files with `` `include "tt_defs.vh" `` (compile with `-Irtl`). The same values are duplicated in `sim/config.py`; change both together.

### 5.2 `rtl/itch_parser.v`: market data parser
- **Purpose:** converts the byte stream into one decoded event per 8-byte message.
- **Inputs:** `in_valid`, `in_data[7:0]`, `ts_now[31:0]` (free-running cycle counter).
- **Outputs:** `ev_valid` (1-cycle pulse), `ev_type`, `ev_side` (1=buy), `ev_oid`, `ev_price`, `ev_qty`, `ev_ts`.
- **Behaviour:** a byte counter 0-7 assembles the fields; on byte 7 the event is registered. Unknown type bytes are dropped (no event). `ev_ts` is `ts_now` sampled on the last byte.
- **Latency:** 1 cycle after the last byte.
- **Limitations:** assumes messages start byte-aligned after reset; no resynchronisation or checksum. A real design would sit behind an Ethernet/UDP front end.

### 5.3 `rtl/order_book.v`: order book
- **Purpose:** maintains aggregate quantity per price level for both sides and publishes the best bid/ask after every event.
- **Storage:** two direct-indexed arrays over a fixed window `[BASE_PRICE, BASE_PRICE + NLEVELS - 1]`, plus an order table (indexed by the low `OID_BITS` of the order id) holding side, level index, and remaining quantity.
- **Event rules:**
  - *Add*: rejected if the id slot is already live, qty is 0, or the price is outside the window.
  - *Cancel*: removes the order's remaining quantity (rejected if the id is not live).
  - *Execute*: reduces the order, clamped to remaining; removes it when fully filled (rejected if not live).
  - Rejected events increment `rej_count` and leave the book unchanged.
- **Outputs:** `tob_valid` (one pulse per input event), `bb_valid/bb_price/bb_qty`, `ba_valid/ba_price/ba_qty`, `tob_ts`, `rej_count`. Empty sides read as zeros.
- **Latency:** 2 cycles from `ev_valid` to `tob_valid`.
- **Limitations / upgrade path:** best bid/ask uses a combinational scan over all levels (fine at 64 levels, slow at thousands). The standard upgrade is an occupancy bitmap with a hierarchical priority encoder, and mapping the order table and level arrays to block RAM (synchronous reads). The book does not match crossing orders; it assumes a non-crossing feed like a real exchange feed.

### 5.4 `rtl/strategy.v`: trading strategy
- **Purpose:** a deliberately trivial top-of-book imbalance rule, to give the pipeline something to decide.
- **Rule:** if bid quantity is at least `IMB_K` times ask quantity and there is room inside the spread, **buy** at best bid + 1; if ask quantity is at least `IMB_K` times bid quantity and there is room, **sell** at best ask - 1. Quantity is the constant `ORDER_QTY`.
- **Outputs:** `sig_valid`, `sig_side`, `sig_price`, `sig_qty`, `sig_ref` (mid price, used by the risk gate's collar), `sig_ts`.
- **Latency:** 1 cycle.
- **Note:** the architecture (registered, fixed latency, sideband carried through) is the point. Replace the decision logic freely but keep the output interface.

There is **no weighted matrix, machine-learning model, or multi-factor score**
in this baseline. The strategy is a single top-of-book quantity-imbalance
threshold (`IMB_K`, default 2): compare the displayed bid and ask quantities,
then place a fixed-size order one tick inside the spread if the threshold and
spread check pass. `out/simulation.log` prints the actual compared quantities
and prices for every signal that reaches the risk gate. Risk acceptance is a
separate set of ordered checks, not part of a strategy score.

### 5.5 `rtl/risk_gate.v`: pre-trade risk
- **Purpose:** every order passes through here before leaving. All checks are evaluated in parallel in one cycle; the first failing check in priority order supplies the reason.
- **Checks (priority order):** `KILL` (input asserted), `SIZE` (qty 0 or > `MAX_QTY`), `COLLAR` (price more than `COLLAR` ticks from the reference mid), `POSITION` (absolute position after the order > `MAX_POS`), `RATE` (fewer than `MIN_GAP` cycles since the last accepted order, measured with the timestamp sideband).
- **Outputs:** `out_valid`, `out_pass`, `out_reason`, the order fields, `out_ts`, and the `position` register. Both passes and rejects are reported; downstream only encodes passes.
- **Latency:** 1 cycle.
- **Simplification:** there is no fill feedback path, so an accepted order is assumed to fill immediately and `position` updates at accept time. Replace with real execution reports when you add a return path.

### 5.6 `rtl/order_encoder.v`: order encoder
- **Purpose:** serialises accepted orders into the 8-byte wire format, one byte per cycle (`'O'`, side, order id, price, qty). Order ids are assigned sequentially from 1.
- **Outputs:** `tx_valid`, `tx_data`, `tx_start` (pulses with the first byte), `tx_ts` (ingress timestamp of the causing tick), `sent_count`, `overrun_count`.
- **Latency:** first byte is visible 1 cycle after the risk decision.
- **Limitation:** an order arriving while the previous one is still serialising is dropped and counted in `overrun_count`. With 8-byte input messages and the rate limiter, this cannot occur in the baseline.

### 5.7 `rtl/latency_unit.v`: latency measurement
- **Purpose:** computes `now - ingress_ts` for every transmitted order, with running min / max / sum / count and a 16-bin histogram (1 cycle per bin, last bin saturates).
- **Read port:** drive `hist_sel`, read `hist_val`.
- **Interpretation:** a deterministic pipeline produces a histogram with exactly one non-zero bin. Convert to time with `ns = cycles x 1000 / CLK_MHZ`.

### 5.8 `rtl/tick_to_trade.v`: top level
Instantiates the six modules above, owns the free-running timestamp counter, and exposes the debug taps the testbench needs. Parameters pass through to the sub-modules (see section 8). In a real build you would connect only `tx_*`, `kill`, and a few counters to the outside world.

**Pipeline depth** (L = cycle the last byte of a message is on `in_data`):

| Cycle | What happens |
|---|---|
| L+1 | parser event valid |
| L+3 | top-of-book valid |
| L+4 | strategy signal valid (**risk gate samples `kill` this cycle**) |
| L+5 | risk decision valid |
| L+6 | first byte of the order on `tx_data` |

Tick-to-trade latency is therefore **6 cycles** (24 ns at an assumed 250 MHz). "Tick" here means the last byte of the market data message; the 8 cycles needed to receive the message are not counted. The nanosecond figure uses the clock you assume, not a synthesised Fmax.

---

## 6. Python reference and generator

### 6.1 `sim/config.py`
Single source of truth for the numeric parameters (book geometry, strategy, risk limits), timing constant `RISK_EVAL_DELAY` (= 4, must match the RTL), wire bytes, and reason codes. Running `python3 sim/config.py --gflags` prints the Verilator `-G...` overrides; the Makefile does this automatically, so the RTL and model cannot drift apart on numeric parameters.

### 6.2 `sim/ref_model.py`: golden model
One Python class or function per RTL module (`parse`, `Book`, `strategy`, `RiskGate`) and a `Pipeline` class that chains them and records what every stage should output. It implements the same rules as the RTL, including how invalid events are rejected. Treat it as the specification: when the hardware and the model disagree, decide which one is wrong.

### 6.3 `sim/gen_feed.py`: feed generator
Produces a random order flow and runs it through `Pipeline` to write the stimulus and golden files (section 4.2).
- Mix of adds, cancels, executes (including partial fills and over-fills), plus about 5% deliberately bad messages (unknown type, duplicate id, cancel/exec of unknown id, out-of-window price, zero quantity) to exercise the reject paths.
- Prices follow a slowly drifting centre and never cross the opposite best; cancels and executes are biased to the top of the book so the spread keeps opening and closing.
- Random 0-3 idle cycles between messages.
- The kill switch window is placed automatically on the middle signal so `KILL` rejections appear; override with `--kill-start` / `--kill-len` (`--kill-len 0` disables it).
- Options: `--n` (messages), `--seed`, `--outdir`.

#### Python input instructions and generated market data

The generator is run from the project root. For example:

```bash
python3 sim/gen_feed.py --n 2000 --seed 1 --outdir out
python3 sim/gen_feed.py --n 5000 --seed 7 --outdir run7 --kill-start 12000 --kill-len 400
python3 sim/gen_feed.py --n 2000 --seed 1 --outdir out --kill-len 0
```

`--n` sets the number of 8-byte messages, `--seed` makes the random sequence
repeatable, and `--outdir` selects the output folder. `--kill-start` and
`--kill-len` place the test kill-switch window at an explicit cycle; a length
of zero disables it. Without `--kill-start`, the generator positions the
default 400-cycle window around a middle strategy signal.

Each message is an add, cancel, or execution, encoded as eight decimal byte
values in `feed.txt`; its first line gives the message count and kill-window
cycle bounds. Messages arrive one byte per simulated cycle, with a generated
0-3-cycle idle gap before each one. The order-flow generator uses a seeded
random number generator: it favors adds while the book is sparse, cancel/exec
when it is very large, and otherwise chooses add/cancel/exec with
40%/25%/35% weights. About 5% are intentionally invalid test messages. Prices
drift slowly around a center and are constrained not to cross the opposite
best price. The Python `Pipeline` then runs each generated event through the
same book, strategy, and risk rules to create the expected-output scoreboards.

The strategy decision itself uses the live best bid/ask and their aggregate
quantities:

- If `bid_qty >= IMB_K * ask_qty` and `bid_price + 1 < ask_price`, signal a
  fixed-`ORDER_QTY` buy at `bid_price + 1`.
- Otherwise, if `ask_qty >= IMB_K * bid_qty` and `ask_price - 1 > bid_price`,
  signal a fixed-`ORDER_QTY` sell at `ask_price - 1`.
- The midpoint rounded down is passed to the collar check. The risk gate then
  applies kill, size, collar, position, and minimum-rate-gap checks in that
  priority order.

The generated message weights decide **what market event is simulated**; they
are not weights in the trading strategy.

---

## 7. Testbench and build files

### 7.1 `tb/tb_tick_to_trade.cpp`
Reads `feed.txt`, expands it into a per-cycle schedule, drives the DUT, and **samples every stage before each clock edge**, comparing against the golden files:

| Stage | Compared against | Fields checked |
|---|---|---|
| parser | `expected_events.txt` | type, side, oid, price, qty, ts |
| order book | `expected_tob.txt` | ts, best bid/ask validity, price, quantity |
| risk gate | `expected_risk.txt` | ts, pass, reason, side, price, qty |
| encoder | `expected_orders.txt` | reassembled 8-byte order: type, ts, id, side, price, qty |
| counters | `expected_summary.txt` | event count, signal count, order count, book rejects, final position, encoder overruns |
| latency | independent TB measurement | hardware min/max/sum/count vs TB, and "deterministic" (min == max) |

The first 10 mismatches per stage are printed with record number, field, and cycle. Exit code is 0 on PASS, 1 on FAIL. Build with `-DTRACE` (via `make wave`) to also dump a VCD waveform.

The testbench writes the same final scoreboard and latency report to
`<OUT>/simulation.log`, along with one concise line per risk decision. Each
decision line shows its cycle and ingress timestamp, BUY/SELL and order
quantity/price, matching best bid/ask and quantities, the exact imbalance and
spread comparisons, midpoint reference, and accepted/rejected risk reason.

### 7.2 `Makefile`
Targets: `sim`, `gen`, `lint`, `wave`, `synth`, `synth_ecp5`, `clean`. Variables: `NMSG`, `SEED`, `CLK_MHZ`, `OUT`. Verilator flags include `-Wno-fatal -Wno-lint -Wno-style` so warnings do not block the first build; tighten once the design is clean. On Windows/MSYS2, run from the UCRT64 shell so GNU make, Verilator, and g++ use the same toolchain; the simulation build pins C++17 and Verilator's context-based time mode for MinGW-compatible linking.

### 7.3 `synth/synth_generic.ys`
Keeps the hierarchy so `stat` reports LUT/FF/memory usage **per module**, plus a design total.

### 7.4 `synth/synth_ecp5.ys`
Runs `synth_ecp5` and writes `build/tick_to_trade.json`. The header comment shows the `nextpnr-ecp5` command that produces a real Fmax. Report latency as `cycles / Fmax` once you have it, and state which device you targeted.

---

## 8. Parameters

Defined in `sim/config.py`, passed to Verilator via `-G`, and mirrored as defaults in the RTL.

| Parameter | Default | Meaning |
|---|---|---|
| `BASE_PRICE` | 10000 | lowest price (ticks) inside the book window |
| `NLEVELS` / `LVL_BITS` | 64 / 6 | number of price levels / log2 of it |
| `OID_BITS` | 8 | order table has 2^8 = 256 slots |
| `ORDER_QTY` | 10 | quantity of every strategy order |
| `IMB_K` | 2 | imbalance multiple that triggers a signal |
| `MAX_QTY` | 100 | size limit |
| `COLLAR` | 3 | max distance of order price from mid, in ticks |
| `MAX_POS` | 50 | max absolute position |
| `MIN_GAP` | 16 | min cycles between accepted orders |
| `RISK_EVAL_DELAY` | 4 | Python-only: cycles from ingress timestamp to the risk gate's kill sample; **update if you change pipeline depth** |

To watch a reject reason appear, change a value in `config.py` and re-run (for example `MAX_QTY = 5` makes every order fail the `SIZE` check).

---

## 9. Known simplifications

- Feed assumed byte-aligned and well framed; no UDP/Ethernet front end.
- Book assumes a non-crossing feed and does no matching; price window is fixed.
- Order ids above 255 alias onto the low 8 bits (the generator never produces them).
- Level quantities are 32-bit, order quantities 16-bit; no overflow protection.
- Risk position assumes instant fills (no acknowledgement path).
- Book storage is plain registers/LUT RAM for clarity, not tuned for block RAM.
- Latency in nanoseconds depends on an assumed clock until you run place-and-route.

## 10. Suggested next steps

1. Get `make sim` to PASS on your toolchain, then run several seeds and larger `NMSG`.
2. Run `make synth` and confirm resource numbers; then `make synth_ecp5` plus nextpnr for a real Fmax.
3. Move the order table and level arrays to block RAM, and replace the best-price scan with a bitmap + priority encoder.
4. Add an Ethernet/UDP front end ahead of the parser.
5. Add per-module unit testbenches and directed tests (empty book, single-level sweep, every risk reason).
6. Add an execution-report return path so the position reflects actual fills.
7. Replace the strategy with a market-making or microprice variant.

## 11. Troubleshooting

- **`verilator: command not found` / `--build` unknown:** needs Verilator 4.210 or newer.
- **Verilog error on first build:** it will name the file and line; the sources are small and use only Verilog-2005 constructs. Fix and re-run `make sim`.
- **Include not found (`tt_defs.vh`):** make sure `-Irtl` is on the command line (the Makefile and synth scripts already do this).
- **Mismatches in `parser`:** check byte order and the timestamp contract (cycle 0 is the first edge after reset).
- **Mismatches in `order_book` only:** compare the failing record number against `expected_tob.txt` and the corresponding feed line; the rules in section 5.3 are the spec.
- **`risk_gate` KILL mismatches only:** check `RISK_EVAL_DELAY` against the actual pipeline depth.
- **`latency ... deterministic: NO`:** some stage has data-dependent latency; the histogram shows by how much.
- **Yosys memory warnings:** expected for the baseline arrays; see the block RAM upgrade in section 10.

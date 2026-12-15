# =============================================================================
# Makefile - tick_to_trade FPGA demo (Verilator + Yosys)
#
#   make sim          generate feed, build with Verilator, run + scoreboard
#   make gen          only (re)generate the feed and golden files
#   make lint         Verilator lint of the RTL
#   make wave         like sim, but dumps build_trace/wave.vcd for GTKWave
#   make synth        Yosys generic synthesis, per-module resource report
#   make synth_ecp5   Yosys synth_ecp5 (LUT/FF/BRAM counts for an ECP5 FPGA)
#   make clean
#
# Variables:  NMSG=2000  SEED=1  CLK_MHZ=250  OUT=out
#   e.g.  make sim NMSG=10000 SEED=7 CLK_MHZ=300
#   The run writes OUT/simulation.log with a line for every risk decision.
#
# Numeric design parameters live in sim/config.py and are passed to Verilator
# automatically as -G overrides, so RTL and Python model stay in sync.
# =============================================================================
NMSG    ?= 2000
SEED    ?= 1
CLK_MHZ ?= 250
OUT     ?= out

RTL     := rtl/itch_parser.v rtl/order_book.v rtl/strategy.v rtl/risk_gate.v \
           rtl/order_encoder.v rtl/latency_unit.v rtl/tick_to_trade.v
GFLAGS  := $(shell python3 sim/config.py --gflags)
SIM_CFLAGS := $(shell python3 sim/config.py --cflags)

# -Wno-fatal keeps lint warnings from stopping the build; remove it once clean.
VFLAGS  := --cc --exe --build -j 0 -Wno-fatal -Wno-lint -Wno-style -Irtl \
           --top-module tick_to_trade $(GFLAGS)

.PHONY: all sim gen lint wave synth synth_ecp5 clean

all: sim

gen:
	python3 sim/gen_feed.py --n $(NMSG) --seed $(SEED) --outdir $(OUT)

build/sim_tick_to_trade: Makefile $(RTL) rtl/tt_defs.vh tb/tb_tick_to_trade.cpp sim/config.py
	verilator $(VFLAGS) --Mdir build $(RTL) tb/tb_tick_to_trade.cpp \
	    -CFLAGS "-std=gnu++17 -DVL_TIME_CONTEXT -DCLK_MHZ=$(CLK_MHZ) $(SIM_CFLAGS)" \
	    -o sim_tick_to_trade

sim: gen build/sim_tick_to_trade
	./build/sim_tick_to_trade $(OUT)

wave: gen
	mkdir -p build
	verilator $(VFLAGS) --trace --Mdir build_trace $(RTL) tb/tb_tick_to_trade.cpp \
	    -CFLAGS "-std=gnu++17 -DVL_TIME_CONTEXT -DCLK_MHZ=$(CLK_MHZ) $(SIM_CFLAGS) -DTRACE" \
	    -o sim_trace
	mkdir -p build
	./build_trace/sim_trace $(OUT)
	@echo "Waveform written to build/wave.vcd (open with: gtkwave build/wave.vcd)"

lint:
	verilator --lint-only -Wall -Wno-fatal -Irtl --top-module tick_to_trade $(GFLAGS) $(RTL)

synth:
	mkdir -p build
	yosys -l build/synth_generic.log -s synth/synth_generic.ys

synth_ecp5:
	mkdir -p build
	yosys -l build/synth_ecp5.log -s synth/synth_ecp5.ys

clean:
	rm -rf build build_trace

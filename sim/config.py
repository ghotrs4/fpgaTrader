"""
config.py - single source of truth for design parameters shared by the RTL
(via Verilator -G flags) and the Python reference model / feed generator.

Run `python3 sim/config.py --gflags` to print the Verilator parameter overrides
(the Makefile does this automatically), so the RTL and the model cannot drift
apart on numeric parameters. `--cflags` prints configuration values needed by
the C++ testbench.

Wire-format bytes and reason codes are duplicated in rtl/tt_defs.vh; change
both together if you ever change them.
"""
import sys

# ---- order book geometry ----------------------------------------------------
BASE_PRICE = 10000      # lowest price (in ticks) inside the book window
NLEVELS    = 64         # number of price levels (power of two)
LVL_BITS   = 6          # log2(NLEVELS)
OID_BITS   = 8          # order table slots = 2**OID_BITS

# ---- strategy ---------------------------------------------------------------
ORDER_QTY  = 10         # quantity of every order the strategy sends
IMB_K      = 2          # imbalance multiple (bid qty >= K * ask qty -> buy)

# ---- risk gate --------------------------------------------------------------
MAX_QTY    = 100        # fat-finger size limit
COLLAR     = 3          # max |price - mid| in ticks
MAX_POS    = 50         # max absolute position
MIN_GAP    = 16         # min cycles between accepted orders

# ---- pipeline timing contract (must match the RTL) --------------------------
# Risk gate samples `kill` in the cycle sig_valid is high, which is
# ingress_ts + RISK_EVAL_DELAY. See header of rtl/tick_to_trade.v.
RISK_EVAL_DELAY = 4
MSG_BYTES       = 8

# ---- wire format -----------------------------------------------------------
WIRE_ADD    = 0x41      # 'A'
WIRE_CANCEL = 0x58      # 'X'
WIRE_EXEC   = 0x45      # 'E'
WIRE_BUY    = 0x42      # 'B'
WIRE_SELL   = 0x53      # 'S'
WIRE_ORDER  = 0x4F      # 'O'

EV_ADD, EV_CANCEL, EV_EXEC = 1, 2, 3

# ---- risk reason codes ---------------------------------------------------------
RSN_PASS, RSN_KILL, RSN_SIZE, RSN_COLLAR, RSN_POSITION, RSN_RATE = 0, 1, 2, 3, 4, 5
RSN_NAMES = {
    RSN_PASS: "PASS", RSN_KILL: "KILL", RSN_SIZE: "SIZE",
    RSN_COLLAR: "COLLAR", RSN_POSITION: "POSITION", RSN_RATE: "RATE",
}


def gflags():
    """Verilator -G overrides for the top-level parameters."""
    params = {
        "BASE_PRICE": BASE_PRICE, "NLEVELS": NLEVELS, "LVL_BITS": LVL_BITS,
        "OID_BITS": OID_BITS, "ORDER_QTY": ORDER_QTY, "IMB_K": IMB_K,
        "MAX_QTY": MAX_QTY, "COLLAR": COLLAR, "MAX_POS": MAX_POS,
        "MIN_GAP": MIN_GAP,
    }
    return " ".join("-G%s=%d" % (k, v) for k, v in params.items())


def cflags():
    """C++ flags for configuration values needed by the testbench."""
    return "-DIMB_K=%d" % IMB_K


if __name__ == "__main__":
    if "--gflags" in sys.argv:
        print(gflags())
    elif "--cflags" in sys.argv:
        print(cflags())
    else:
        print(__doc__)

#!/usr/bin/env python3
"""
gen_feed.py - synthetic market data generator + golden-output writer.

Generates a random but well-formed order flow (adds, cancels, executes, plus a
few deliberately bad messages), runs it through the Python reference model and
writes everything the Verilator testbench needs into --outdir:

    feed.txt              stimulus for the testbench
    expected_events.txt   what itch_parser must emit
    expected_tob.txt      what order_book must publish
    expected_risk.txt     what risk_gate must decide
    expected_orders.txt   what order_encoder must transmit
    expected_summary.txt  end-of-run counters

File formats are whitespace-separated decimal numbers, one record per line.

feed.txt
    line 1 : <num_messages> <kill_lo_cycle> <kill_hi_cycle>
    line 2+: <idle_gap_cycles> <b0> <b1> ... <b7>        (bytes in decimal)

The kill switch window is placed automatically around the middle of the
trading activity (so you can see KILL rejections) unless --kill-start is given.

Usage:
    python3 sim/gen_feed.py --n 2000 --seed 1 --outdir out
"""
import argparse
import collections
import os
import random
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import config as C                      # noqa: E402
from ref_model import Pipeline          # noqa: E402


# ----------------------------------------------------------------------------
# message construction
# ----------------------------------------------------------------------------
def encode(mtype, side_byte, oid, price, qty):
    return bytes([mtype, side_byte, (oid >> 8) & 255, oid & 255,
                  (price >> 8) & 255, price & 255, (qty >> 8) & 255, qty & 255])


def side_byte(side):
    return C.WIRE_BUY if side else C.WIRE_SELL


def free_slot(rng, book):
    nslots = 1 << C.OID_BITS
    while True:
        s = rng.randrange(nslots)
        if s not in book.orders:
            return s


def pick_price(rng, book, side, center):
    """Pick a price near the centre that cannot cross the opposite best."""
    if side:                                   # bid below centre
        lo, hi = center - 8, center - 1
        ba = book.best_ask_price()
        if ba is not None:
            hi = min(hi, ba - 1)
        if lo > hi:
            return None
        # bias towards the top of the book
        return hi - min(int(rng.expovariate(0.6)), hi - lo)
    lo, hi = center + 1, center + 8            # ask above centre
    bb = book.best_bid_price()
    if bb is not None:
        lo = max(lo, bb + 1)
    if lo > hi:
        return None
    return lo + min(int(rng.expovariate(0.6)), hi - lo)


def make_add(rng, book, center):
    side = rng.randrange(2)
    price = pick_price(rng, book, side, center)
    if price is None:
        side ^= 1
        price = pick_price(rng, book, side, center)
    if price is None:
        return None
    return "add", encode(C.WIRE_ADD, side_byte(side), free_slot(rng, book),
                         price, rng.randint(1, 50))


def pick_victim(rng, book):
    """Pick a live order to cancel/execute. Biased towards the best bid/ask
    levels so the spread keeps opening and closing (a realistic book churns at
    the top). The bias is strongest when the spread is tight."""
    bi, ai = book.best_bid_idx(), book.best_ask_idx()
    tight = bi is not None and ai is not None and (ai - bi) <= 1
    p_top = 0.85 if tight else 0.35
    if rng.random() < p_top:
        top = sorted(s for s, (side, idx, _) in book.orders.items()
                     if (side and idx == bi) or (not side and idx == ai))
        if top:
            return rng.choice(top)
    return rng.choice(sorted(book.orders))


def make_cancel(rng, book):
    if not book.orders:
        return None
    slot = pick_victim(rng, book)
    side = book.orders[slot][0]
    return "cancel", encode(C.WIRE_CANCEL, side_byte(side), slot, 0, 0)


def make_exec(rng, book):
    if not book.orders:
        return None
    slot = pick_victim(rng, book)
    side, _, rem = book.orders[slot]
    r = rng.random()
    if r < 0.5:
        qty = rem                               # full fill
    elif r < 0.95:
        qty = rng.randint(1, rem)               # partial (or full) fill
    else:
        qty = rem + rng.randint(1, 5)           # over-fill: clamps to remaining
    return "exec", encode(C.WIRE_EXEC, side_byte(side), slot, 0, qty)


def make_junk(rng, book, center):
    """Messages the design must survive without corrupting state."""
    kind = rng.choice(["badtype", "dup_add", "cancel_unknown",
                       "exec_unknown", "add_out_of_window", "add_zero_qty"])
    if kind == "badtype":
        return "junk_badtype", encode(0x5A, C.WIRE_BUY, 1, center, 5)
    if kind == "dup_add" and book.orders:
        slot = rng.choice(sorted(book.orders))
        return "junk_dup_add", encode(C.WIRE_ADD, C.WIRE_BUY, slot, center, 5)
    if kind == "cancel_unknown":
        return "junk_cancel_unknown", encode(C.WIRE_CANCEL, C.WIRE_BUY, free_slot(rng, book), 0, 0)
    if kind == "exec_unknown":
        return "junk_exec_unknown", encode(C.WIRE_EXEC, C.WIRE_SELL, free_slot(rng, book), 0, 5)
    if kind == "add_zero_qty":
        return "junk_add_zero", encode(C.WIRE_ADD, C.WIRE_BUY, free_slot(rng, book), center - 2, 0)
    # out-of-window add (also the fallback for dup_add with an empty book)
    px = rng.choice([C.BASE_PRICE - 3, C.BASE_PRICE + C.NLEVELS + 3])
    return "junk_oow_add", encode(C.WIRE_ADD, C.WIRE_BUY, free_slot(rng, book), px, 5)


def next_message(rng, book, center):
    nlive = len(book.orders)
    if rng.random() < 0.05:
        return make_junk(rng, book, center)
    if nlive < 6:
        kind = "add"
    elif nlive > 120:
        kind = rng.choice(["cancel", "exec"])
    else:
        kind = rng.choices(["add", "cancel", "exec"], [40, 25, 35])[0]
    m = {"add": lambda: make_add(rng, book, center),
         "cancel": lambda: make_cancel(rng, book),
         "exec": lambda: make_exec(rng, book)}[kind]()
    if m is None:
        m = make_add(rng, book, center) or make_junk(rng, book, center)
    return m


# ----------------------------------------------------------------------------
# one full generation pass
# ----------------------------------------------------------------------------
def generate(n, seed, kill_lo, kill_hi):
    """Returns (pipeline, feed_rows, total_cycles, message_mix).
    The book/strategy side is independent of the kill window, so the same seed
    always produces the same feed regardless of kill_lo/kill_hi."""
    rng = random.Random(seed)
    pipe = Pipeline(kill_lo, kill_hi)

    center = C.BASE_PRICE + C.NLEVELS // 2
    cycle = 0
    feed = []
    mix = collections.Counter()

    for i in range(n):
        if i % 50 == 0:                                   # slow random walk of the centre
            center += rng.choice((-1, 0, 1))
            center = min(max(center, C.BASE_PRICE + 24), C.BASE_PRICE + 40)

        gap = rng.choices([0, 1, 2, 3], [50, 25, 15, 10])[0]
        kind, msg = next_message(rng, pipe.book, center)
        mix[kind] += 1

        start = cycle + gap                               # cycle of first byte
        ts = start + C.MSG_BYTES - 1                      # cycle of last byte
        pipe.process(msg, ts)
        assert not pipe.book.is_crossed(), "generator produced a crossed book"

        feed.append([gap] + list(msg))
        cycle = start + C.MSG_BYTES

    return pipe, feed, cycle, mix


def write_lines(path, rows):
    with open(path, "w") as f:
        for r in rows:
            f.write(" ".join(str(x) for x in r) + "\n")


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--n", type=int, default=2000, help="number of messages")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--outdir", default="out")
    ap.add_argument("--kill-start", type=int, default=None,
                    help="cycle at which the kill switch turns on "
                         "(default: auto, placed on the middle signal)")
    ap.add_argument("--kill-len", type=int, default=400,
                    help="how many cycles kill stays asserted (0 = never)")
    args = ap.parse_args()

    os.makedirs(args.outdir, exist_ok=True)

    # Pass 1 (no kill) only to learn when signals happen; pass 2 is the real one.
    if args.kill_len <= 0:
        kill_lo = kill_hi = 0
    elif args.kill_start is not None:
        kill_lo, kill_hi = args.kill_start, args.kill_start + args.kill_len
    else:
        probe, _, _, _ = generate(args.n, args.seed, 0, 0)
        if probe.risk_recs:
            mid_ts = probe.risk_recs[len(probe.risk_recs) // 2][0]
            kill_lo = max(0, mid_ts - 40)
        else:
            kill_lo = 4 * args.n
        kill_hi = kill_lo + args.kill_len

    pipe, feed, total_cycles, mix = generate(args.n, args.seed, kill_lo, kill_hi)

    # ---- write stimulus and golden outputs ----------------------------------
    d = args.outdir
    with open(os.path.join(d, "feed.txt"), "w") as f:
        f.write("%d %d %d\n" % (args.n, kill_lo, kill_hi))
        for row in feed:
            f.write(" ".join(str(x) for x in row) + "\n")

    write_lines(os.path.join(d, "expected_events.txt"), pipe.events)
    write_lines(os.path.join(d, "expected_tob.txt"), pipe.tob)
    write_lines(os.path.join(d, "expected_risk.txt"), pipe.risk_recs)
    write_lines(os.path.join(d, "expected_orders.txt"), pipe.orders)

    with open(os.path.join(d, "expected_summary.txt"), "w") as f:
        f.write("n_messages %d\n" % args.n)
        f.write("n_events %d\n" % len(pipe.events))
        f.write("n_signals %d\n" % pipe.signals)
        f.write("n_orders %d\n" % len(pipe.orders))
        f.write("book_rej %d\n" % pipe.book.rej)
        f.write("position %d\n" % pipe.risk.position)

    # ---- human-readable report ----------------------------------------------
    reasons = collections.Counter(r[2] for r in pipe.risk_recs)
    print("Generated %d messages over %d cycles -> %s/" % (args.n, total_cycles, d))
    print("  message mix      :", dict(sorted(mix.items())))
    print("  parser drops     :", pipe.dropped_by_parser)
    print("  book rejects     :", pipe.book.rej)
    print("  strategy signals :", pipe.signals)
    print("  risk decisions   :", {C.RSN_NAMES[k]: v for k, v in sorted(reasons.items())})
    print("  orders sent      :", len(pipe.orders))
    print("  final position   :", pipe.risk.position)
    print("  kill window      : cycles [%d, %d)" % (kill_lo, kill_hi))


if __name__ == "__main__":
    main()

"""
ref_model.py - bit-accurate Python reference model of the tick-to-trade RTL.

Each class mirrors one RTL module and implements exactly the same rules
(including how rejects are handled), so the output of `Pipeline` is the
"golden" answer the Verilator testbench compares the hardware against.

    parse()       <->  rtl/itch_parser.v
    Book          <->  rtl/order_book.v
    strategy()    <->  rtl/strategy.v
    RiskGate      <->  rtl/risk_gate.v
    Pipeline      <->  rtl/tick_to_trade.v (plus order_encoder.v bookkeeping)

Timestamps: `ts` is the cycle index of the LAST byte of a message, counting
from the first clock edge after reset is released (cycle 0).
"""
import config as C


# ----------------------------------------------------------------------------
# parser
# ----------------------------------------------------------------------------
def parse(msg):
    """8 raw bytes -> event dict, or None if the type byte is unknown."""
    etype = {C.WIRE_ADD: C.EV_ADD,
             C.WIRE_CANCEL: C.EV_CANCEL,
             C.WIRE_EXEC: C.EV_EXEC}.get(msg[0])
    if etype is None:
        return None
    return {
        "type":  etype,
        "side":  1 if msg[1] == C.WIRE_BUY else 0,
        "oid":   (msg[2] << 8) | msg[3],
        "price": (msg[4] << 8) | msg[5],
        "qty":   (msg[6] << 8) | msg[7],
    }


# ----------------------------------------------------------------------------
# order book
# ----------------------------------------------------------------------------
class Book:
    def __init__(self):
        self.bid = [0] * C.NLEVELS          # aggregate qty per level
        self.ask = [0] * C.NLEVELS
        self.orders = {}                    # slot -> [side, level_idx, remaining]
        self.rej = 0                        # rejected-event counter (16-bit)

    def _slot(self, oid):
        return oid & ((1 << C.OID_BITS) - 1)

    def _reject(self):
        self.rej = (self.rej + 1) & 0xFFFF

    def apply(self, ev):
        slot = self._slot(ev["oid"])
        t = ev["type"]

        if t == C.EV_ADD:
            price = ev["price"]
            in_window = price >= C.BASE_PRICE and (price - C.BASE_PRICE) < C.NLEVELS
            if slot not in self.orders and in_window and ev["qty"] != 0:
                idx = price - C.BASE_PRICE
                self.orders[slot] = [ev["side"], idx, ev["qty"]]
                (self.bid if ev["side"] else self.ask)[idx] += ev["qty"]
            else:
                self._reject()

        elif t == C.EV_CANCEL:
            if slot in self.orders:
                side, idx, rem = self.orders.pop(slot)
                (self.bid if side else self.ask)[idx] -= rem
            else:
                self._reject()

        elif t == C.EV_EXEC:
            if slot in self.orders:
                side, idx, rem = self.orders[slot]
                eq = rem if ev["qty"] >= rem else ev["qty"]
                (self.bid if side else self.ask)[idx] -= eq
                if ev["qty"] >= rem:
                    del self.orders[slot]
                else:
                    self.orders[slot][2] = rem - ev["qty"]
            else:
                self._reject()

    # -- helpers -------------------------------------------------------------
    def best_bid_idx(self):
        for i in range(C.NLEVELS - 1, -1, -1):
            if self.bid[i] != 0:
                return i
        return None

    def best_ask_idx(self):
        for i in range(C.NLEVELS):
            if self.ask[i] != 0:
                return i
        return None

    def best_bid_price(self):
        i = self.best_bid_idx()
        return None if i is None else C.BASE_PRICE + i

    def best_ask_price(self):
        i = self.best_ask_idx()
        return None if i is None else C.BASE_PRICE + i

    def tob(self):
        """(bb_valid, bb_price, bb_qty, ba_valid, ba_price, ba_qty); zeros if empty."""
        bi, ai = self.best_bid_idx(), self.best_ask_idx()
        bb = (1, C.BASE_PRICE + bi, self.bid[bi]) if bi is not None else (0, 0, 0)
        ba = (1, C.BASE_PRICE + ai, self.ask[ai]) if ai is not None else (0, 0, 0)
        return bb + ba

    def is_crossed(self):
        bi, ai = self.best_bid_idx(), self.best_ask_idx()
        return bi is not None and ai is not None and bi >= ai


# ----------------------------------------------------------------------------
# strategy
# ----------------------------------------------------------------------------
def strategy(tob):
    """Top-of-book imbalance rule. Returns dict or None."""
    bbv, bbp, bbq, bav, bap, baq = tob
    if not (bbv and bav):
        return None
    bid_heavy = bbq >= C.IMB_K * baq
    ask_heavy = baq >= C.IMB_K * bbq
    ref = (bbp + bap) >> 1
    if bid_heavy and (bbp + 1) < bap:
        return {"side": 1, "price": bbp + 1, "qty": C.ORDER_QTY, "ref": ref}
    if ask_heavy and (bap - 1) > bbp:
        return {"side": 0, "price": bap - 1, "qty": C.ORDER_QTY, "ref": ref}
    return None


# ----------------------------------------------------------------------------
# risk gate
# ----------------------------------------------------------------------------
class RiskGate:
    def __init__(self):
        self.position = 0
        self.have_last = False
        self.last_ok_ts = 0

    def check(self, sig, ts, kill):
        """Returns (passed, reason). Priority: KILL, SIZE, COLLAR, POSITION, RATE."""
        if kill:
            return False, C.RSN_KILL
        if sig["qty"] == 0 or sig["qty"] > C.MAX_QTY:
            return False, C.RSN_SIZE
        if abs(sig["price"] - sig["ref"]) > C.COLLAR:
            return False, C.RSN_COLLAR
        new_pos = self.position + (sig["qty"] if sig["side"] else -sig["qty"])
        if abs(new_pos) > C.MAX_POS:
            return False, C.RSN_POSITION
        if self.have_last and (ts - self.last_ok_ts) < C.MIN_GAP:
            return False, C.RSN_RATE
        # accepted
        self.position = new_pos
        self.have_last = True
        self.last_ok_ts = ts
        return True, C.RSN_PASS


# ----------------------------------------------------------------------------
# whole pipeline
# ----------------------------------------------------------------------------
class Pipeline:
    """Feed it 8-byte messages with their ingress timestamps; it records what
    every RTL stage should output."""

    def __init__(self, kill_lo=0, kill_hi=0):
        self.book = Book()
        self.risk = RiskGate()
        self.kill_lo, self.kill_hi = kill_lo, kill_hi

        self.events = []     # (type, side, oid, price, qty, ts)
        self.tob = []        # (ts, bbv, bbp, bbq, bav, bap, baq)
        self.risk_recs = []  # (ts, pass, reason, side, price, qty)
        self.orders = []     # (ts, oid, side, price, qty)
        self.signals = 0
        self.dropped_by_parser = 0
        self.sent = 0

    def kill_active(self, cycle):
        return self.kill_lo <= cycle < self.kill_hi

    def process(self, msg, ts):
        ev = parse(msg)
        if ev is None:
            self.dropped_by_parser += 1
            return
        self.events.append((ev["type"], ev["side"], ev["oid"], ev["price"], ev["qty"], ts))

        self.book.apply(ev)
        tob = self.book.tob()
        self.tob.append((ts,) + tob)

        sig = strategy(tob)
        if sig is None:
            return
        self.signals += 1

        kill = self.kill_active(ts + C.RISK_EVAL_DELAY)
        ok, reason = self.risk.check(sig, ts, kill)
        self.risk_recs.append((ts, int(ok), reason, sig["side"], sig["price"], sig["qty"]))

        if ok:
            self.sent = (self.sent + 1) & 0xFFFF
            self.orders.append((ts, self.sent, sig["side"], sig["price"], sig["qty"]))

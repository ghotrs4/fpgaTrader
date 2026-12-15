// =============================================================================
// order_book.v - limit order book with top-of-book output
//
// Baseline design (correctness first, no cleverness):
//   * Fixed price window [BASE_PRICE, BASE_PRICE + NLEVELS - 1], direct-indexed.
//   * Two arrays of aggregate quantity per level: bid_qty[] and ask_qty[].
//   * An order table indexed by the low OID_BITS bits of the order id, so
//     cancels and executes can find their price level and remaining quantity.
//   * Best bid / best ask are found by a combinational scan over all levels,
//     then registered. (Swap for a bitmap + priority encoder to scale up.)
//
// Event handling
//   ADD    : rejected if order id slot already live, qty == 0, or price is
//            outside the window; otherwise adds qty to the level.
//   CANCEL : removes the order's remaining qty (rejected if id not live).
//   EXEC   : reduces the order by ev_qty (clamped to remaining). If
//            ev_qty >= remaining the order is removed. Rejected if id not live.
//   Rejected events increment rej_count; the book is unchanged.
//
// The book does NOT match crossing orders; the feed is assumed to be a
// non-crossing stream (as a real exchange feed would be).
//
// Pipeline timing (relative to the cycle T in which ev_valid is high):
//   T   : event sampled, arrays updated at end of T
//   T+1 : updated arrays visible, best bid/ask scan computed (combinational)
//   T+2 : tob_valid pulses with registered top-of-book
// So: 2 cycles from event in to top-of-book out.
// =============================================================================
`include "tt_defs.vh"

module order_book #(
    parameter [15:0] BASE_PRICE = 16'd10000,
    parameter        NLEVELS    = 64,     // number of price levels (power of 2)
    parameter        LVL_BITS   = 6,      // log2(NLEVELS)
    parameter        OID_BITS   = 8       // order table has 2**OID_BITS slots
)(
    input  wire        clk,
    input  wire        rst,

    // event input (from itch_parser)
    input  wire        ev_valid,
    input  wire [1:0]  ev_type,
    input  wire        ev_side,       // 1 = buy, 0 = sell
    input  wire [15:0] ev_oid,
    input  wire [15:0] ev_price,
    input  wire [15:0] ev_qty,
    input  wire [31:0] ev_ts,

    // top-of-book output (tob_valid pulses once per input event)
    output reg         tob_valid,
    output reg         bb_valid,      // best bid exists
    output reg  [15:0] bb_price,
    output reg  [31:0] bb_qty,
    output reg         ba_valid,      // best ask exists
    output reg  [15:0] ba_price,
    output reg  [31:0] ba_qty,
    output reg  [31:0] tob_ts,        // ingress timestamp carried through

    output reg  [15:0] rej_count      // number of rejected events
);

    localparam NORD = (1 << OID_BITS);

    // ---- storage ------------------------------------------------------------
    reg [31:0]         bid_qty   [0:NLEVELS-1];
    reg [31:0]         ask_qty   [0:NLEVELS-1];

    reg                ord_valid [0:NORD-1];
    reg                ord_side  [0:NORD-1];
    reg [LVL_BITS-1:0] ord_idx   [0:NORD-1];
    reg [15:0]         ord_qty   [0:NORD-1];

    // ---- pipeline sidebands ---------------------------------------------------
    reg        upd_d;
    reg [31:0] ts_d;

    // ---- scratch variables (blocking, used inside the clocked block) --------
    integer            k;
    reg [OID_BITS-1:0] oid;
    reg [LVL_BITS-1:0] idx;
    reg [LVL_BITS-1:0] oidx;
    reg [15:0]         rem;
    reg [15:0]         eq;
    reg                in_window;

    // ---- book update ----------------------------------------------------------
    always @(posedge clk) begin
        if (rst) begin
            for (k = 0; k < NLEVELS; k = k + 1) begin
                bid_qty[k] <= 32'd0;
                ask_qty[k] <= 32'd0;
            end
            for (k = 0; k < NORD; k = k + 1) begin
                ord_valid[k] <= 1'b0;
            end
            upd_d     <= 1'b0;
            ts_d      <= 32'd0;
            rej_count <= 16'd0;
        end else begin
            upd_d <= ev_valid;
            ts_d  <= ev_ts;

            if (ev_valid) begin
                oid = ev_oid[OID_BITS-1:0];

                case (ev_type)
                    `EV_ADD: begin
                        in_window = (ev_price >= BASE_PRICE) &&
                                    ((ev_price - BASE_PRICE) < NLEVELS);
                        idx = ev_price - BASE_PRICE;
                        if (!ord_valid[oid] && in_window && (ev_qty != 16'd0)) begin
                            ord_valid[oid] <= 1'b1;
                            ord_side[oid]  <= ev_side;
                            ord_idx[oid]   <= idx;
                            ord_qty[oid]   <= ev_qty;
                            if (ev_side)
                                bid_qty[idx] <= bid_qty[idx] + {16'd0, ev_qty};
                            else
                                ask_qty[idx] <= ask_qty[idx] + {16'd0, ev_qty};
                        end else begin
                            rej_count <= rej_count + 16'd1;
                        end
                    end

                    `EV_CANCEL: begin
                        if (ord_valid[oid]) begin
                            oidx = ord_idx[oid];
                            ord_valid[oid] <= 1'b0;
                            if (ord_side[oid])
                                bid_qty[oidx] <= bid_qty[oidx] - {16'd0, ord_qty[oid]};
                            else
                                ask_qty[oidx] <= ask_qty[oidx] - {16'd0, ord_qty[oid]};
                        end else begin
                            rej_count <= rej_count + 16'd1;
                        end
                    end

                    `EV_EXEC: begin
                        if (ord_valid[oid]) begin
                            oidx = ord_idx[oid];
                            rem  = ord_qty[oid];
                            eq   = (ev_qty >= rem) ? rem : ev_qty;
                            if (ord_side[oid])
                                bid_qty[oidx] <= bid_qty[oidx] - {16'd0, eq};
                            else
                                ask_qty[oidx] <= ask_qty[oidx] - {16'd0, eq};
                            if (ev_qty >= rem)
                                ord_valid[oid] <= 1'b0;
                            else
                                ord_qty[oid]   <= rem - ev_qty;
                        end else begin
                            rej_count <= rej_count + 16'd1;
                        end
                    end

                    default: ;
                endcase
            end
        end
    end

    // ---- best bid / best ask scan (combinational) -------------------------
    integer            i;
    reg                bb_found;
    reg                ba_found;
    reg [LVL_BITS-1:0] bb_idx_c;
    reg [LVL_BITS-1:0] ba_idx_c;

    always @* begin
        bb_found = 1'b0;
        bb_idx_c = {LVL_BITS{1'b0}};
        // ascending loop: the last non-empty level assigned is the HIGHEST bid
        for (i = 0; i < NLEVELS; i = i + 1) begin
            if (bid_qty[i] != 32'd0) begin
                bb_found = 1'b1;
                bb_idx_c = i[LVL_BITS-1:0];
            end
        end

        ba_found = 1'b0;
        ba_idx_c = {LVL_BITS{1'b0}};
        // descending loop: the last non-empty level assigned is the LOWEST ask
        for (i = NLEVELS - 1; i >= 0; i = i - 1) begin
            if (ask_qty[i] != 32'd0) begin
                ba_found = 1'b1;
                ba_idx_c = i[LVL_BITS-1:0];
            end
        end
    end

    // ---- registered top-of-book output --------------------------------------
    always @(posedge clk) begin
        if (rst) begin
            tob_valid <= 1'b0;
            tob_ts    <= 32'd0;
            bb_valid  <= 1'b0;
            bb_price  <= 16'd0;
            bb_qty    <= 32'd0;
            ba_valid  <= 1'b0;
            ba_price  <= 16'd0;
            ba_qty    <= 32'd0;
        end else begin
            tob_valid <= upd_d;
            tob_ts    <= ts_d;

            bb_valid  <= bb_found;
            bb_price  <= bb_found ? (BASE_PRICE + {{(16-LVL_BITS){1'b0}}, bb_idx_c}) : 16'd0;
            bb_qty    <= bb_found ? bid_qty[bb_idx_c] : 32'd0;

            ba_valid  <= ba_found;
            ba_price  <= ba_found ? (BASE_PRICE + {{(16-LVL_BITS){1'b0}}, ba_idx_c}) : 16'd0;
            ba_qty    <= ba_found ? ask_qty[ba_idx_c] : 32'd0;
        end
    end

endmodule

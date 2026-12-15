// =============================================================================
// strategy.v - top-of-book imbalance strategy (deliberately trivial)
//
// Rule, evaluated every time the book publishes a new top-of-book:
//   * Needs both a best bid and a best ask.
//   * BID-heavy  (bb_qty >= IMB_K * ba_qty) and there is room inside the
//     spread (bb_price + 1 < ba_price)  ->  BUY  at bb_price + 1
//   * ASK-heavy  (ba_qty >= IMB_K * bb_qty) and there is room inside the
//     spread (ba_price - 1 > bb_price)  ->  SELL at ba_price - 1
//   * Otherwise: no signal.
// Order quantity is the constant ORDER_QTY.
//
// The point of this module is the architecture (registered, fixed latency,
// sidebands carried along), not the alpha. Replace the decision logic freely
// but keep the output interface so risk_gate / encoder keep working.
//
// sig_ref is a reference price (the mid, rounded down) that the risk gate uses
// for its price-collar check.
//
// Latency: 1 cycle (registered output).
// =============================================================================
module strategy #(
    parameter [15:0] ORDER_QTY = 16'd10,
    parameter        IMB_K     = 2
)(
    input  wire        clk,
    input  wire        rst,

    // top-of-book input (from order_book)
    input  wire        tob_valid,
    input  wire        bb_valid,
    input  wire [15:0] bb_price,
    input  wire [31:0] bb_qty,
    input  wire        ba_valid,
    input  wire [15:0] ba_price,
    input  wire [31:0] ba_qty,
    input  wire [31:0] tob_ts,

    // trade signal output (1-cycle pulse on sig_valid)
    output reg         sig_valid,
    output reg         sig_side,      // 1 = buy, 0 = sell
    output reg  [15:0] sig_price,
    output reg  [15:0] sig_qty,
    output reg  [15:0] sig_ref,       // mid price for collar check
    output reg  [31:0] sig_ts
);

    wire        both       = bb_valid & ba_valid;
    wire        bid_heavy  = (bb_qty >= (IMB_K * ba_qty));
    wire        ask_heavy  = (ba_qty >= (IMB_K * bb_qty));
    wire        room_buy   = ((bb_price + 16'd1) < ba_price);
    wire        room_sell  = ((ba_price - 16'd1) > bb_price);
    wire [16:0] px_sum     = {1'b0, bb_price} + {1'b0, ba_price};

    wire        do_buy     = both & bid_heavy & room_buy;
    wire        do_sell    = both & ask_heavy & room_sell;

    always @(posedge clk) begin
        if (rst) begin
            sig_valid <= 1'b0;
            sig_side  <= 1'b0;
            sig_price <= 16'd0;
            sig_qty   <= 16'd0;
            sig_ref   <= 16'd0;
            sig_ts    <= 32'd0;
        end else begin
            sig_valid <= tob_valid & (do_buy | do_sell);
            sig_side  <= do_buy;
            sig_price <= do_buy ? (bb_price + 16'd1) : (ba_price - 16'd1);
            sig_qty   <= ORDER_QTY;
            sig_ref   <= px_sum[16:1];
            sig_ts    <= tob_ts;
        end
    end

endmodule

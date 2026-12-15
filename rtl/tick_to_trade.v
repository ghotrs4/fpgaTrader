// =============================================================================
// tick_to_trade.v - top level: market data in, orders out
//
//   in_valid/in_data --> itch_parser --> order_book --> strategy
//                                                          |
//   tx_valid/tx_data <-- order_encoder <-- (pass only) <-- risk_gate <-- kill
//                              |
//                        latency_unit (tx_start/tx_ts vs free-running counter)
//
// Single clock domain. No back-pressure anywhere (exchange feeds cannot be
// paused), so every stage must keep up with the input rate.
//
// Pipeline depth (cycle L = cycle the LAST byte of a message is on in_data):
//   L+1  parser event valid
//   L+3  top-of-book valid
//   L+4  strategy signal valid
//   L+5  risk decision valid
//   L+6  first byte of the order on tx_data   -> tick-to-trade = 6 cycles
//
// Most outputs are debug taps so the testbench can check every stage against
// the Python reference model. In a real build you would leave only the
// tx_* ports (and maybe a few counters) connected to the outside world.
// =============================================================================
`include "tt_defs.vh"

module tick_to_trade #(
    parameter [15:0] BASE_PRICE = 16'd10000,
    parameter        NLEVELS    = 64,
    parameter        LVL_BITS   = 6,
    parameter        OID_BITS   = 8,
    parameter [15:0] ORDER_QTY  = 16'd10,
    parameter        IMB_K      = 2,
    parameter [15:0] MAX_QTY    = 16'd100,
    parameter [15:0] COLLAR     = 16'd3,
    parameter [31:0] MAX_POS    = 32'd50,
    parameter [31:0] MIN_GAP    = 32'd16
)(
    input  wire        clk,
    input  wire        rst,

    // ---- market data in (one byte per cycle) --------------------------------
    input  wire        in_valid,
    input  wire [7:0]  in_data,

    // ---- control ------------------------------------------------------------
    input  wire        kill,

    // ---- order stream out ---------------------------------------------------
    output wire        tx_valid,
    output wire [7:0]  tx_data,

    // ---- debug taps: parser ---------------------------------------------------
    output wire        ev_valid,
    output wire [1:0]  ev_type,
    output wire        ev_side,
    output wire [15:0] ev_oid,
    output wire [15:0] ev_price,
    output wire [15:0] ev_qty,
    output wire [31:0] ev_ts,

    // ---- debug taps: order book -----------------------------------------------
    output wire        tob_valid,
    output wire        bb_valid,
    output wire [15:0] bb_price,
    output wire [31:0] bb_qty,
    output wire        ba_valid,
    output wire [15:0] ba_price,
    output wire [31:0] ba_qty,
    output wire [31:0] tob_ts,
    output wire [15:0] book_rej_count,

    // ---- debug taps: strategy -------------------------------------------------
    output wire        sig_valid,

    // ---- debug taps: risk gate ------------------------------------------------
    output wire        rg_valid,
    output wire        rg_pass,
    output wire [2:0]  rg_reason,
    output wire        rg_side,
    output wire [15:0] rg_price,
    output wire [15:0] rg_qty,
    output wire [31:0] rg_ts,
    output wire signed [31:0] position,

    // ---- debug taps: encoder / latency ------------------------------------------
    output wire        tx_start,
    output wire [31:0] tx_ts,
    output wire [15:0] sent_count,
    output wire [15:0] overrun_count,

    output wire        lat_valid,
    output wire [31:0] lat_cycles,
    output wire [31:0] lat_min,
    output wire [31:0] lat_max,
    output wire [31:0] lat_count,
    output wire [63:0] lat_sum,
    input  wire [3:0]  hist_sel,
    output wire [31:0] hist_val
);

    // ---- free-running cycle counter (source of all timestamps) ------------
    reg [31:0] now;
    always @(posedge clk) begin
        if (rst) now <= 32'd0;
        else     now <= now + 32'd1;
    end

    // ---- strategy -> risk gate wires ------------------------------------------
    wire        s_valid;
    wire        s_side;
    wire [15:0] s_price;
    wire [15:0] s_qty;
    wire [15:0] s_ref;
    wire [31:0] s_ts;

    assign sig_valid = s_valid;

    // ---- 1. parser ----------------------------------------------------------
    itch_parser u_parser (
        .clk      (clk),
        .rst      (rst),
        .in_valid (in_valid),
        .in_data  (in_data),
        .ts_now   (now),
        .ev_valid (ev_valid),
        .ev_type  (ev_type),
        .ev_side  (ev_side),
        .ev_oid   (ev_oid),
        .ev_price (ev_price),
        .ev_qty   (ev_qty),
        .ev_ts    (ev_ts)
    );

    // ---- 2. order book ------------------------------------------------------
    order_book #(
        .BASE_PRICE (BASE_PRICE),
        .NLEVELS    (NLEVELS),
        .LVL_BITS   (LVL_BITS),
        .OID_BITS   (OID_BITS)
    ) u_book (
        .clk       (clk),
        .rst       (rst),
        .ev_valid  (ev_valid),
        .ev_type   (ev_type),
        .ev_side   (ev_side),
        .ev_oid    (ev_oid),
        .ev_price  (ev_price),
        .ev_qty    (ev_qty),
        .ev_ts     (ev_ts),
        .tob_valid (tob_valid),
        .bb_valid  (bb_valid),
        .bb_price  (bb_price),
        .bb_qty    (bb_qty),
        .ba_valid  (ba_valid),
        .ba_price  (ba_price),
        .ba_qty    (ba_qty),
        .tob_ts    (tob_ts),
        .rej_count (book_rej_count)
    );

    // ---- 3. strategy --------------------------------------------------------
    strategy #(
        .ORDER_QTY (ORDER_QTY),
        .IMB_K     (IMB_K)
    ) u_strategy (
        .clk       (clk),
        .rst       (rst),
        .tob_valid (tob_valid),
        .bb_valid  (bb_valid),
        .bb_price  (bb_price),
        .bb_qty    (bb_qty),
        .ba_valid  (ba_valid),
        .ba_price  (ba_price),
        .ba_qty    (ba_qty),
        .tob_ts    (tob_ts),
        .sig_valid (s_valid),
        .sig_side  (s_side),
        .sig_price (s_price),
        .sig_qty   (s_qty),
        .sig_ref   (s_ref),
        .sig_ts    (s_ts)
    );

    // ---- 4. risk gate -------------------------------------------------------
    risk_gate #(
        .MAX_QTY (MAX_QTY),
        .COLLAR  (COLLAR),
        .MAX_POS (MAX_POS),
        .MIN_GAP (MIN_GAP)
    ) u_risk (
        .clk        (clk),
        .rst        (rst),
        .kill       (kill),
        .in_valid   (s_valid),
        .in_side    (s_side),
        .in_price   (s_price),
        .in_qty     (s_qty),
        .in_ref     (s_ref),
        .in_ts      (s_ts),
        .out_valid  (rg_valid),
        .out_pass   (rg_pass),
        .out_reason (rg_reason),
        .out_side   (rg_side),
        .out_price  (rg_price),
        .out_qty    (rg_qty),
        .out_ts     (rg_ts),
        .position   (position)
    );

    // ---- 5. order encoder (accepted orders only) ------------------------------
    order_encoder u_encoder (
        .clk           (clk),
        .rst           (rst),
        .in_valid      (rg_valid & rg_pass),
        .in_side       (rg_side),
        .in_price      (rg_price),
        .in_qty        (rg_qty),
        .in_ts         (rg_ts),
        .tx_valid      (tx_valid),
        .tx_data       (tx_data),
        .tx_start      (tx_start),
        .tx_ts         (tx_ts),
        .sent_count    (sent_count),
        .overrun_count (overrun_count)
    );

    // ---- 6. latency measurement ---------------------------------------------
    latency_unit u_latency (
        .clk         (clk),
        .rst         (rst),
        .now         (now),
        .start_valid (tx_start),
        .start_ts    (tx_ts),
        .lat_valid   (lat_valid),
        .lat_cycles  (lat_cycles),
        .lat_min     (lat_min),
        .lat_max     (lat_max),
        .lat_count   (lat_count),
        .lat_sum     (lat_sum),
        .hist_sel    (hist_sel),
        .hist_val    (hist_val)
    );

endmodule

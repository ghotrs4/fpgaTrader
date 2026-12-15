// =============================================================================
// order_encoder.v - turns accepted orders into an outgoing byte stream
//
// Takes only the ACCEPTED decisions from risk_gate (in_valid should already
// be gated with out_pass at the top level) and serialises each order as an
// 8-byte message, one byte per cycle, in the same layout as the input feed:
//
//   byte 0   : 'O'  (new order)
//   byte 1   : 'B' / 'S'
//   byte 2-3 : order id (assigned here: 1, 2, 3, ...)
//   byte 4-5 : price
//   byte 6-7 : quantity
//
// tx_start pulses together with the FIRST byte and carries tx_ts, the ingress
// timestamp of the market-data message that caused this order. The latency
// unit uses these two signals to measure tick-to-trade latency.
//
// Back-to-back orders closer than 8 cycles would overlap; such an order is
// dropped and counted in overrun_count. With an 8-byte input message this can
// not happen in the baseline (inputs are >= 8 cycles apart), and the risk
// gate's rate limit makes it even less likely.
//
// Latency: first byte is visible 1 cycle after in_valid.
// =============================================================================
`include "tt_defs.vh"

module order_encoder (
    input  wire        clk,
    input  wire        rst,

    // accepted order in
    input  wire        in_valid,
    input  wire        in_side,
    input  wire [15:0] in_price,
    input  wire [15:0] in_qty,
    input  wire [31:0] in_ts,

    // serial byte stream out
    output reg         tx_valid,
    output reg  [7:0]  tx_data,
    output reg         tx_start,       // high with the first byte of an order
    output reg  [31:0] tx_ts,          // ingress timestamp for that order

    output reg  [15:0] sent_count,
    output reg  [15:0] overrun_count
);

    reg        busy;
    reg [2:0]  cnt;
    reg [55:0] shift;                  // 7 bytes still to send after byte 0

    wire [15:0] next_oid = sent_count + 16'd1;

    always @(posedge clk) begin
        if (rst) begin
            tx_valid      <= 1'b0;
            tx_data       <= 8'd0;
            tx_start      <= 1'b0;
            tx_ts         <= 32'd0;
            sent_count    <= 16'd0;
            overrun_count <= 16'd0;
            busy          <= 1'b0;
            cnt           <= 3'd0;
            shift         <= 56'd0;
        end else begin
            tx_valid <= 1'b0;
            tx_start <= 1'b0;

            if (busy) begin
                // continue sending bytes 1..7
                tx_valid <= 1'b1;
                tx_data  <= shift[55:48];
                shift    <= {shift[47:0], 8'h00};
                cnt      <= cnt + 3'd1;
                if (cnt == 3'd7) busy <= 1'b0;
                if (in_valid) overrun_count <= overrun_count + 16'd1;
            end else if (in_valid) begin
                // start a new order: send byte 0 now, queue bytes 1..7
                tx_valid   <= 1'b1;
                tx_start   <= 1'b1;
                tx_data    <= `WIRE_ORDER;
                tx_ts      <= in_ts;
                sent_count <= next_oid;
                shift      <= {(in_side ? `WIRE_BUY : `WIRE_SELL),
                               next_oid, in_price, in_qty};
                cnt        <= 3'd1;
                busy       <= 1'b1;
            end
        end
    end

endmodule

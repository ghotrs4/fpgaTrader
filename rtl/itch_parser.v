// =============================================================================
// itch_parser.v - byte-stream market data parser (simplified ITCH-style)
//
// Consumes a feed one byte per cycle (in_valid/in_data) and emits one decoded
// event per 8-byte message. Wire format (big-endian):
//
//   byte 0   : message type  'A' add | 'X' cancel | 'E' execute
//   byte 1   : side          'B' buy  | 'S' sell
//   byte 2-3 : order id      (16 bit)
//   byte 4-5 : price         (16 bit, integer ticks)
//   byte 6-7 : quantity      (16 bit)
//
// Behaviour
//   - Messages are assumed to start byte-aligned right after reset. There is no
//     resynchronisation logic (upstream framing, e.g. UDP, is assumed).
//   - Unknown type bytes are silently dropped (no event emitted).
//   - ev_ts is the value of ts_now sampled on the LAST byte of the message.
//     This is the "ingress timestamp" carried through the whole pipeline.
//
// Latency: event is visible 1 cycle after the last byte is accepted.
// =============================================================================
`include "tt_defs.vh"

module itch_parser (
    input  wire        clk,
    input  wire        rst,

    // byte-stream input
    input  wire        in_valid,
    input  wire [7:0]  in_data,
    input  wire [31:0] ts_now,      // free-running cycle counter

    // decoded event output (1-cycle pulse on ev_valid)
    output reg         ev_valid,
    output reg  [1:0]  ev_type,     // `EV_ADD / `EV_CANCEL / `EV_EXEC
    output reg         ev_side,     // 1 = buy, 0 = sell
    output reg  [15:0] ev_oid,
    output reg  [15:0] ev_price,
    output reg  [15:0] ev_qty,
    output reg  [31:0] ev_ts        // ingress timestamp (cycle of last byte)
);

    reg [2:0]  cnt;        // byte index within message (0..7)
    reg [7:0]  b_type;
    reg        b_side;
    reg [15:0] r_oid;
    reg [15:0] r_price;
    reg [7:0]  b_qty_hi;

    always @(posedge clk) begin
        if (rst) begin
            cnt      <= 3'd0;
            b_type   <= 8'd0;
            b_side   <= 1'b0;
            r_oid    <= 16'd0;
            r_price  <= 16'd0;
            b_qty_hi <= 8'd0;
            ev_valid <= 1'b0;
            ev_type  <= `EV_NONE;
            ev_side  <= 1'b0;
            ev_oid   <= 16'd0;
            ev_price <= 16'd0;
            ev_qty   <= 16'd0;
            ev_ts    <= 32'd0;
        end else begin
            ev_valid <= 1'b0;

            if (in_valid) begin
                cnt <= cnt + 3'd1;      // wraps 7 -> 0 automatically

                case (cnt)
                    3'd0: b_type          <= in_data;
                    3'd1: b_side          <= (in_data == `WIRE_BUY);
                    3'd2: r_oid[15:8]     <= in_data;
                    3'd3: r_oid[7:0]      <= in_data;
                    3'd4: r_price[15:8]   <= in_data;
                    3'd5: r_price[7:0]    <= in_data;
                    3'd6: b_qty_hi        <= in_data;
                    3'd7: begin
                        // last byte: assemble and emit
                        ev_side  <= b_side;
                        ev_oid   <= r_oid;
                        ev_price <= r_price;
                        ev_qty   <= {b_qty_hi, in_data};
                        ev_ts    <= ts_now;
                        if (b_type == `WIRE_ADD) begin
                            ev_valid <= 1'b1;
                            ev_type  <= `EV_ADD;
                        end else if (b_type == `WIRE_CANCEL) begin
                            ev_valid <= 1'b1;
                            ev_type  <= `EV_CANCEL;
                        end else if (b_type == `WIRE_EXEC) begin
                            ev_valid <= 1'b1;
                            ev_type  <= `EV_EXEC;
                        end
                        // else: unknown type -> dropped
                    end
                    default: ;
                endcase
            end
        end
    end

endmodule

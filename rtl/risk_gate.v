// =============================================================================
// risk_gate.v - pre-trade risk checks (all evaluated in parallel, 1 cycle)
//
// Every order signal from the strategy passes through here. Checks, in
// priority order (the first failing check supplies the reject reason):
//
//   1. KILL      kill switch input is asserted
//   2. SIZE      qty == 0 or qty > MAX_QTY            (fat-finger size)
//   3. COLLAR    |price - ref_price| > COLLAR          (fat-finger price)
//   4. POSITION  |position after this order| > MAX_POS
//   5. RATE      fewer than MIN_GAP cycles since the last ACCEPTED order
//                (measured with the ingress timestamp sideband)
//
// Baseline simplification: there is no exchange acknowledgement path, so an
// accepted order is assumed to fill immediately and `position` is updated at
// accept time. Replace with real fill feedback when you add a return path.
//
// Output is 1 cycle after the input and carries BOTH passes and rejects
// (out_pass tells which); downstream only encodes the passes.
// =============================================================================
`include "tt_defs.vh"

module risk_gate #(
    parameter [15:0] MAX_QTY = 16'd100,
    parameter [15:0] COLLAR  = 16'd3,
    parameter [31:0] MAX_POS = 32'd50,
    parameter [31:0] MIN_GAP = 32'd16
)(
    input  wire        clk,
    input  wire        rst,
    input  wire        kill,           // 1 = block everything

    // order signal input (from strategy)
    input  wire        in_valid,
    input  wire        in_side,
    input  wire [15:0] in_price,
    input  wire [15:0] in_qty,
    input  wire [15:0] in_ref,
    input  wire [31:0] in_ts,

    // decision output (1-cycle pulse on out_valid)
    output reg         out_valid,
    output reg         out_pass,       // 1 = accepted, 0 = rejected
    output reg  [2:0]  out_reason,     // `RSN_* code (RSN_PASS when accepted)
    output reg         out_side,
    output reg  [15:0] out_price,
    output reg  [15:0] out_qty,
    output reg  [31:0] out_ts,

    // state visible for debug / reporting
    output reg signed [31:0] position
);

    // ---- check logic (combinational) ------------------------------------
    wire signed [31:0] max_pos_s = MAX_POS;
    wire signed [31:0] qty_s     = {16'd0, in_qty};
    wire signed [31:0] new_pos   = in_side ? (position + qty_s) : (position - qty_s);

    wire [15:0] px_diff    = (in_price >= in_ref) ? (in_price - in_ref) : (in_ref - in_price);

    reg         have_last;
    reg  [31:0] last_ok_ts;

    wire size_bad   = (in_qty == 16'd0) || (in_qty > MAX_QTY);
    wire collar_bad = (px_diff > COLLAR);
    wire pos_bad    = (new_pos > max_pos_s) || (new_pos < -max_pos_s);
    wire rate_bad   = have_last && ((in_ts - last_ok_ts) < MIN_GAP);

    // ---- registered decision ---------------------------------------------
    always @(posedge clk) begin
        if (rst) begin
            out_valid  <= 1'b0;
            out_pass   <= 1'b0;
            out_reason <= `RSN_PASS;
            out_side   <= 1'b0;
            out_price  <= 16'd0;
            out_qty    <= 16'd0;
            out_ts     <= 32'd0;
            position   <= 32'sd0;
            have_last  <= 1'b0;
            last_ok_ts <= 32'd0;
        end else begin
            out_valid <= in_valid;
            out_side  <= in_side;
            out_price <= in_price;
            out_qty   <= in_qty;
            out_ts    <= in_ts;

            if (in_valid) begin
                if (kill) begin
                    out_pass   <= 1'b0;
                    out_reason <= `RSN_KILL;
                end else if (size_bad) begin
                    out_pass   <= 1'b0;
                    out_reason <= `RSN_SIZE;
                end else if (collar_bad) begin
                    out_pass   <= 1'b0;
                    out_reason <= `RSN_COLLAR;
                end else if (pos_bad) begin
                    out_pass   <= 1'b0;
                    out_reason <= `RSN_POSITION;
                end else if (rate_bad) begin
                    out_pass   <= 1'b0;
                    out_reason <= `RSN_RATE;
                end else begin
                    out_pass   <= 1'b1;
                    out_reason <= `RSN_PASS;
                    position   <= new_pos;
                    have_last  <= 1'b1;
                    last_ok_ts <= in_ts;
                end
            end
        end
    end

endmodule

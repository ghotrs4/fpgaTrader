// =============================================================================
// latency_unit.v - tick-to-trade latency measurement
//
// For every outgoing order it computes
//
//     latency = now - start_ts
//
// where `now` is the free-running cycle counter and start_ts is the ingress
// timestamp captured by the parser. It keeps running min / max / sum / count
// and a 16-bin histogram (1 cycle per bin, last bin saturates).
//
// A deterministic pipeline shows up as a histogram with a single non-zero bin.
//
// To read the histogram: drive hist_sel, and read hist_val (combinational).
// Convert cycles to nanoseconds with  ns = cycles * 1000 / CLK_MHZ.
// =============================================================================
module latency_unit (
    input  wire        clk,
    input  wire        rst,
    input  wire [31:0] now,            // free-running cycle counter

    input  wire        start_valid,    // pulse: first byte of an order on the wire
    input  wire [31:0] start_ts,       // ingress timestamp of the causing tick

    output reg         lat_valid,      // pulse: lat_cycles holds a new sample
    output reg  [31:0] lat_cycles,
    output reg  [31:0] lat_min,
    output reg  [31:0] lat_max,
    output reg  [31:0] lat_count,
    output reg  [63:0] lat_sum,

    input  wire [3:0]  hist_sel,       // histogram read port
    output wire [31:0] hist_val
);

    reg [31:0] hist [0:15];

    integer     k;
    reg  [3:0]  hbin;
    wire [31:0] lat = now - start_ts;

    always @(posedge clk) begin
        if (rst) begin
            lat_valid  <= 1'b0;
            lat_cycles <= 32'd0;
            lat_min    <= 32'hFFFFFFFF;
            lat_max    <= 32'd0;
            lat_count  <= 32'd0;
            lat_sum    <= 64'd0;
            for (k = 0; k < 16; k = k + 1) begin
                hist[k] <= 32'd0;
            end
        end else begin
            lat_valid <= 1'b0;
            if (start_valid) begin
                lat_valid  <= 1'b1;
                lat_cycles <= lat;
                lat_count  <= lat_count + 32'd1;
                lat_sum    <= lat_sum + {32'd0, lat};
                if (lat < lat_min) lat_min <= lat;
                if (lat > lat_max) lat_max <= lat;
                hbin = (lat >= 32'd15) ? 4'd15 : lat[3:0];
                hist[hbin] <= hist[hbin] + 32'd1;
            end
        end
    end

    assign hist_val = hist[hist_sel];

endmodule

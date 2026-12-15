// =============================================================================
// tt_defs.vh - shared constants for the tick-to-trade pipeline
//
// Included by every RTL module with:  `include "tt_defs.vh"
// (compile with -Irtl so the include path resolves)
//
// Keep these in sync with sim/config.py (wire bytes and reason codes).
// =============================================================================
`ifndef TT_DEFS_VH
`define TT_DEFS_VH

// ---- Internal event types (output of itch_parser, input of order_book) -----
`define EV_NONE      2'd0
`define EV_ADD       2'd1
`define EV_CANCEL    2'd2
`define EV_EXEC      2'd3

// ---- Wire-format bytes (first byte of every 8-byte message) ----------------
`define WIRE_ADD     8'h41   // 'A'  add order
`define WIRE_CANCEL  8'h58   // 'X'  cancel order (removes remaining qty)
`define WIRE_EXEC    8'h45   // 'E'  execute (fill) order, full or partial
`define WIRE_ORDER   8'h4F   // 'O'  outgoing new order (our encoder)

// ---- Wire-format side byte --------------------------------------------------
`define WIRE_BUY     8'h42   // 'B'
`define WIRE_SELL    8'h53   // 'S'

// ---- Risk gate reason codes -------------------------------------------------
`define RSN_PASS     3'd0
`define RSN_KILL     3'd1
`define RSN_SIZE     3'd2
`define RSN_COLLAR   3'd3
`define RSN_POSITION 3'd4
`define RSN_RATE     3'd5

`endif

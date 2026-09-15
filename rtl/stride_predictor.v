//======================================================================
// stride_predictor.v -- multi-stream online delta learner
//
// A table of independent stride detectors, one per concurrent access
// stream, indexed by a requester/transaction ID.
//
// Why a table: a single global detector computes delta from whatever
// address came last, so two interleaved streams make every delta the
// gap *between* streams rather than the stride *within* either one.
// The confidence counter then never saturates and the prefetcher goes
// quiet.  The failure is silent -- no error, just no prefetches -- and
// that is exactly what makes it worth an explicit test.  See tb phase G.
//
// Indexing by ID rather than by address region is the SoC-native
// choice: AXI already carries ARID/AWID, so the tag is free at the
// interface.  Where no ID exists, hashing the upper address bits is the
// usual substitute, at the cost of aliasing when two streams share a
// region.
//
// Each entry holds last_addr, a signed stride, and a 2-bit saturating
// confidence:
//   delta == stride  -> confidence++
//   delta != stride  -> confidence--, and only at zero does the entry
//                       adopt the new delta as its hypothesis
// That hysteresis stops one stray access from destroying a good pattern.
//======================================================================
`timescale 1ns/1ps

module stride_predictor #(
    parameter AW      = 6,
    parameter NS      = 4,   // concurrent streams tracked
    parameter SIDW    = 2,   // ceil(log2(NS))
    parameter PF_DIST = 2    // how many strides ahead to run
)(
    input  wire            clk,
    input  wire            rst_n,

    input  wire            upd_valid,   // a demand read was accepted
    input  wire [SIDW-1:0] upd_sid,     // which stream it belongs to
    input  wire [AW-1:0]   upd_addr,

    output reg  [AW-1:0]   pred_addr,   // next address for that stream
    output reg             pred_valid,  // pred_addr holds a usable guess
    output reg             conf_high,   // that stream's confidence >= 2
    output reg             conf_max,    // that stream's confidence == 3
    output reg             match_last   // it matched its held stride
);

    integer i;

    reg [AW-1:0]      last_addr  [0:NS-1];
    reg               last_valid [0:NS-1];
    reg signed [AW:0] stride     [0:NS-1];
    reg [1:0]         conf       [0:NS-1];

    // combinational read of the entry being updated this cycle
    wire [AW-1:0]      e_addr  = last_addr[upd_sid];
    wire               e_valid = last_valid[upd_sid];
    wire signed [AW:0] e_strd  = stride[upd_sid];
    wire [1:0]         e_conf  = conf[upd_sid];

    wire signed [AW:0] delta = $signed({1'b0, upd_addr}) -
                               $signed({1'b0, e_addr});
    wire               match = e_valid && (delta == e_strd);

    // the stride this entry will hold after the update
    wire signed [AW:0] next_stride = (match || (e_conf != 2'd0)) ? e_strd : delta;

    // confidence this entry will hold after the update.  The perceptron
    // features must describe the state the prediction is made FROM, i.e.
    // post-update -- feeding it the pre-update value shifts the feature
    // vector one access into the past and the weights learn the wrong
    // association.
    wire [1:0] next_conf = !e_valid            ? e_conf :
                            match              ? ((e_conf == 2'd3) ? 2'd3 : e_conf + 2'd1) :
                           (e_conf == 2'd0)    ? 2'd0 : e_conf - 2'd1;

    always @(posedge clk) begin
        if (!rst_n) begin
            for (i = 0; i < NS; i = i + 1) begin
                last_addr[i]  <= {AW{1'b0}};
                last_valid[i] <= 1'b0;
                stride[i]     <= {(AW+1){1'b0}};
                conf[i]       <= 2'd0;
            end
            pred_addr  <= {AW{1'b0}};
            pred_valid <= 1'b0;
            conf_high  <= 1'b0;
            conf_max   <= 1'b0;
            match_last <= 1'b0;
        end else if (upd_valid) begin
            last_addr[upd_sid]  <= upd_addr;
            last_valid[upd_sid] <= 1'b1;

            if (e_valid) begin
                if (match) begin
                    if (e_conf != 2'd3) conf[upd_sid] <= e_conf + 2'd1;
                end else if (e_conf == 2'd0) begin
                    stride[upd_sid] <= delta;       // adopt new hypothesis
                end else begin
                    conf[upd_sid] <= e_conf - 2'd1; // decay, keep old stride
                end
            end

            // Run PF_DIST strides ahead, not one.  A single-stride guess
            // arrives after the demand that needs it: the array takes 2
            // cycles and the requester issues every 2, so the fetch must
            // be launched ~2 accesses early to be in the buffer in time.
            pred_addr  <= upd_addr + next_stride[AW-1:0] * PF_DIST;
            pred_valid <= e_valid && (e_conf >= 2'd1) && (next_stride != 0);

            // features for the perceptron, evaluated for this stream
            conf_high  <= (next_conf >= 2'd2);
            conf_max   <= (next_conf == 2'd3);
            match_last <= match;
        end
    end

endmodule

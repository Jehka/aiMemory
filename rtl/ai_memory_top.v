//======================================================================
// ai_memory_top.v -- AI-assisted 64x16 memory system
//
//   req_addr/req_we ->+----------------+
//                     | prefetch buffer|--(hit, 1 cycle)--> resp
//                     +----------------+
//                            ^  fill
//                            |
//   +-------------------+  +-----------+
//   | stride_predictor  |->| ram_64x16 |--(miss, 2 cycles)-> resp
//   | perceptron_gate   |  +-----------+
//   +-------------------+
//
// The stride predictor decides WHAT to prefetch; the perceptron decides
// WHETHER it is worth an array activation.  pf_global_en=0 turns the
// whole speculative path off, which gives a like-for-like baseline for
// the latency / throughput / energy numbers in the report.
//
// Handshake: req_valid / req_ready.  req_ready only ever drops to stop
// a 1-cycle buffer hit from colliding with a 2-cycle array read already
// in flight for the same response cycle.
//======================================================================
`timescale 1ns/1ps

module ai_memory_top #(
    parameter AW         = 6,
    parameter DW         = 16,
    parameter PF_ENTRIES = 8,
    parameter PF_DIST    = 2,
    parameter NS         = 4,
    parameter SIDW       = 2,
    parameter EXT        = 3,
    parameter HIST       = 2
)(
    input  wire           clk,
    input  wire           rst_n,

    // request channel
    input  wire           req_valid,
    output wire           req_ready,
    input  wire           req_we,
    input  wire [AW-1:0]  req_addr,
    input  wire [DW-1:0]  req_wdata,
    // requester / transaction ID -- selects the stride table entry.
    // Tie to 0 for a single-stream requester (AXI users: wire ARID here).
    input  wire [SIDW-1:0] req_sid,

    // 0 = plain memory (baseline), 1 = AI-assisted path enabled
    input  wire           pf_global_en,
    // 1 = bypass the perceptron (ungated stride prefetcher, for comparison)
    input  wire           gate_bypass,

    // response channel
    output wire           resp_valid,
    output wire [DW-1:0]  resp_data,
    output wire           resp_hit,      // served from prefetch buffer

    // performance counters
    output reg  [31:0]    cnt_reads,
    output reg  [31:0]    cnt_writes,
    output reg  [31:0]    cnt_pf_hits,
    output reg  [31:0]    cnt_pf_issued,
    output reg  [31:0]    cnt_pf_wasted,
    output reg  [31:0]    cnt_array_rd,
    output reg  [31:0]    cnt_array_wr,
    output reg  [31:0]    cnt_latency_sum,
    output reg  [31:0]    cnt_stall
);

    localparam XW = EXT + HIST;
    // buffer index width -- must track PF_ENTRIES, or raising the depth
    // silently does nothing because the write pointer wraps early
    localparam PW = (PF_ENTRIES <= 2) ? 1 : $clog2(PF_ENTRIES);

    integer i;

    //==================================================================
    // prefetch buffer storage
    //==================================================================
    reg              pf_v [0:PF_ENTRIES-1];
    reg [AW-1:0]     pf_a [0:PF_ENTRIES-1];
    reg [DW-1:0]     pf_d [0:PF_ENTRIES-1];
    reg [XW-1:0]     pf_x [0:PF_ENTRIES-1];
    reg [PW-1:0]     pf_wptr;

    //==================================================================
    // lookup
    //==================================================================
    reg              hit_any;
    reg [PW-1:0]     hit_idx;
    reg [DW-1:0]     hit_dat;
    reg [XW-1:0]     hit_x;

    always @* begin
        hit_any = 1'b0;
        hit_idx = {PW{1'b0}};
        hit_dat = {DW{1'b0}};
        hit_x   = {XW{1'b0}};
        for (i = 0; i < PF_ENTRIES; i = i + 1)
            if (pf_v[i] && (pf_a[i] == req_addr)) begin
                hit_any = 1'b1;
                hit_idx = i[PW-1:0];
                hit_dat = pf_d[i];
                hit_x   = pf_x[i];
            end
    end

    wire rd_req = req_valid && !req_we;
    wire pf_hit = rd_req && hit_any;

    //==================================================================
    // read pipeline bookkeeping (2 deep, matches ram_64x16)
    //==================================================================
    reg           s0_v, s1_v;
    reg           s0_pf, s1_pf;
    reg [AW-1:0]  s0_a, s1_a;
    reg [XW-1:0]  s0_x, s1_x;

    // a demand read already in flight will drive the response next cycle
    wire resp_next_busy = s0_v && !s0_pf;

    assign req_ready = !(pf_hit && resp_next_busy);
    wire accept   = req_valid && req_ready;
    wire acc_rd   = accept && !req_we;
    wire acc_wr   = accept &&  req_we;
    wire acc_miss = acc_rd && !hit_any;
    wire acc_hit  = acc_rd &&  hit_any;

    //==================================================================
    // predictor + AI gate
    //==================================================================
    wire [AW-1:0] pred_addr;
    wire          pred_valid;
    wire          conf_high, conf_max, match_last;

    stride_predictor #(
        .AW(AW), .NS(NS), .SIDW(SIDW), .PF_DIST(PF_DIST)
    ) u_stride (
        .clk        (clk),
        .rst_n      (rst_n),
        .upd_valid  (acc_rd),
        .upd_sid    (req_sid),
        .upd_addr   (req_addr),
        .pred_addr  (pred_addr),
        .pred_valid (pred_valid),
        .conf_high  (conf_high),
        .conf_max   (conf_max),
        .match_last (match_last)
    );

    wire [EXT-1:0] ext_feat = {match_last, conf_max, conf_high};

    reg            train_valid;
    reg            train_outcome;
    reg [XW-1:0]   train_x;
    wire [XW-1:0]  x_now;
    wire           prefetch_en;

    wire pf_opportunity;
    wire probing;

    perceptron_gate #(.EXT(EXT), .HIST(HIST)) u_gate (
        .clk           (clk),
        .rst_n         (rst_n),
        .ext_feat      (ext_feat),
        .opportunity   (pf_opportunity),
        .train_valid   (train_valid),
        .train_outcome (train_outcome),
        .train_x       (train_x),
        .x_now         (x_now),
        .prefetch_en   (prefetch_en),
        .probing       (probing)
    );

    //==================================================================
    // duplicate suppression: don't fetch what we already have / are getting
    //==================================================================
    reg pred_dup;
    always @* begin
        pred_dup = 1'b0;
        for (i = 0; i < PF_ENTRIES; i = i + 1)
            if (pf_v[i] && (pf_a[i] == pred_addr)) pred_dup = 1'b1;
        if (s0_v && (s0_a == pred_addr)) pred_dup = 1'b1;
        if (s1_v && (s1_a == pred_addr)) pred_dup = 1'b1;
    end

    assign pf_opportunity = pf_global_en && !accept && pred_valid && !pred_dup;
    wire   pf_launch      = pf_opportunity && (prefetch_en || gate_bypass);

    //==================================================================
    // memory port arbitration -- demand always wins
    //==================================================================
    wire            mem_en   = acc_wr || acc_miss || pf_launch;
    wire            mem_we   = acc_wr;
    wire [AW-1:0]   mem_addr = accept ? req_addr : pred_addr;
    wire [DW-1:0]   ram_dout;

    ram_64x16 #(.AW(AW), .DW(DW)) u_ram (
        .clk  (clk),
        .en   (mem_en),
        .we   (mem_we),
        .addr (mem_addr),
        .din  (req_wdata),
        .dout (ram_dout)
    );

    wire rd_launch = acc_miss || pf_launch;

    always @(posedge clk) begin
        if (!rst_n) begin
            s0_v <= 1'b0; s0_pf <= 1'b0; s0_a <= {AW{1'b0}}; s0_x <= {XW{1'b0}};
            s1_v <= 1'b0; s1_pf <= 1'b0; s1_a <= {AW{1'b0}}; s1_x <= {XW{1'b0}};
        end else begin
            s0_v  <= rd_launch;
            s0_pf <= pf_launch;
            s0_a  <= mem_addr;
            s0_x  <= x_now;          // features as they were at the decision
            s1_v  <= s0_v;
            s1_pf <= s0_pf;
            s1_a  <= s0_a;
            s1_x  <= s0_x;
        end
    end

    wire fill_valid = s1_v && s1_pf;   // prefetch data arriving

    //==================================================================
    // response
    //==================================================================
    reg          hit_pend;
    reg [DW-1:0] hit_pend_d;

    always @(posedge clk) begin
        if (!rst_n) begin
            hit_pend   <= 1'b0;
            hit_pend_d <= {DW{1'b0}};
        end else begin
            hit_pend   <= acc_hit;
            hit_pend_d <= hit_dat;
        end
    end

    assign resp_valid = hit_pend || (s1_v && !s1_pf);
    assign resp_data  = hit_pend ? hit_pend_d : ram_dout;
    assign resp_hit   = hit_pend;

    //==================================================================
    // buffer update + perceptron training
    //==================================================================
    reg victim_valid;
    always @* victim_valid = pf_v[pf_wptr];

    always @(posedge clk) begin
        if (!rst_n) begin
            for (i = 0; i < PF_ENTRIES; i = i + 1) begin
                pf_v[i] <= 1'b0;
                pf_a[i] <= {AW{1'b0}};
                pf_d[i] <= {DW{1'b0}};
                pf_x[i] <= {XW{1'b0}};
            end
            pf_wptr       <= {PW{1'b0}};
            train_valid   <= 1'b0;
            train_outcome <= 1'b0;
            train_x       <= {XW{1'b0}};
        end else begin
            train_valid <= 1'b0;

            // consume on hit -- the prediction paid off
            if (acc_hit) begin
                pf_v[hit_idx] <= 1'b0;
                train_valid   <= 1'b1;
                train_outcome <= 1'b1;
                train_x       <= hit_x;
            end

            // a write makes any buffered copy stale
            if (acc_wr) begin
                for (i = 0; i < PF_ENTRIES; i = i + 1)
                    if (pf_v[i] && (pf_a[i] == req_addr)) pf_v[i] <= 1'b0;
            end

            // fill -- evicting a still-valid line means that guess was wasted
            if (fill_valid) begin
                pf_v[pf_wptr] <= 1'b1;
                pf_a[pf_wptr] <= s1_a;
                pf_d[pf_wptr] <= ram_dout;
                pf_x[pf_wptr] <= s1_x;
                pf_wptr <= (pf_wptr == PF_ENTRIES-1) ? {PW{1'b0}} : pf_wptr + 1'b1;

                if (victim_valid && !acc_hit) begin
                    train_valid   <= 1'b1;
                    train_outcome <= 1'b0;
                    train_x       <= pf_x[pf_wptr];
                end
            end
        end
    end

    //==================================================================
    // performance counters
    //==================================================================
    always @(posedge clk) begin
        if (!rst_n) begin
            cnt_reads       <= 32'd0;
            cnt_writes      <= 32'd0;
            cnt_pf_hits     <= 32'd0;
            cnt_pf_issued   <= 32'd0;
            cnt_pf_wasted   <= 32'd0;
            cnt_array_rd    <= 32'd0;
            cnt_array_wr    <= 32'd0;
            cnt_latency_sum <= 32'd0;
            cnt_stall       <= 32'd0;
        end else begin
            if (acc_rd)    cnt_reads       <= cnt_reads + 1;
            if (acc_wr)    cnt_writes      <= cnt_writes + 1;
            if (acc_hit)   cnt_pf_hits     <= cnt_pf_hits + 1;
            if (pf_launch) cnt_pf_issued   <= cnt_pf_issued + 1;
            if (rd_launch) cnt_array_rd    <= cnt_array_rd + 1;
            if (acc_wr)    cnt_array_wr    <= cnt_array_wr + 1;
            if (fill_valid && victim_valid && !acc_hit)
                           cnt_pf_wasted   <= cnt_pf_wasted + 1;
            if (acc_hit)   cnt_latency_sum <= cnt_latency_sum + 1;
            if (acc_miss)  cnt_latency_sum <= cnt_latency_sum + 2;
            if (req_valid && !req_ready)
                           cnt_stall       <= cnt_stall + 1;
        end
    end

endmodule

//======================================================================
// perceptron_gate.v -- the AI decision mechanism
//
// A single-layer perceptron (Jimenez & Lin style, as used in perceptron
// branch predictors) that decides WHETHER to spend a memory activation
// on a speculative prefetch.  The stride predictor says *what* to fetch;
// this says *whether it is worth it*.
//
//   feature vector x, all elements in {+1,-1}:
//       x[0]      : previous prefetch was useful          (history)
//       x[1]      : the one before that was useful        (history)
//       x[2]      : stride confidence >= 2                (ext)
//       x[3]      : stride confidence saturated (== 3)    (ext)
//       x[4]      : last access matched the held stride   (ext)
//
//   y = w_bias + sum_i (w_i * x_i)        ->  y >= 0 means prefetch
//
//   training (perceptron rule with a dead zone), on the feature snapshot
//   taken when that prefetch was launched:
//       if sign(y) != outcome  or  |y| <= THETA:
//           w_bias += t ;  w_i += t * x_i      t = +1 useful, -1 wasted
//
// The dead zone stops the weights saturating once the gate is already
// confidently right, which keeps it responsive when the pattern changes.
//
// Two design notes worth defending:
//  * Most of the features are predictor STATE rather than a long outcome
//    history.  A long history is unstable here because a prefetch
//    resolves several cycles after the decision, so the history at
//    training time has already moved on from the history the decision
//    was made with.  Two bits keeps that skew bounded.
//  * The gate only learns from prefetches it issues, so a bad run can
//    drive the weights negative and lock it off permanently.  A forced
//    probe every PROBE suppressed opportunities keeps the training
//    signal alive for a bounded energy cost.
//======================================================================
`timescale 1ns/1ps

module perceptron_gate #(
    parameter EXT   = 3,    // externally supplied features
    parameter HIST  = 2,    // outcome history bits
    parameter WW    = 8,    // weight width (signed)
    parameter THETA = 24,   // dead zone, ~1.93*NF + 14
    parameter PROBE = 8     // 1 exploration probe per PROBE suppressions
)(
    input  wire                clk,
    input  wire                rst_n,

    input  wire [EXT-1:0]      ext_feat,       // from stride_predictor
    input  wire                opportunity,    // a prefetch could launch now

    input  wire                train_valid,
    input  wire                train_outcome,  // 1 = used, 0 = wasted
    input  wire [EXT+HIST-1:0] train_x,        // snapshot taken at launch

    output wire [EXT+HIST-1:0] x_now,          // snapshot for each launch
    output wire                prefetch_en,
    output wire                probing
);

    localparam NF = EXT + HIST;
    localparam signed [WW-1:0] WMAX =  (1 <<< (WW-1)) - 1;
    localparam signed [WW-1:0] WMIN = -(1 <<< (WW-1)) + 1;

    reg signed [WW-1:0]   w_bias;
    reg signed [WW-1:0]   w [0:NF-1];
    reg        [HIST-1:0] hist;

    integer k;

    assign x_now = {ext_feat, hist};

    function signed [WW+3:0] dot;
        input [NF-1:0] xv;
        integer j;
        reg signed [WW+3:0] acc;
        begin
            acc = w_bias;
            for (j = 0; j < NF; j = j + 1)
                acc = acc + (xv[j] ? w[j] : -w[j]);
            dot = acc;
        end
    endfunction

    function signed [WW-1:0] sat;
        input signed [WW+3:0] v;
        begin
            if      (v > WMAX) sat = WMAX;
            else if (v < WMIN) sat = WMIN;
            else               sat = v[WW-1:0];
        end
    endfunction

    // Written out here instead of calling dot(). A function that reads w[] and
    // w_bias from module scope does not wake a continuous assignment when they
    // change, so simulation kept scoring with old weights. always @* does wake.
    // Synthesis builds the same logic either way.
    integer m;
    reg signed [WW+3:0] y_now;
    always @* begin
        y_now = w_bias;
        for (m = 0; m < NF; m = m + 1)
            y_now = y_now + (x_now[m] ? w[m] : -w[m]);
    end
    wire                 y_says_go = (y_now >= 0);

    //------------------------------------------------------------------
    // epsilon-greedy exploration
    //------------------------------------------------------------------
    localparam CW = (PROBE <= 2) ? 1 : $clog2(PROBE);
    reg [CW-1:0] idle_cnt;

    assign probing     = (idle_cnt == PROBE-1) && !y_says_go;
    assign prefetch_en = y_says_go || probing;

    always @(posedge clk) begin
        if (!rst_n)                   idle_cnt <= {CW{1'b0}};
        else if (opportunity) begin
            if (y_says_go || probing) idle_cnt <= {CW{1'b0}};
            else                      idle_cnt <= idle_cnt + 1'b1;
        end
    end

    //------------------------------------------------------------------
    // online training -- pipelined by one cycle
    //
    // The obvious coding of this rule puts the dot product in a
    // combinational loop out of the weights and straight back into their
    // own clock enables: w -> dot -> |y|<=THETA -> w_reg/CE, with the
    // enable term fanning out to every weight bit.  Post-route that was
    // the critical path (14 levels, 5 carry chains, WNS -0.244 ns).
    //
    // Splitting it costs one cycle and no accuracy: stage 1 evaluates the
    // dot product for the snapshot and registers the score; stage 2 makes
    // the cheap comparison and applies the update.  The long path now ends
    // at a register D input instead of continuing through a comparator and
    // a high-fanout enable net.
    //
    // Training events are sparse (one per resolved prefetch), so the extra
    // cycle is invisible.  Two back-to-back trainings would have the second
    // scored against pre-update weights -- standard for this predictor
    // family, and the update itself still applies correctly.
    //------------------------------------------------------------------
    reg                 tv_q;
    reg [NF-1:0]        tx_q;
    reg                 tout_q;
    reg signed [WW+3:0] y_q;

    always @(posedge clk) begin
        if (!rst_n) begin
            tv_q   <= 1'b0;
            tx_q   <= {NF{1'b0}};
            tout_q <= 1'b0;
            y_q    <= {(WW+4){1'b0}};
            hist   <= {HIST{1'b0}};
        end else begin
            tv_q   <= train_valid;
            tx_q   <= train_x;
            tout_q <= train_outcome;
            y_q    <= dot(train_x);
            if (train_valid)
                hist <= {hist[HIST-2:0], train_outcome};
        end
    end

    reg              pred_t;
    reg signed [1:0] t;

    always @(posedge clk) begin
        if (!rst_n) begin
            w_bias <= {WW{1'b0}};
            for (k = 0; k < NF; k = k + 1)
                w[k] <= {WW{1'b0}};
        end else if (tv_q) begin
            pred_t = (y_q >= 0);
            t      = tout_q ? 2'sd1 : -2'sd1;

            if ((pred_t != tout_q) ||
                (y_q <= THETA && y_q >= -THETA)) begin
                w_bias <= sat(w_bias + t);
                for (k = 0; k < NF; k = k + 1)
                    w[k] <= sat(w[k] + (tx_q[k] ? t : -t));
            end
        end
    end

endmodule

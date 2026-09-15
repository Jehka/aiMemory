//======================================================================
// tb_ai_memory.v -- self-checking testbench
//
// Runs the same three access patterns twice: once with the speculative
// path disabled (baseline plain memory) and once with it enabled, so
// every number in the report is a like-for-like comparison.
//
//   Phase A : stride +1 walk        (predictor should lock on)
//   Phase B : stride +3 walk        (predictor must re-learn)
//   Phase C : pseudo-random         (adversarial -- the perceptron
//                                    should learn to stop prefetching)
//======================================================================
`timescale 1ns/1ps

module tb_ai_memory;

    localparam AW = 6;
    localparam DW = 16;
    localparam DEPTH = 64;

    reg              clk = 1'b0;
    reg              rst_n = 1'b0;
    reg              req_valid = 1'b0;
    reg              req_we = 1'b0;
    reg  [AW-1:0]    req_addr = 0;
    reg  [1:0]       req_sid  = 2'd0;
    reg  [DW-1:0]    req_wdata = 0;
    reg              pf_global_en = 1'b0;

    // ---- waveform navigation markers ----
    // These exist purely so the VCD is navigable: add wv_cfg and
    // wv_phase to the waveform viewer and you can see at a glance which
    // configuration and which access pattern you are looking at.
    reg [7:0]        wv_cfg   = 8'd0;   // 0=baseline 1=ungated 2=gated
    reg [7:0]        wv_phase = 8'd0;   // 0=preload, then 1..7 = A..G
    reg              gate_bypass  = 1'b0;

    wire             req_ready;
    wire             resp_valid;
    wire [DW-1:0]    resp_data;
    wire             resp_hit;

    wire [31:0] cnt_reads, cnt_writes, cnt_pf_hits, cnt_pf_issued;
    wire [31:0] cnt_pf_wasted, cnt_array_rd, cnt_array_wr;
    wire [31:0] cnt_latency_sum, cnt_stall;

    always #5 clk = ~clk;   // 100 MHz

    ai_memory_top #(.AW(AW), .DW(DW)) dut (
        .clk             (clk),
        .rst_n           (rst_n),
        .req_valid       (req_valid),
        .req_ready       (req_ready),
        .req_we          (req_we),
        .req_addr        (req_addr),
        .req_sid         (req_sid),
        .req_wdata       (req_wdata),
        .pf_global_en    (pf_global_en),
        .gate_bypass     (gate_bypass),
        .resp_valid      (resp_valid),
        .resp_data       (resp_data),
        .resp_hit        (resp_hit),
        .cnt_reads       (cnt_reads),
        .cnt_writes      (cnt_writes),
        .cnt_pf_hits     (cnt_pf_hits),
        .cnt_pf_issued   (cnt_pf_issued),
        .cnt_pf_wasted   (cnt_pf_wasted),
        .cnt_array_rd    (cnt_array_rd),
        .cnt_array_wr    (cnt_array_wr),
        .cnt_latency_sum (cnt_latency_sum),
        .cnt_stall       (cnt_stall)
    );

    //------------------------------------------------------------------
    // reference model + response scoreboard
    //------------------------------------------------------------------
    reg [DW-1:0] model [0:DEPTH-1];
    reg [DW-1:0] exp_q [0:4095];
    integer      exp_wr = 0;
    integer      exp_rd = 0;
    integer      errors = 0;

    wire accepted = req_valid && req_ready;
    reg  acc_seen = 1'b0;
    always @(posedge clk) acc_seen <= accepted;

    always @(posedge clk) begin
        if (rst_n && resp_valid) begin
            if (exp_rd >= exp_wr) begin
                $display("  ** ERROR: unexpected response %0h @%0t", resp_data, $time);
                errors = errors + 1;
            end else begin
                if (resp_data !== exp_q[exp_rd]) begin
                    $display("  ** ERROR: got %04h expected %04h (resp #%0d) @%0t",
                             resp_data, exp_q[exp_rd], exp_rd, $time);
                    errors = errors + 1;
                end
                exp_rd = exp_rd + 1;
            end
        end
    end

    //------------------------------------------------------------------
    // request driver
    //------------------------------------------------------------------
    task do_write;
        input [AW-1:0] a;
        input [DW-1:0] d;
        begin
            @(negedge clk);
            req_valid = 1'b1; req_we = 1'b1; req_addr = a; req_wdata = d;
            @(negedge clk);
            while (!acc_seen) @(negedge clk);
            model[a] = d;
            req_valid = 1'b0; req_we = 1'b0; req_sid = 2'd0;
        end
    endtask

    task do_read_sid;
        input [AW-1:0] a;
        input [1:0]    sid;
        begin
            @(negedge clk);
            req_valid = 1'b1; req_we = 1'b0; req_addr = a; req_sid = sid;
            @(negedge clk);
            while (!acc_seen) @(negedge clk);
            exp_q[exp_wr] = model[a];
            exp_wr = exp_wr + 1;
            req_valid = 1'b0;
        end
    endtask

    task do_read;
        input [AW-1:0] a;
        begin
            do_read_sid(a, 2'd0);
        end
    endtask

    // Interleaved streams: round-robin between NSTR independent walks,
    // each with its own base and stride.  tag=1 gives each stream its
    // own table entry; tag=0 forces every request to sid 0, which is
    // exactly the single-detector behaviour the table replaces.
    task pattern_interleaved;
        input integer nstr;
        input integer count;
        input         tag;
        integer j, k2;
        reg [AW-1:0] cur [0:3];
        integer      str [0:3];
        begin
            for (k2 = 0; k2 < 4; k2 = k2 + 1) begin
                cur[k2] = (k2 * 16) % DEPTH;
                str[k2] = (k2 % 2) ? 3 : 1;
            end
            for (j = 0; j < count; j = j + 1) begin
                k2 = j % nstr;
                do_read_sid(cur[k2], tag ? k2[1:0] : 2'd0);
                cur[k2] = (cur[k2] + str[k2]) % DEPTH;
            end
        end
    endtask

    task drain;
        integer g;
        begin
            for (g = 0; g < 8; g = g + 1) @(negedge clk);
        end
    endtask

    //------------------------------------------------------------------
    // phase bookkeeping
    //------------------------------------------------------------------
    integer t0, r0, h0, ar0, is0, ls0, wa0;

    task phase_start;
        begin
            wv_phase = wv_phase + 8'd1;
            t0  = $time; r0 = cnt_reads;      h0  = cnt_pf_hits;
            ar0 = cnt_array_rd; is0 = cnt_pf_issued; ls0 = cnt_latency_sum;
            wa0 = cnt_pf_wasted;
        end
    endtask

    task phase_report;
        input [127:0] name;
        integer nr, nh, nar, nis, nls, ncyc, nwa;
        begin
            drain;
            nr   = cnt_reads - r0;
            nh   = cnt_pf_hits - h0;
            nar  = cnt_array_rd - ar0;
            nis  = cnt_pf_issued - is0;
            nwa  = cnt_pf_wasted - wa0;
            $display("     [wave] %0s : %0d ns .. %0d ns",
                     name, t0, $time);
            nls  = cnt_latency_sum - ls0;
            ncyc = ($time - t0) / 10;
            $display("  %0s | reads %3d | hits %3d (%3d%%) | pf issued %3d | evicted %3d | array rd %3d | avg lat %0d.%02d cyc | %0d cyc",
                     name, nr, nh, (nr ? (100*nh)/nr : 0), nis, nwa, nar,
                     nls/nr, ((nls*100)/nr) % 100, ncyc);
        end
    endtask

    //------------------------------------------------------------------
    // access patterns
    //------------------------------------------------------------------
    integer k, pass;
    reg [31:0] lfsr;

    task pattern_stride;
        input integer stride;
        input integer count;
        integer j, a;
        begin
            a = 0;
            for (j = 0; j < count; j = j + 1) begin
                do_read(a[AW-1:0]);
                a = (a + stride) % DEPTH;
            end
        end
    endtask

    // dependent / blocking requester: next access only issues once the
    // previous response has come back.  This is the pointer-chase style
    // case where access latency turns directly into throughput.
    task pattern_stride_blocking;
        input integer stride;
        input integer count;
        integer j, a;
        begin
            a = 0;
            for (j = 0; j < count; j = j + 1) begin
                do_read(a[AW-1:0]);
                while (exp_rd < exp_wr) @(negedge clk);
                a = (a + stride) % DEPTH;
            end
        end
    endtask

    // bursty: short sequential runs broken by a jump.  The confidence
    // counter stays high through each run and keeps predicting straight
    // through the break, so this is the case where a saturating counter
    // alone over-prefetches and the perceptron has something to add.
    task pattern_burst;
        input integer runlen;
        input integer count;
        integer j, n, a;
        begin
            n = 0; a = 0;
            for (j = 0; j < count; j = j + 1) begin
                do_read(a[AW-1:0]);
                n = n + 1;
                if (n == runlen) begin
                    n = 0;
                    lfsr = {lfsr[30:0], lfsr[31]^lfsr[21]^lfsr[1]^lfsr[0]};
                    a = lfsr[AW-1:0];
                end else begin
                    a = (a + 1) % DEPTH;
                end
            end
        end
    endtask

    task pattern_random;
        input integer count;
        integer j;
        begin
            for (j = 0; j < count; j = j + 1) begin
                lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
                do_read(lfsr[AW-1:0]);
            end
        end
    endtask

    //------------------------------------------------------------------
    // main
    //------------------------------------------------------------------
    task run_suite;
        input mode;
        input bypass;
        input [511:0] label;
        begin
            pf_global_en = mode;
            gate_bypass  = bypass;
            wv_cfg   = bypass ? 8'd1 : (mode ? 8'd2 : 8'd0);
            wv_phase = 8'd0;
            $display("");
            $display("=== %0s ===", label);
            phase_start;  pattern_stride(1, 128); phase_report("A stride +1 ");
            phase_start;  pattern_stride(3, 96);  phase_report("B stride +3 ");
            phase_start;  pattern_random(96);     phase_report("C random    ");
            phase_start;  pattern_stride_blocking(1, 96);
                                                   phase_report("D dependent ");
            phase_start;  pattern_burst(4, 128);   phase_report("E bursty    ");
            phase_start;  pattern_interleaved(3, 144, 1'b1);
                                                   phase_report("F 3 streams tagged  ");
            phase_start;  pattern_interleaved(3, 144, 1'b0);
                                                   phase_report("G 3 streams untagged");
            $display("  stalls %0d cycles", cnt_stall);
        $display("  totals: reads %0d  pf issued %0d  pf wasted %0d  array activations %0d (rd %0d + wr %0d)",
                     cnt_reads, cnt_pf_issued, cnt_pf_wasted,
                     cnt_array_rd + cnt_array_wr, cnt_array_rd, cnt_array_wr);
        end
    endtask

    initial begin
        $dumpfile("waves.vcd");
        $dumpvars(0, tb_ai_memory);

        for (k = 0; k < DEPTH; k = k + 1) model[k] = 16'h0;
        lfsr = 32'hACE1_2345;

        repeat (4) @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(negedge clk);

        // preload the array with a recognisable pattern
        for (k = 0; k < DEPTH; k = k + 1)
            do_write(k[AW-1:0], 16'hA000 | k[15:0]);
        drain;

        run_suite(1'b0, 1'b0, "BASELINE (plain 64x16 memory)");

        // reset so the two runs are independent
        @(negedge clk); rst_n = 1'b0;
        repeat (4) @(negedge clk); rst_n = 1'b1;
        repeat (2) @(negedge clk);
        for (k = 0; k < DEPTH; k = k + 1)
            do_write(k[AW-1:0], 16'hA000 | k[15:0]);
        drain;

        run_suite(1'b1, 1'b1, "UNGATED (stride prefetch, perceptron bypassed)");

        // third run: gate enabled
        @(negedge clk); rst_n = 1'b0;
        repeat (4) @(negedge clk); rst_n = 1'b1;
        repeat (2) @(negedge clk);
        for (k = 0; k < DEPTH; k = k + 1)
            do_write(k[AW-1:0], 16'hA000 | k[15:0]);
        drain;

        run_suite(1'b1, 1'b0, "AI-ASSISTED (stride prefetch + perceptron gate)");

        drain;
        $display("");
        if (errors == 0)
            $display("PASS -- %0d responses checked, 0 data mismatches", exp_rd);
        else
            $display("FAIL -- %0d errors across %0d responses", errors, exp_rd);
        $display("");
        $finish;
    end

endmodule

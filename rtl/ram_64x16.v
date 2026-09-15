//======================================================================
// ram_64x16.v  -- 64 x 16 single-port synchronous memory
//
// Read path is deliberately two registered stages deep so that the
// array behaves like a real (slow) macro:  address captured at T,
// data valid at T+2.  This is what gives the prefetch path something
// to actually win.
//
// NOTE: no reset on the storage array -- an async reset here forces
// Vivado to fall back to distributed RAM instead of inferring BRAM.
//======================================================================
`timescale 1ns/1ps

module ram_64x16 #(
    parameter AW = 6,
    parameter DW = 16
)(
    input  wire           clk,
    input  wire           en,
    input  wire           we,
    input  wire [AW-1:0]  addr,
    input  wire [DW-1:0]  din,
    output wire [DW-1:0]  dout
);

    localparam DEPTH = (1 << AW);

    reg [DW-1:0] mem [0:DEPTH-1];
    reg [DW-1:0] rd_s0;
    reg [DW-1:0] rd_s1;

    // storage + first output register (BRAM-friendly: no reset)
    always @(posedge clk) begin
        if (en) begin
            if (we) mem[addr] <= din;
            else    rd_s0     <= mem[addr];
        end
    end

    // second output register -- models macro access latency
    always @(posedge clk) begin
        rd_s1 <= rd_s0;
    end

    assign dout = rd_s1;

endmodule

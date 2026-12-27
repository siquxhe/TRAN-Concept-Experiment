// T-RAN v1.2 writable synchronous weight/model RAM.
//
// This keeps the same one-cycle synchronous read behavior as the v1.0 W2
// ROM, but adds a host load port.  It is a behavioral RAM for functional
// simulation; it is not a physical BRAM wrapper or a proven timing model.

`timescale 1ns/1ps

module t_ran_sync_weight_ram #(
    parameter integer WIDTH  = 1024,
    parameter integer ADDR_W = 10
) (
    input  wire             clk,
    input  wire             we,
    input  wire [ADDR_W-1:0] waddr,
    input  wire [7:0]       wdata,
    input  wire [ADDR_W-1:0] addr,
    output reg  [7:0]       rdata
);

    reg [7:0] mem [0:WIDTH-1];

    always @(posedge clk) begin
        if (we)
            mem[waddr] <= wdata;
        rdata <= mem[addr];
    end

endmodule

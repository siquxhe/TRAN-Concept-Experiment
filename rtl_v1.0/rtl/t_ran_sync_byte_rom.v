// One-cycle synchronous byte ROM.
//
// The address is sampled at a clock edge and rdata becomes valid on the next
// edge.  This models a simple synchronous block ROM for weight pages.  The
// initial contents can be loaded hierarchically from a testbench.

`timescale 1ns/1ps

module t_ran_sync_byte_rom #(
    parameter integer WIDTH  = 1024,
    parameter integer ADDR_W = 10
) (
    input  wire             clk,
    input  wire [ADDR_W-1:0] addr,
    output reg  [7:0]       rdata
);

    reg [7:0] mem [0:WIDTH-1];

    always @(posedge clk) begin
        rdata <= mem[addr];
    end

endmodule

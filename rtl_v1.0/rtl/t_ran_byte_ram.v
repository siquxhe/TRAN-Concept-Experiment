// Byte RAM with selectable read latency.
//
// READ_LATENCY=0 preserves the original behavior-level asynchronous read.
// READ_LATENCY=1 registers the read data.  Writes remain synchronous.  The
// bias port uses latency 1 so its FSM has one address-setup cycle before
// capturing bias_rdata.

`timescale 1ns/1ps

module t_ran_byte_ram #(
    parameter integer WIDTH        = 512,
    parameter integer ADDR_W       = 10,
    parameter integer READ_LATENCY = 0
) (
    input  wire             clk,
    input  wire             we,
    input  wire [ADDR_W-1:0] addr,
    input  wire [7:0]       wdata,
    output wire [7:0]       rdata
);

    reg [7:0] mem [0:WIDTH-1];
    reg [7:0] rdata_q;

    always @(posedge clk) begin
        if (we)
            mem[addr] <= wdata;
        else if (READ_LATENCY != 0)
            rdata_q <= mem[addr];
    end

    assign rdata = (READ_LATENCY == 0) ? mem[addr] : rdata_q;

endmodule

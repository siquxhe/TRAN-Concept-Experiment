// T-RAN v0.8 one-cycle registered byte-RAM read path.
//
// This does not change the asynchronous t_ran_byte_ram primitive.  It models
// the registered read-data path expected when the output RAM is replaced by
// a synchronous block RAM.  The bridge's X-address wait state provides the
// matching address-to-data latency.

`timescale 1ns/1ps

module t_ran_sync_byte_reader #(
    parameter integer DATA_W = 8
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire [DATA_W-1:0]     ram_rdata,
    output reg  [DATA_W-1:0]     read_data
);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            read_data <= {DATA_W{1'b0}};
        else
            read_data <= ram_rdata;
    end
endmodule

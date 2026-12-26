// T-RAN inferred address generator v0.2.
// Logical row-major weight layout:
//   W[layer][n][i] at weight_offset + n*in_dim + i
// Input page p contains i = p*PAGE_SIZE + j.
// This module is combinational; the FSM supplies current counters.

`timescale 1ns/1ps

module t_ran_address_gen #(
    parameter integer ADDR_W = 32
) (
    input  wire [15:0] in_dim,
    input  wire [15:0] out_dim,
    input  wire [15:0] weight_offset,
    input  wire [15:0] bias_offset,
    input  wire [15:0] group,
    input  wire [15:0] page,
    input  wire [15:0] j,
    input  wire [2:0] k,

    output wire [ADDR_W-1:0] input_addr,
    output wire [ADDR_W-1:0] weight_addr,
    output wire [ADDR_W-1:0] bias_addr,
    output wire [ADDR_W-1:0] output_addr,
    output wire              valid_input,
    output wire              valid_output
);

    wire [15:0] input_start;
    wire [15:0] page_remaining;
    wire [15:0] valid_out_count;

    assign input_start = page * 16'd32;
    assign page_remaining = (in_dim >= input_start)
        ? (in_dim - input_start)
        : 16'd0;

    assign valid_input = (j < page_remaining);

    assign valid_out_count = (out_dim >= group * 16'd8)
        ? (out_dim - group * 16'd8)
        : 16'd0;

    assign valid_output = (k < valid_out_count);

    assign input_addr = input_start + j;

    assign weight_addr =
        weight_offset
        + (group * 16'd8 + k) * in_dim
        + input_start
        + j;

    assign bias_addr = bias_offset + group * 16'd8 + k;

    assign output_addr = group * 16'd8 + k;

endmodule

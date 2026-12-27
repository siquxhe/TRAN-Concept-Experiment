// T-RAN v1.2 behavioral external byte-storage/DMA source.
//
// This is a functional model of a host-loaded byte buffer with a configurable
// first-read latency and a valid/ready output stream.  It is not an AXI/AXI-
// Stream adapter, a DDR controller, or a real DMA engine.  It gives the host
// driver and testbench a deterministic place to model storage latency and
// downstream backpressure.

`timescale 1ns/1ps

module t_ran_external_byte_source #(
    parameter integer WIDTH   = 2880,
    parameter integer ADDR_W  = 12,
    parameter integer COUNT_W = 16
) (
    input  wire                    clk,
    input  wire                    rst_n,

    input  wire                    write_en,
    input  wire [ADDR_W-1:0]       write_addr,
    input  wire [7:0]              write_data,

    input  wire                    start,
    input  wire [COUNT_W-1:0]      length,
    input  wire [7:0]              first_latency,

    output wire                    m_valid,
    input  wire                    m_ready,
    output wire [7:0]              m_data,
    output wire                    m_last,

    output reg                     busy,
    output reg                     done,
    output reg [COUNT_W-1:0]       bytes_sent,
    output reg                     address_error
);

    localparam [1:0] S_IDLE  = 2'd0;
    localparam [1:0] S_WAIT  = 2'd1;
    localparam [1:0] S_SEND  = 2'd2;

    reg [7:0] mem [0:WIDTH-1];
    reg [1:0] state;
    reg [ADDR_W-1:0] read_addr;
    reg [COUNT_W-1:0] remain;
    reg [7:0] delay_count;
    reg [7:0] data_q;

    assign m_valid = (state == S_SEND);
    assign m_last = (state == S_SEND) && (remain == {{(COUNT_W-1){1'b0}}, 1'b1});
    assign m_data = data_q;

    always @(posedge clk) begin
        if (write_en) begin
            if (write_addr < WIDTH)
                mem[write_addr] <= write_data;
            else
                address_error <= 1'b1;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            busy <= 1'b0;
            done <= 1'b0;
            bytes_sent <= {COUNT_W{1'b0}};
            read_addr <= {ADDR_W{1'b0}};
            remain <= {COUNT_W{1'b0}};
            delay_count <= 8'd0;
            data_q <= 8'd0;
        end else begin
            done <= 1'b0;

            if (start && (state == S_IDLE) && (length != {COUNT_W{1'b0}})) begin
                state <= S_WAIT;
                busy <= 1'b1;
                read_addr <= {ADDR_W{1'b0}};
                remain <= length;
                bytes_sent <= {COUNT_W{1'b0}};
                delay_count <= first_latency;
            end else if (state == S_WAIT) begin
                if (delay_count == 8'd0) begin
                    data_q <= mem[read_addr];
                    state <= S_SEND;
                end else begin
                    delay_count <= delay_count - 8'd1;
                end
            end else if (state == S_SEND && m_ready) begin
                bytes_sent <= bytes_sent + {{(COUNT_W-1){1'b0}}, 1'b1};
                if (remain == {{(COUNT_W-1){1'b0}}, 1'b1}) begin
                    state <= S_IDLE;
                    busy <= 1'b0;
                    done <= 1'b1;
                end else begin
                    read_addr <= read_addr + {{(ADDR_W-1){1'b0}}, 1'b1};
                    remain <= remain - {{(COUNT_W-1){1'b0}}, 1'b1};
                    data_q <= mem[read_addr + {{(ADDR_W-1){1'b0}}, 1'b1}];
                end
            end
        end
    end

endmodule

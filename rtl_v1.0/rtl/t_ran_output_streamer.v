// Sequential output-RAM read streamer.
//
// After the layer FSM has finished writing all output lanes, this module
// presents output bytes on a valid/ready stream.  The output RAM itself is
// asynchronous; the ADDR wait state gives the read data time to settle.

`timescale 1ns/1ps

module t_ran_output_streamer #(
    parameter integer ADDR_W = 10,
    parameter integer COUNT_W = 16
) (
    input  wire                       clk,
    input  wire                       rst_n,
    input  wire                       start,
    input  wire [COUNT_W-1:0]         output_count,

    output wire [ADDR_W-1:0]          read_addr,
    input  wire [7:0]                 read_data,

    output wire                       m_valid,
    input  wire                       m_ready,
    output wire [7:0]                 m_data,

    output wire                       busy,
    output reg                        done,
    output reg  [COUNT_W-1:0]         bytes_sent
);

    localparam [1:0] S_IDLE = 2'd0;
    localparam [1:0] S_ADDR = 2'd1;
    localparam [1:0] S_DATA = 2'd2;

    reg [1:0] state;
    reg [COUNT_W-1:0] idx;

    assign read_addr = idx[ADDR_W-1:0];
    assign m_valid = (state == S_DATA);
    assign m_data = read_data;
    assign busy = (state != S_IDLE);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            idx <= {COUNT_W{1'b0}};
            bytes_sent <= {COUNT_W{1'b0}};
            done <= 1'b0;
        end else begin
            done <= 1'b0;

            if (start && state == S_IDLE) begin
                idx <= {COUNT_W{1'b0}};
                bytes_sent <= {COUNT_W{1'b0}};
                state <= S_ADDR;
            end else begin
                case (state)
                    S_ADDR: begin
                        state <= S_DATA;
                    end

                    S_DATA: begin
                        if (m_ready) begin
                            bytes_sent <= bytes_sent + 16'd1;

                            if (idx == output_count-1) begin
                                done <= 1'b1;
                                state <= S_IDLE;
                            end else begin
                                idx <= idx + 16'd1;
                                state <= S_ADDR;
                            end
                        end
                    end

                    default: begin
                        state <= S_IDLE;
                    end
                endcase
            end
        end
    end

endmodule

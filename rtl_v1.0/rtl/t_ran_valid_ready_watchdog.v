// Continuous valid/ready stall monitor.
//
// The counter only advances while valid is asserted and ready is low.  A
// completed handshake, a withdrawn valid, or a clear pulse resets the current
// stall count.  max_stall_cycles records the longest back-to-back stall.
// timeout remains set after TIMEOUT_CYCLES and can be cleared by clear.

`timescale 1ns/1ps

module t_ran_valid_ready_watchdog #(
    parameter integer TIMEOUT_CYCLES = 16384,
    parameter integer COUNT_W       = 16
) (
    input  wire                       clk,
    input  wire                       rst_n,
    input  wire                       clear,
    input  wire                       valid,
    input  wire                       ready,

    output reg  [COUNT_W-1:0]         stall_cycles,
    output reg  [COUNT_W-1:0]         max_stall_cycles,
    output reg                        timeout
);

    wire handshake = valid && ready;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            stall_cycles <= {COUNT_W{1'b0}};
            max_stall_cycles <= {COUNT_W{1'b0}};
            timeout <= 1'b0;
        end else if (clear) begin
            stall_cycles <= {COUNT_W{1'b0}};
            max_stall_cycles <= {COUNT_W{1'b0}};
            timeout <= 1'b0;
        end else begin
            if (handshake || !valid) begin
                stall_cycles <= {COUNT_W{1'b0}};
            end else if (!timeout) begin
                if (stall_cycles != TIMEOUT_CYCLES[COUNT_W-1:0])
                    stall_cycles <= stall_cycles + {{(COUNT_W-1){1'b0}}, 1'b1};

                if (stall_cycles > max_stall_cycles)
                    max_stall_cycles <= stall_cycles;

                if (stall_cycles == TIMEOUT_CYCLES[COUNT_W-1:0]-1)
                    timeout <= 1'b1;
            end
        end
    end

endmodule

// T-RAN inferred 8-lane integer softmax v0.3.
//
// The input is a packed vector of eight signed 16-bit logits.  The output is
// eight unsigned byte probabilities scaled to 0..255.  The exponential uses
// a small Q8 approximation of exp(-d/4):
//
//   e_d ~= 256 * (0.7788)^d
//
// Differences larger than the 31-entry reach are clamped to 31.  The final
// normalization uses integer division and floors each lane; the output sum
// need not equal 255 because integer probability quantization loses the
// rounding remainder.  A production implementation should define a
// remainder-distribution or largest-remainder rule if exact sum=255 is
// required.

`timescale 1ns/1ps

module t_ran_softmax8 #(
    parameter integer LANES     = 8,
    parameter integer LOGIT_W   = 16,
    parameter integer EXP_Q     = 8,
    parameter integer OUT_SCALE = 255
) (
    input  wire                       clk,
    input  wire                       rst_n,
    input  wire                       start,
    input  wire [LANES*LOGIT_W-1:0]   x_flat,
    output reg  [LANES*8-1:0]         y_flat,
    output reg                        done,
    output reg  [15:0]                max_logit,
    output reg  [31:0]                exp_sum,
    output reg  [3:0]                 state
);

    localparam [3:0] S_IDLE = 4'd0;
    localparam [3:0] S_MAX  = 4'd1;
    localparam [3:0] S_EXP  = 4'd2;
    localparam [3:0] S_NORM = 4'd3;
    localparam [3:0] S_DONE = 4'd4;

    reg [2:0] idx;
    reg signed [LOGIT_W-1:0] maxv;
    reg signed [LOGIT_W-1:0] diff;
    reg [4:0] clamped;
    reg [EXP_Q+7:0] exp_lut [0:LANES-1];
    reg [31:0] sumv;
    integer i;

    function [EXP_Q+7:0] exp_neg_quarter_q8;
        input [4:0] d;
        integer k;
        begin
            exp_neg_quarter_q8 = 256;
            // Constant bound is required for synthesis; unused iterations
            // are guarded by the variable d.
            for (k = 0; k < 31; k = k + 1) begin
                if (k < d)
                    exp_neg_quarter_q8 =
                        (exp_neg_quarter_q8 * 16'd199) >> 8;
            end
        end
    endfunction

    wire signed [LOGIT_W-1:0] x_lane [0:LANES-1];
    generate
        genvar g;
        for (g = 0; g < LANES; g = g + 1) begin : gen_lane
            assign x_lane[g] = x_flat[g*LOGIT_W +: LOGIT_W];
        end
    endgenerate

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            done <= 1'b0;
            idx <= 3'd0;
            maxv <= 0;
            sumv <= 0;
            max_logit <= 0;
            exp_sum <= 0;
            y_flat <= {LANES{8'd0}};
            for (i = 0; i < LANES; i = i + 1)
                exp_lut[i] <= 0;
        end else begin
            case (state)
                S_IDLE: begin
                    done <= 1'b0;
                    if (start) begin
                        idx <= 3'd0;
                        maxv <= x_lane[0];
                        sumv <= 32'd0;
                        state <= S_MAX;
                    end
                end

                S_MAX: begin
                    if (x_lane[idx] > maxv)
                        maxv <= x_lane[idx];

                    if (idx == LANES-1) begin
                        idx <= 3'd0;
                        state <= S_EXP;
                    end else begin
                        idx <= idx + 3'd1;
                    end
                end

                S_EXP: begin
                    begin : exp_one
                        diff = maxv - x_lane[idx];
                        clamped = (diff > 16'd31) ? 5'd31 : diff[4:0];
                        exp_lut[idx] <= exp_neg_quarter_q8(clamped);
                        sumv <= sumv + exp_neg_quarter_q8(clamped);
                    end

                    if (idx == LANES-1) begin
                        idx <= 3'd0;
                        max_logit <= maxv;
                        exp_sum <= sumv + exp_neg_quarter_q8(clamped);
                        state <= S_NORM;
                    end else begin
                        idx <= idx + 3'd1;
                    end
                end

                S_NORM: begin
                    // The sum is registered one cycle after the final EXP
                    // update; use exp_sum which includes the last term.
                    y_flat[idx*8 +: 8] <=
                        (exp_sum == 32'd0) ? 8'd0 :
                        ((exp_lut[idx] * OUT_SCALE) / exp_sum);

                    if (idx == LANES-1) begin
                        state <= S_DONE;
                    end else begin
                        idx <= idx + 3'd1;
                    end
                end

                S_DONE: begin
                    done <= 1'b1;
                    state <= S_IDLE;
                end

                default: begin
                    state <= S_IDLE;
                end
            endcase
        end
    end

endmodule

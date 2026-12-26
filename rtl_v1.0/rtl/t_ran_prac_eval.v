// Generic sequential piecewise-rational PRAC evaluator skeleton v0.3.
//
// The paper/video does not expose the actual coefficient table, segment
// boundaries, fixed-point format, or denominator handling.  This module is
// therefore a *parameterized arithmetic shell*, not a claim that its
// coefficients reproduce the author's PRAC function.
//
// For one selected segment:
//
//   y = C + sum_i A_i / (B_i + x)
//
// All values are signed fixed-point integers.  A denominator equal to zero is
// guarded to +1 and den_zero is asserted; this is a simulation-safe fallback,
// not a numerical solution to a genuine pole.  A production design needs an
// explicit segment map, saturation policy, rounding rule, and pole/overflow
// exception behavior.

`timescale 1ns/1ps

module t_ran_prac_eval #(
    parameter integer TERMS    = 4,
    parameter integer COEF_W   = 32,
    parameter integer X_W      = 32,
    parameter integer ACC_W    = 64,
    parameter integer OUT_W    = 32
) (
    input  wire                       clk,
    input  wire                       rst_n,
    input  wire                       start,
    input  wire signed [X_W-1:0]      x,
    input  wire [TERMS*COEF_W-1:0]     a_flat,
    input  wire [TERMS*COEF_W-1:0]     b_flat,
    input  wire signed [COEF_W-1:0]    c,
    output reg  signed [OUT_W-1:0]     y,
    output reg                        done,
    output reg                        den_zero,
    output reg                        overflow,
    output reg  [3:0]                 state,
    output reg  [7:0]                 term_idx
);

    localparam [3:0] S_IDLE = 4'd0;
    localparam [3:0] S_RUN  = 4'd1;
    localparam [3:0] S_DONE = 4'd2;
    localparam signed [OUT_W-1:0] POS_MAX = {1'b0, {OUT_W-1{1'b1}}};
    localparam signed [OUT_W-1:0] NEG_MIN = {1'b1, {OUT_W-1{1'b0}}};

    reg signed [ACC_W-1:0] acc;
    reg signed [COEF_W-1:0] a_i;
    reg signed [COEF_W-1:0] b_i;
    reg signed [X_W-1:0] x_i;
    reg signed [COEF_W-1:0] den;
    reg signed [COEF_W-1:0] quotient;
    integer i;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            done <= 1'b0;
            den_zero <= 1'b0;
            overflow <= 1'b0;
            term_idx <= 8'd0;
            acc <= 0;
            y <= 0;
        end else begin
            case (state)
                S_IDLE: begin
                    done <= 1'b0;
                    den_zero <= 1'b0;
                    overflow <= 1'b0;
                    if (start) begin
                        acc <= {{(ACC_W-COEF_W){c[COEF_W-1]}}, c};
                        term_idx <= 8'd0;
                        state <= S_RUN;
                    end
                end

                S_RUN: begin
                    a_i = a_flat[term_idx*COEF_W +: COEF_W];
                    b_i = b_flat[term_idx*COEF_W +: COEF_W];
                    x_i = x;
                    den = b_i + {{(COEF_W-X_W){x_i[X_W-1]}}, x_i};

                    if (den == 0) begin
                        den = 1;
                        den_zero <= 1'b1;
                    end

                    quotient = a_i / den;
                    acc = acc + {{(ACC_W-COEF_W){quotient[COEF_W-1]}}, quotient};

                    if (term_idx == TERMS-1) begin
                        if (acc > POS_MAX || acc < NEG_MIN)
                            overflow <= 1'b1;

                        if (acc > POS_MAX)
                            y <= POS_MAX;
                        else if (acc < NEG_MIN)
                            y <= NEG_MIN;
                        else
                            y <= acc[OUT_W-1:0];

                        state <= S_DONE;
                    end else begin
                        term_idx <= term_idx + 8'd1;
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

// T-RAN inferred fixed-point requantization block v0.3.
//
// q = saturate_s8(round_half_up(acc * scale / 2^shift) + zero_point)
//
// The signed product and shift use a wider intermediate word.  The module is
// intentionally simple: it does not perform per-channel scales, affine
// quantization, rounding-to-nearest-even, or hardware division.  Those are
// separate integration decisions and must match the software quantizer.

`timescale 1ns/1ps

module t_ran_requant #(
    parameter integer ACC_W   = 24,
    parameter integer SCALE_W = 32,
    parameter integer SHIFT_W = 8,
    parameter integer ZP_W    = 8,
    parameter integer OUT_W   = 8
) (
    input  wire signed [ACC_W-1:0]   acc,
    input  wire signed [SCALE_W-1:0]  scale,
    input  wire [SHIFT_W-1:0]        shift,
    input  wire signed [ZP_W-1:0]     zero_point,
    output reg  signed [OUT_W-1:0]    result,
    output wire                      overflow
);

    localparam integer PROD_W = ACC_W + SCALE_W;
    localparam integer SHIFT_MAX = PROD_W - 2;

    wire signed [PROD_W-1:0] product;
    wire [SHIFT_W-1:0] eff_shift;
    wire signed [PROD_W-1:0] rounded;
    wire signed [PROD_W-1:0] shifted;

    assign product = acc * scale;
    assign eff_shift = (shift > SHIFT_MAX[SHIFT_W-1:0]) ?
                       SHIFT_MAX[SHIFT_W-1:0] : shift;

    // For shift=0 there is no half-unit correction.  For shift>0, adding
    // 2^(shift-1) before arithmetic right shift implements floor(x/2^s + 1/2),
    // i.e. half-up rounding for the integer division used by this model.
    assign rounded = (eff_shift == 0) ? product :
                     ((product + ({{(PROD_W-1){1'b0}}, 1'b1} << (eff_shift-1)))
                      >>> eff_shift);

    assign shifted = rounded + {{(PROD_W-ZP_W){zero_point[ZP_W-1]}}, zero_point};

    assign overflow = (shifted > 127) || (shifted < -128);

    always @* begin
        if (shifted > 127)
            result = 8'sd127;
        else if (shifted < -128)
            result = -8'sd128;
        else
            result = shifted[OUT_W-1:0];
    end

endmodule

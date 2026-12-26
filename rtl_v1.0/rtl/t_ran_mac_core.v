// T-RAN inferred MAC core experiment v0.1
//
// ARCH:
//   0 = P256: 8 rows x 32 columns, all products in one page cycle.
//   1 = S8:   8 multipliers, one input column per cycle, 32 cycles/page.
//   2 = S1:   1 multiplier, one (row,column) product per cycle, 256 cycles/page.
//
// The DUT performs one input page and accumulates into per-row registers.
// Weight/input loading is not included in cycle_count; the runner separately
// models ROM bandwidth. This is a functional timing experiment, not a
// Minecraft/redstone netlist.

`timescale 1ns/1ps

module t_ran_mac_core #(
    parameter integer GROUP_SIZE  = 8,
    parameter integer PAGE_SIZE   = 32,
    parameter integer DATA_W      = 8,
    parameter integer PRODUCT_W   = 16,
    parameter integer ACC_W       = 24,
    parameter integer ARCH        = 0,
    parameter integer SATURATE    = 1
) (
    input  wire                                  clk,
    input  wire                                  rst_n,
    input  wire                                  start,
    input  wire [PAGE_SIZE*DATA_W-1:0]           x_flat,
    input  wire [GROUP_SIZE*PAGE_SIZE*DATA_W-1:0] w_flat,
    output reg                                   done,
    output reg  [15:0]                           cycle_count,
    output wire [GROUP_SIZE*ACC_W-1:0]           acc_flat,
    output wire [GROUP_SIZE-1:0]                 overflow_flat
);

    localparam integer IDX_W = 16;
    localparam integer SUM_W = 24; // 32 * 128 * 128 = 524288, needs 20 bits

    reg signed [ACC_W-1:0] acc_r [0:GROUP_SIZE-1];
    reg                    overflow_r [0:GROUP_SIZE-1];
    reg                    running;
    reg [IDX_W-1:0]        idx;
    reg [15:0]             j_cnt;

    integer k;
    integer j;
    reg signed [DATA_W-1:0]   xb;
    reg signed [DATA_W-1:0]   wb;
    reg signed [PRODUCT_W-1:0] prod;
    reg signed [SUM_W-1:0]    sum;

    localparam signed [ACC_W-1:0] ACC_HI = {1'b0, {(ACC_W-1){1'b1}}};
    localparam signed [ACC_W-1:0] ACC_LO = {1'b1, {(ACC_W-1){1'b0}}};

    function signed [ACC_W-1:0] clamp_acc;
        input signed [SUM_W-1:0] value;
        begin
            if (value > ACC_HI)
                clamp_acc = ACC_HI;
            else if (value < ACC_LO)
                clamp_acc = ACC_LO;
            else
                clamp_acc = value[ACC_W-1:0];
        end
    endfunction

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            done <= 1'b0;
            running <= 1'b0;
            cycle_count <= 16'd0;
            idx <= {IDX_W{1'b0}};
            j_cnt <= 16'd0;
            for (k = 0; k < GROUP_SIZE; k = k + 1) begin
                acc_r[k] <= {ACC_W{1'b0}};
                overflow_r[k] <= 1'b0;
            end
        end else if (start) begin
            done <= 1'b0;
            running <= 1'b1;
            cycle_count <= 16'd0;
            idx <= {IDX_W{1'b0}};
            j_cnt <= 16'd0;
            for (k = 0; k < GROUP_SIZE; k = k + 1) begin
                acc_r[k] <= {ACC_W{1'b0}};
                overflow_r[k] <= 1'b0;
            end
        end else if (running) begin
            cycle_count <= cycle_count + 16'd1;

            if (ARCH == 0) begin
                // P256: one complete 8x32 page in this active edge.
                for (k = 0; k < GROUP_SIZE; k = k + 1) begin
                    sum = {SUM_W{1'b0}};
                    for (j = 0; j < PAGE_SIZE; j = j + 1) begin
                        xb = x_flat[j*DATA_W +: DATA_W];
                        wb = w_flat[(k*PAGE_SIZE+j)*DATA_W +: DATA_W];
                        prod = $signed(xb) * $signed(wb);
                        sum = sum + prod;
                    end

                    if (SATURATE) begin
                        if ((sum > ACC_HI) || (sum < ACC_LO))
                            overflow_r[k] <= 1'b1;
                        acc_r[k] <= clamp_acc(sum);
                    end else begin
                        if ((sum > ACC_HI) || (sum < ACC_LO))
                            overflow_r[k] <= 1'b1;
                        acc_r[k] <= sum[ACC_W-1:0];
                    end
                end
                done <= 1'b1;
                running <= 1'b0;
            end else if (ARCH == 1) begin
                // S8: one input column j, all eight output rows.
                for (k = 0; k < GROUP_SIZE; k = k + 1) begin
                    xb = x_flat[j_cnt*DATA_W +: DATA_W];
                    wb = w_flat[(k*PAGE_SIZE+j_cnt)*DATA_W +: DATA_W];
                    prod = $signed(xb) * $signed(wb);
                    sum = acc_r[k] + prod;

                    if (SATURATE) begin
                        if ((sum > ACC_HI) || (sum < ACC_LO))
                            overflow_r[k] <= 1'b1;
                        acc_r[k] <= clamp_acc(sum);
                    end else begin
                        if ((sum > ACC_HI) || (sum < ACC_LO))
                            overflow_r[k] <= 1'b1;
                        acc_r[k] <= sum[ACC_W-1:0];
                    end
                end

                if (j_cnt == PAGE_SIZE-1) begin
                    done <= 1'b1;
                    running <= 1'b0;
                end else begin
                    j_cnt <= j_cnt + 16'd1;
                end
            end else begin
                // S1: one MAC per cycle, row-major over (k,j).
                j = idx / GROUP_SIZE;
                k = idx % GROUP_SIZE;
                xb = x_flat[j*DATA_W +: DATA_W];
                wb = w_flat[(k*PAGE_SIZE+j)*DATA_W +: DATA_W];
                prod = $signed(xb) * $signed(wb);
                sum = acc_r[k] + prod;

                if (SATURATE) begin
                    if ((sum > ACC_HI) || (sum < ACC_LO))
                        overflow_r[k] <= 1'b1;
                    acc_r[k] <= clamp_acc(sum);
                end else begin
                    if ((sum > ACC_HI) || (sum < ACC_LO))
                        overflow_r[k] <= 1'b1;
                    acc_r[k] <= sum[ACC_W-1:0];
                end

                if (idx == GROUP_SIZE*PAGE_SIZE-1) begin
                    done <= 1'b1;
                    running <= 1'b0;
                end else begin
                    idx <= idx + {{(IDX_W-1){1'b0}}, 1'b1};
                end
            end
        end
    end

    genvar gi;
    generate
        for (gi = 0; gi < GROUP_SIZE; gi = gi + 1) begin : pack_acc
            assign acc_flat[gi*ACC_W +: ACC_W] = acc_r[gi];
            assign overflow_flat[gi] = overflow_r[gi];
        end
    endgenerate

endmodule

// T-RAN inferred full-layer engine v0.2.
//
// This wraps the page MAC core with:
//   - logical address generation,
//   - input/weight/bias byte RAMs,
//   - cross-page accumulators,
//   - bias + ReLU,
//   - tail-group masking/zero padding,
//   - A/B ping-pong RAM banks,
//   - group/page FSM and cycle counting.
//
// It is a functional timing model. The cycle count includes byte loading and
// MAC compute, but not an external peripheral or a real redstone clock domain.

`timescale 1ns/1ps

module t_ran_layer_engine #(
    parameter integer GROUP_SIZE    = 8,
    parameter integer PAGE_SIZE     = 32,
    parameter integer DATA_W        = 8,
    parameter integer ACC_W         = 24,
    parameter integer ARCH          = 1,       // 0=P256, 1=S8, 2=S1
    parameter integer SATURATE      = 1,
    parameter integer ZERO_PAD      = 1,
    parameter integer RAM_W        = 512,
    parameter integer RAM_ADDR_W   = 10,
    parameter integer WEIGHT_W      = 262144,
    parameter integer W_ADDR_W     = 18,
    parameter integer BIAS_W       = 4096,
    parameter integer B_ADDR_W     = 12,
    parameter integer QUANT_EN     = 0,
    parameter integer SCALE_W      = 32,
    parameter integer SHIFT_W      = 8,
    parameter integer ZP_W         = 8
) (
    input  wire                         clk,
    input  wire                         rst_n,
    input  wire                         start,

    input  wire [15:0]                  in_dim,
    input  wire [15:0]                  out_dim,
    input  wire [15:0]                  weight_offset,
    input  wire [15:0]                  bias_offset,
    input  wire                         input_bank,
    input  wire                         output_bank,
    input  wire [1:0]                   activation, // 0=identity,1=ReLU

    // Optional per-tensor affine requantization after bias/activation.
    input  wire signed [SCALE_W-1:0]    quant_scale,
    input  wire [SHIFT_W-1:0]           quant_shift,
    input  wire signed [ZP_W-1:0]       quant_zero_point,

    output reg                          done,
    output reg  [31:0]                  cycles,
    output wire [15:0]                  groups,
    output wire [15:0]                  pages,

    // External input-RAM write port. The testbench loads one bank before run.
    input  wire                         ext_we,
    input  wire                         ext_bank,
    input  wire [RAM_ADDR_W-1:0]        ext_addr,
    input  wire [7:0]                   ext_data,

    // Weight and bias memory write ports.
    input  wire                         w_we,
    input  wire [W_ADDR_W-1:0]          w_addr,
    input  wire [7:0]                   w_data,
    input  wire                         b_we,
    input  wire [B_ADDR_W-1:0]          b_addr,
    input  wire [7:0]                   b_data,

    // Output read port after completion.
    input  wire                         read_bank,
    input  wire [RAM_ADDR_W-1:0]        read_addr,
    output wire [7:0]                   read_data
);

    localparam [3:0] S_IDLE      = 4'd0;
    localparam [3:0] S_LOAD_X    = 4'd1;
    localparam [3:0] S_LOAD_W    = 4'd2;
    localparam [3:0] S_MAC_START = 4'd3;
    localparam [3:0] S_MAC_WAIT = 4'd4;
    localparam [3:0] S_MAC_ACCUM = 4'd5;
    localparam [3:0] S_FINALIZE = 4'd6;
    localparam [3:0] S_WRITE     = 4'd7;
    localparam [3:0] S_NEXT      = 4'd8;
    localparam [3:0] S_DONE      = 4'd9;

    reg [3:0] state;

    reg [15:0] in_dim_r;
    reg [15:0] out_dim_r;
    reg [15:0] w_off_r;
    reg [15:0] b_off_r;
    reg        input_bank_r;
    reg        output_bank_r;
    reg [1:0]  act_r;

    reg [15:0] group_r;
    reg [15:0] page_r;
    reg [15:0] load_idx;
    reg [2:0]  final_k;
    reg [2:0]  write_k;
    integer    i;

    reg [PAGE_SIZE*DATA_W-1:0] x_flat;
    reg [GROUP_SIZE*PAGE_SIZE*DATA_W-1:0] w_flat;

    reg signed [ACC_W-1:0] acc_r [0:GROUP_SIZE-1];
    reg signed [ACC_W-1:0] final_sum;
    reg [7:0] out_byte [0:GROUP_SIZE-1];

    wire [15:0] groups_w;
    wire [15:0] pages_w;
    assign groups_w = (out_dim_r + 16'd7) >> 3;
    assign pages_w  = (in_dim_r + 16'd31) >> 5;
    assign groups = groups_w;
    assign pages  = pages_w;

    // Address generation.
    wire [31:0] input_addr;
    wire [31:0] weight_addr;
    wire [31:0] bias_addr;
    wire [31:0] output_addr;
    wire        valid_input;
    wire        valid_output;

    wire [15:0] cur_j = load_idx[4:0];
    wire [2:0] cur_k =
        (state == S_LOAD_W) ? load_idx[7:5] :
        (state == S_FINALIZE) ? final_k :
        (state == S_WRITE) ? write_k :
        3'd0;

    t_ran_address_gen #(.ADDR_W(32)) addr_gen (
        .in_dim(in_dim_r),
        .out_dim(out_dim_r),
        .weight_offset(w_off_r),
        .bias_offset(b_off_r),
        .group(group_r),
        .page(page_r),
        .j(cur_j),
        .k(cur_k),
        .input_addr(input_addr),
        .weight_addr(weight_addr),
        .bias_addr(bias_addr),
        .output_addr(output_addr),
        .valid_input(valid_input),
        .valid_output(valid_output)
    );

    // Input RAM A/B with external write arbitration.
    wire        ram_a_we;
    wire        ram_b_we;
    wire [RAM_ADDR_W-1:0] ram_a_addr;
    wire [RAM_ADDR_W-1:0] ram_b_addr;
    wire [7:0]  ram_a_wdata;
    wire [7:0]  ram_b_wdata;
    wire [7:0]  ram_a_rdata;
    wire [7:0]  ram_b_rdata;

    wire        ext_a_we = ext_we && (ext_bank == 1'b0);
    wire        ext_b_we = ext_we && (ext_bank == 1'b1);
    wire        engine_write = (state == S_WRITE);
    wire [RAM_ADDR_W-1:0] write_addr = output_addr[RAM_ADDR_W-1:0];
    wire [7:0] write_data = out_byte[write_k];

    wire [RAM_ADDR_W-1:0] input_read_addr;
    assign input_read_addr = input_addr[RAM_ADDR_W-1:0];

    assign ram_a_we = engine_write && (output_bank_r == 1'b0) || ext_a_we;
    assign ram_b_we = engine_write && (output_bank_r == 1'b1) || ext_b_we;
    assign ram_a_addr = ext_a_we ? ext_addr :
                        engine_write ? write_addr :
                        (state == S_LOAD_X) ? input_read_addr :
                        read_addr;
    assign ram_b_addr = ext_b_we ? ext_addr :
                        engine_write ? write_addr :
                        (state == S_LOAD_X) ? input_read_addr :
                        read_addr;
    assign ram_a_wdata = ext_a_we ? ext_data : write_data;
    assign ram_b_wdata = ext_b_we ? ext_data : write_data;

    t_ran_byte_ram #(.WIDTH(RAM_W), .ADDR_W(RAM_ADDR_W)) ram_a (
        .clk(clk), .we(ram_a_we), .addr(ram_a_addr),
        .wdata(ram_a_wdata), .rdata(ram_a_rdata)
    );

    t_ran_byte_ram #(.WIDTH(RAM_W), .ADDR_W(RAM_ADDR_W)) ram_b (
        .clk(clk), .we(ram_b_we), .addr(ram_b_addr),
        .wdata(ram_b_wdata), .rdata(ram_b_rdata)
    );

    wire [7:0] input_rdata = input_bank_r ? ram_b_rdata : ram_a_rdata;
    assign read_data = read_bank ? ram_b_rdata : ram_a_rdata;

    // Weight and bias memories. External writes use w_addr/b_addr; the
    // FSM read path uses generated logical addresses when write is inactive.
    wire [7:0] weight_rdata;
    wire [7:0] bias_rdata;
    wire [W_ADDR_W-1:0] weight_mem_addr;
    wire [B_ADDR_W-1:0] bias_mem_addr;

    assign weight_mem_addr = w_we ? w_addr : weight_addr[W_ADDR_W-1:0];
    assign bias_mem_addr   = b_we ? b_addr : bias_addr[B_ADDR_W-1:0];

    t_ran_byte_ram #(.WIDTH(WEIGHT_W), .ADDR_W(W_ADDR_W)) weight_mem (
        .clk(clk), .we(w_we), .addr(weight_mem_addr),
        .wdata(w_data), .rdata(weight_rdata)
    );

    t_ran_byte_ram #(.WIDTH(BIAS_W), .ADDR_W(B_ADDR_W)) bias_mem (
        .clk(clk), .we(b_we), .addr(bias_mem_addr),
        .wdata(b_data), .rdata(bias_rdata)
    );

    // MAC core.
    wire        mac_start;
    wire        mac_done;
    wire [15:0] mac_cycles;
    wire [GROUP_SIZE*ACC_W-1:0] mac_acc;
    wire [GROUP_SIZE-1:0] mac_overflow;

    assign mac_start = (state == S_MAC_START);

    t_ran_mac_core #(
        .GROUP_SIZE(GROUP_SIZE),
        .PAGE_SIZE(PAGE_SIZE),
        .DATA_W(DATA_W),
        .PRODUCT_W(16),
        .ACC_W(ACC_W),
        .ARCH(ARCH),
        .SATURATE(SATURATE)
    ) mac_core (
        .clk(clk),
        .rst_n(rst_n),
        .start(mac_start),
        .x_flat(x_flat),
        .w_flat(w_flat),
        .done(mac_done),
        .cycle_count(mac_cycles),
        .acc_flat(mac_acc),
        .overflow_flat(mac_overflow)
    );

    function [7:0] quantize_s8;
        input signed [ACC_W-1:0] value;
        input signed [SCALE_W-1:0] scale;
        input [SHIFT_W-1:0] shift;
        input signed [ZP_W-1:0] zp;
        reg signed [ACC_W+SCALE_W-1:0] product;
        reg signed [ACC_W+SCALE_W-1:0] rounded;
        reg signed [ACC_W+SCALE_W-1:0] shifted;
        integer eff_shift;
        begin
            product = value * scale;
            eff_shift = (shift > ACC_W+SCALE_W-2) ?
                        (ACC_W+SCALE_W-2) : shift;

            if (eff_shift == 0)
                rounded = product;
            else
                rounded = (product +
                    ({{(ACC_W+SCALE_W-1){1'b0}}, 1'b1} << (eff_shift-1)))
                    >>> eff_shift;

            shifted = rounded +
                {{(ACC_W+SCALE_W-ZP_W){zp[ZP_W-1]}}, zp};

            if (shifted > 127)
                quantize_s8 = 8'd127;
            else if (shifted < -128)
                quantize_s8 = 8'h80;
            else
                quantize_s8 = shifted[7:0];
        end
    endfunction

    function [7:0] saturate_s8;
        input signed [ACC_W-1:0] value;
        begin
            if (value > 127)
                saturate_s8 = 8'd127;
            else if (value < -128)
                saturate_s8 = 8'h80;
            else
                saturate_s8 = value[7:0];
        end
    endfunction

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            done <= 1'b0;
            cycles <= 32'd0;
            in_dim_r <= 16'd0;
            out_dim_r <= 16'd0;
            w_off_r <= 16'd0;
            b_off_r <= 16'd0;
            input_bank_r <= 1'b0;
            output_bank_r <= 1'b1;
            act_r <= 2'd0;
            group_r <= 16'd0;
            page_r <= 16'd0;
            load_idx <= 16'd0;
            final_k <= 3'd0;
            write_k <= 3'd0;
            x_flat <= {PAGE_SIZE*DATA_W{1'b0}};
            w_flat <= {GROUP_SIZE*PAGE_SIZE*DATA_W{1'b0}};
            for (i = 0; i < GROUP_SIZE; i = i + 1) begin
                acc_r[i] <= {ACC_W{1'b0}};
                out_byte[i] <= 8'd0;
            end
        end else begin
            if (start)
                cycles <= 32'd0;
            else if (state != S_IDLE && state != S_DONE)
                cycles <= cycles + 32'd1;

            case (state)
                S_IDLE: begin
                    done <= 1'b0;
                    if (start) begin
                        in_dim_r <= in_dim;
                        out_dim_r <= out_dim;
                        w_off_r <= weight_offset;
                        b_off_r <= bias_offset;
                        input_bank_r <= input_bank;
                        output_bank_r <= output_bank;
                        act_r <= activation;
                        group_r <= 16'd0;
                        page_r <= 16'd0;
                        load_idx <= 16'd0;
                        final_k <= 3'd0;
                        write_k <= 3'd0;
                        x_flat <= {PAGE_SIZE*DATA_W{1'b0}};
                        w_flat <= {GROUP_SIZE*PAGE_SIZE*DATA_W{1'b0}};
                        for (i = 0; i < GROUP_SIZE; i = i + 1)
                            acc_r[i] <= {ACC_W{1'b0}};
                        state <= S_LOAD_X;
                    end
                end

                S_LOAD_X: begin
                    x_flat[load_idx*DATA_W +: DATA_W] <=
                        valid_input ? input_rdata : 8'd0;

                    if (load_idx == PAGE_SIZE-1) begin
                        load_idx <= 16'd0;
                        state <= S_LOAD_W;
                    end else begin
                        load_idx <= load_idx + 16'd1;
                    end
                end

                S_LOAD_W: begin
                    w_flat[load_idx*DATA_W +: DATA_W] <=
                        (valid_input && valid_output) ? weight_rdata : 8'd0;

                    if (load_idx == GROUP_SIZE*PAGE_SIZE-1) begin
                        load_idx <= 16'd0;
                        state <= S_MAC_START;
                    end else begin
                        load_idx <= load_idx + 16'd1;
                    end
                end

                S_MAC_START: begin
                    state <= S_MAC_WAIT;
                end

                S_MAC_WAIT: begin
                    if (mac_done)
                        state <= S_MAC_ACCUM;
                end

                S_MAC_ACCUM: begin
                    for (i = 0; i < GROUP_SIZE; i = i + 1) begin
                        acc_r[i] <= acc_r[i] +
                            mac_acc[i*ACC_W +: ACC_W];
                    end

                    if (page_r == pages_w-1) begin
                        final_k <= 3'd0;
                        state <= S_FINALIZE;
                    end else begin
                        page_r <= page_r + 16'd1;
                        load_idx <= 16'd0;
                        state <= S_LOAD_X;
                    end
                end

                S_FINALIZE: begin
                    begin : finalize_one
                        final_sum = acc_r[final_k] + $signed(bias_rdata);

                        if (act_r == 2'd1 && final_sum < 0)
                            final_sum = {ACC_W{1'b0}};

                        if (QUANT_EN)
                            out_byte[final_k] <= quantize_s8(
                                final_sum, quant_scale, quant_shift,
                                quant_zero_point);
                        else
                            out_byte[final_k] <= saturate_s8(final_sum);
                    end

                    if (final_k == GROUP_SIZE-1) begin
                        write_k <= 3'd0;
                        state <= S_WRITE;
                    end else begin
                        final_k <= final_k + 3'd1;
                    end
                end

                S_WRITE: begin
                    if (write_k == GROUP_SIZE-1) begin
                        state <= S_NEXT;
                    end else begin
                        write_k <= write_k + 3'd1;
                    end
                end

                S_NEXT: begin
                    if (group_r == groups_w-1) begin
                        state <= S_DONE;
                    end else begin
                        group_r <= group_r + 16'd1;
                        page_r <= 16'd0;
                        load_idx <= 16'd0;
                        final_k <= 3'd0;
                        for (i = 0; i < GROUP_SIZE; i = i + 1)
                            acc_r[i] <= {ACC_W{1'b0}};
                        state <= S_LOAD_X;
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

// T-RAN v1.0 closed-loop two-layer accelerator top.
//
// This is a release-candidate functional simulation integration.  It exposes:
//   - one byte-stream input (X/W pages for layer 1),
//   - one byte-stream output (quantized layer-2 outputs),
//   - a simple 32-bit config/status register interface,
//   - separate bias loading for both layers,
//   - start/done/error/timeout/backpressure status,
//   - soft reset and error recovery.
//
// It is not an AXI/AXI-Lite implementation and is not a target-FPGA timing
// closure.  All memory models are behavioral synchronous/asynchronous RAMs.

`timescale 1ns/1ps

module t_ran_accelerator #(
    parameter integer PAGE_SIZE      = 32,
    parameter integer GROUP_SIZE     = 8,
    parameter integer DATA_W         = 8,
    parameter integer ACC_W          = 24,
    parameter integer RAM_W         = 512,
    parameter integer RAM_ADDR_W    = 10,
    parameter integer BIAS_W        = 4096,
    parameter integer B_ADDR_W      = 12,
    parameter integer QUANT_EN      = 1,
    parameter integer TIMEOUT_CYCLES = 20000,
    parameter integer W_ROM_WORDS    = 1024,
    parameter integer SUPPORT_IN1   = 40,
    parameter integer SUPPORT_OUT1  = 40,
    parameter integer SUPPORT_IN2   = 40,
    parameter integer SUPPORT_OUT2  = 16,
    parameter integer SUPPORT_PAGES2 = 2,
    parameter integer SUPPORT_BATCHES2 = 4
) (
    input  wire                       clk,
    input  wire                       rst_n,

    // External byte stream into layer 1.
    input  wire                       s_valid,
    output wire                       s_ready,
    input  wire [7:0]                 s_data,

    // Quantized output byte stream from layer 2.
    output wire                       m_valid,
    input  wire                       m_ready,
    output wire [7:0]                 m_data,

    // Simple config/status register port.  Addresses are byte addresses; only
    // 32-bit aligned registers are defined.
    input  wire [7:0]                 cfg_addr,
    input  wire                       cfg_we,
    input  wire [31:0]                cfg_wdata,
    output reg  [31:0]                cfg_rdata,

    // Bias loading.  bias_sel=0 selects layer 1, bias_sel=1 selects layer 2.
    input  wire                       bias_we,
    input  wire                       bias_sel,
    input  wire [B_ADDR_W-1:0]        bias_addr,
    input  wire [7:0]                 bias_data,

    output wire                       busy,
    output wire                       done,
    output wire                       error,
    output wire [7:0]                 error_code,
    output wire                       irq,

    output wire [31:0]                cycles,
    output wire [15:0]                bytes_in,
    output wire [15:0]                bytes_out,
    output wire [15:0]                bridge_bytes,
    output wire [15:0]                max_stall_l1,
    output wire [15:0]                max_stall_l2,
    output wire [15:0]                completed_batches_l1,
    output wire [15:0]                completed_batches_l2
);

    localparam [2:0] S_IDLE   = 3'd0;
    localparam [2:0] S_L1     = 3'd1;
    localparam [2:0] S_L2     = 3'd2;
    localparam [2:0] S_OUTPUT = 3'd3;
    localparam [2:0] S_ERROR  = 3'd4;

    localparam [7:0] ERR_NONE          = 8'd0;
    localparam [7:0] ERR_INVALID_DIM   = 8'd1;
    localparam [7:0] ERR_DIM_MISMATCH  = 8'd2;
    localparam [7:0] ERR_BIAS_RANGE    = 8'd3;
    localparam [7:0] ERR_STALL         = 8'd4;
    localparam [7:0] ERR_TIMEOUT       = 8'd5;
    localparam [7:0] ERR_OUTPUT        = 8'd6;
    localparam [7:0] ERR_UNSUPPORTED   = 8'd7;

    reg [2:0] state;
    reg [31:0] cycle_count;
    reg [15:0] bytes_in_r;
    reg [15:0] bytes_out_r;
    reg out_start_r;

    reg [15:0] in1_r, out1_r, in2_r, out2_r;
    reg [31:0] scale1_r, scale2_r;
    reg [7:0]  shift1_r, zp1_r, shift2_r, zp2_r;
    reg [15:0] bias_offset_r;

    reg start1_r, start2_r, bridge_start_r;
    reg done_r, error_r;
    reg [7:0] error_code_r;
    reg error_hold;
    reg soft_reset_pulse;

    wire start_pulse = cfg_we && (cfg_addr == 8'h04) && cfg_wdata[0];
    wire reset_pulse = cfg_we && (cfg_addr == 8'h04) && cfg_wdata[1];

    wire [15:0] pages1 = (in1_r + 16'd31) >> 5;
    wire [15:0] groups1 = (out1_r + 16'd7) >> 3;
    wire [15:0] pages2 = (in2_r + 16'd31) >> 5;
    wire [15:0] groups2 = (out2_r + 16'd7) >> 3;
    wire [15:0] batches1 = pages1 * groups1;
    wire [15:0] batches2 = pages2 * groups2;

    wire l1_done, l2_done;
    wire [31:0] l1_cycles, l2_cycles;
    wire [15:0] l1_groups, l1_pages, l1_total, l1_completed;
    wire [15:0] l2_groups, l2_pages, l2_total, l2_completed;
    wire [31:0] l1_overlap, l2_overlap;
    wire l1_written, l2_written;

    wire l1_data_ready;
    wire l2_data_valid, l2_data_ready;
    wire [7:0] l2_data_in;

    wire [B_ADDR_W-1:0] l1_bias_addr = bias_addr;
    wire [B_ADDR_W-1:0] l2_bias_addr = bias_addr;
    wire l1_bias_we = bias_we && (bias_sel == 1'b0);
    wire l2_bias_we = bias_we && (bias_sel == 1'b1);

    wire [RAM_ADDR_W-1:0] l1_read_addr;
    wire [7:0] l1_read_raw;
    wire [7:0] l1_read_sync;
    wire [RAM_ADDR_W-1:0] l2_read_addr;
    wire [7:0] l2_read_data;

    wire bridge_busy, bridge_done;
    wire [RAM_ADDR_W-1:0] bridge_x_addr;
    wire [RAM_ADDR_W-1:0] bridge_w_addr;
    wire [7:0] bridge_w_data;

    wire out_stream_busy, out_stream_done;
    wire [15:0] out_stream_bytes;

    wire wd1_timeout, wd2_timeout;
    wire [15:0] stall1_current, stall1_max;
    wire [15:0] stall2_current, stall2_max;

    wire engine_rst_n = rst_n && !error_hold;
    wire active = (state == S_L1) || (state == S_L2) || (state == S_OUTPUT);
    wire timeout_now = active && (cycle_count >= TIMEOUT_CYCLES);

    assign busy = active;
    assign done = done_r;
    assign error = error_r;
    assign error_code = error_code_r;
    assign irq = done_r || error_r;
    assign cycles = cycle_count;
    assign bytes_in = bytes_in_r;
    assign bytes_out = bytes_out_r;
    assign max_stall_l1 = stall1_max;
    assign max_stall_l2 = stall2_max;
    assign completed_batches_l1 = l1_completed;
    assign completed_batches_l2 = l2_completed;

    assign s_ready = (state == S_L1) && l1_data_ready;

    function [7:0] validate_config;
        input [15:0] in1;
        input [15:0] out1;
        input [15:0] in2;
        input [15:0] out2;
        input [15:0] bias_off;
        input [7:0] shift1;
        input [7:0] shift2;
        integer g1;
        integer g2;
        integer bias_end1;
        integer bias_end2;
        begin
            validate_config = ERR_NONE;
            g1 = (out1 + 16'd7) >> 3;
            g2 = (out2 + 16'd7) >> 3;
            bias_end1 = bias_off + g1 * GROUP_SIZE;
            bias_end2 = bias_off + g2 * GROUP_SIZE;

            if ((in1 == 16'd0) || (out1 == 16'd0) ||
                (in2 == 16'd0) || (out2 == 16'd0))
                validate_config = ERR_INVALID_DIM;
            else if (in2 != out1)
                validate_config = ERR_DIM_MISMATCH;
            else if ((in1 != SUPPORT_IN1) || (out1 != SUPPORT_OUT1) ||
                     (in2 != SUPPORT_IN2) || (out2 != SUPPORT_OUT2))
                validate_config = ERR_UNSUPPORTED;
            else if ((shift1 > 8'd31) || (shift2 > 8'd31))
                validate_config = ERR_INVALID_DIM;
            else if ((bias_end1 > BIAS_W) || (bias_end2 > BIAS_W) ||
                     (bias_off >= BIAS_W))
                validate_config = ERR_BIAS_RANGE;
        end
    endfunction

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            cycle_count <= 32'd0;
            bytes_in_r <= 16'd0;
            bytes_out_r <= 16'd0;
            out_start_r <= 1'b0;
            in1_r <= 16'd40;
            out1_r <= 16'd40;
            in2_r <= 16'd40;
            out2_r <= 16'd16;
            scale1_r <= 32'sd128;
            scale2_r <= 32'sd8;
            shift1_r <= 8'd8;
            zp1_r <= 8'd0;
            shift2_r <= 8'd8;
            zp2_r <= 8'd0;
            bias_offset_r <= 16'd64;
            start1_r <= 1'b0;
            start2_r <= 1'b0;
            bridge_start_r <= 1'b0;
            done_r <= 1'b0;
            error_r <= 1'b0;
            error_code_r <= ERR_NONE;
            error_hold <= 1'b0;
            soft_reset_pulse <= 1'b0;
        end else begin
            start1_r <= 1'b0;
            start2_r <= 1'b0;
            bridge_start_r <= 1'b0;
            out_start_r <= 1'b0;
            soft_reset_pulse <= reset_pulse;

            // Configuration writes.
            if (cfg_we) begin
                case (cfg_addr)
                    8'h10: in1_r <= cfg_wdata[15:0];
                    8'h14: out1_r <= cfg_wdata[15:0];
                    8'h18: in2_r <= cfg_wdata[15:0];
                    8'h1C: out2_r <= cfg_wdata[15:0];
                    8'h20: scale1_r <= cfg_wdata;
                    8'h24: begin
                        shift1_r <= cfg_wdata[7:0];
                        zp1_r <= cfg_wdata[15:8];
                    end
                    8'h28: scale2_r <= cfg_wdata;
                    8'h2C: begin
                        shift2_r <= cfg_wdata[7:0];
                        zp2_r <= cfg_wdata[15:8];
                    end
                    8'h30: bias_offset_r <= cfg_wdata[15:0];
                    default: begin
                    end
                endcase
            end

            if (reset_pulse) begin
                state <= S_IDLE;
                cycle_count <= 32'd0;
                bytes_in_r <= 16'd0;
                bytes_out_r <= 16'd0;
                out_start_r <= 1'b0;
                done_r <= 1'b0;
                error_r <= 1'b0;
                error_code_r <= ERR_NONE;
                error_hold <= 1'b0;
            end else if (start_pulse && (state == S_IDLE)) begin
                cycle_count <= 32'd0;
                bytes_in_r <= 16'd0;
                bytes_out_r <= 16'd0;
                out_start_r <= 1'b0;
                done_r <= 1'b0;
                error_r <= 1'b0;
                error_code_r <= ERR_NONE;

                if (validate_config(in1_r, out1_r, in2_r, out2_r,
                                    bias_offset_r, shift1_r, shift2_r)
                    != ERR_NONE) begin
                    error_r <= 1'b1;
                    error_code_r <= validate_config(
                        in1_r, out1_r, in2_r, out2_r,
                        bias_offset_r, shift1_r, shift2_r);
                    error_hold <= 1'b1;
                    done_r <= 1'b1;
                    state <= S_ERROR;
                end else begin
                    start1_r <= 1'b1;
                    state <= S_L1;
                end
            end else if (active) begin
                cycle_count <= cycle_count + 32'd1;

                if (s_valid && s_ready)
                    bytes_in_r <= bytes_in_r + 16'd1;

                if (wd1_timeout || wd2_timeout) begin
                    error_r <= 1'b1;
                    error_code_r <= ERR_STALL;
                    error_hold <= 1'b1;
                    done_r <= 1'b1;
                    state <= S_ERROR;
                end else if (timeout_now) begin
                    error_r <= 1'b1;
                    error_code_r <= ERR_TIMEOUT;
                    error_hold <= 1'b1;
                    done_r <= 1'b1;
                    state <= S_ERROR;
                end else begin
                    case (state)
                        S_L1: begin
                            if (l1_done) begin
                                start2_r <= 1'b1;
                                bridge_start_r <= 1'b1;
                                state <= S_L2;
                            end
                        end

                        S_L2: begin
                            if (l2_done) begin
                                out_start_r <= 1'b1;
                                state <= S_OUTPUT;
                            end
                        end

                        S_OUTPUT: begin
                            if (out_stream_done) begin
                                bytes_out_r <= out_stream_bytes;
                                done_r <= 1'b1;
                                state <= S_IDLE;
                            end
                        end

                        default: begin
                        end
                    endcase
                end
            end
        end
    end

    // Register read map.
    always @* begin
        cfg_rdata = 32'd0;
        case (cfg_addr)
            8'h00: cfg_rdata = 32'h00010000;
            8'h04: cfg_rdata = {29'd0, error_r, done_r, busy};
            8'h08: cfg_rdata = {29'd0, error_r, done_r, busy};
            8'h0C: cfg_rdata = {24'd0, error_code_r};
            8'h10: cfg_rdata = {16'd0, in1_r};
            8'h14: cfg_rdata = {16'd0, out1_r};
            8'h18: cfg_rdata = {16'd0, in2_r};
            8'h1C: cfg_rdata = {16'd0, out2_r};
            8'h20: cfg_rdata = scale1_r;
            8'h24: cfg_rdata = {16'd0, zp1_r, shift1_r};
            8'h28: cfg_rdata = scale2_r;
            8'h2C: cfg_rdata = {16'd0, zp2_r, shift2_r};
            8'h30: cfg_rdata = {16'd0, bias_offset_r};
            8'h34: cfg_rdata = cycle_count;
            8'h38: cfg_rdata = {16'd0, bytes_in_r};
            8'h3C: cfg_rdata = {16'd0, bytes_out_r};
            8'h40: cfg_rdata = {16'd0, bridge_bytes};
            8'h44: cfg_rdata = {16'd0, stall1_max};
            8'h48: cfg_rdata = {16'd0, stall2_max};
            8'h4C: cfg_rdata = {
                8'd0,
                groups2[7:0], pages2[7:0],
                groups1[7:0], pages1[7:0]
            };
            default: cfg_rdata = 32'd0;
        endcase
    end

    t_ran_stream_layer_engine #(
        .GROUP_SIZE(GROUP_SIZE),
        .PAGE_SIZE(PAGE_SIZE),
        .DATA_W(DATA_W),
        .ACC_W(ACC_W),
        .RAM_W(RAM_W),
        .RAM_ADDR_W(RAM_ADDR_W),
        .BIAS_W(BIAS_W),
        .B_ADDR_W(B_ADDR_W),
        .QUANT_EN(QUANT_EN)
    ) u_layer1 (
        .clk(clk), .rst_n(engine_rst_n), .start(start1_r),
        .in_dim(SUPPORT_IN1), .out_dim(SUPPORT_OUT1),
        .bias_offset(bias_offset_r), .output_bank(1'b0),
        .activation(2'd1),
        .quant_scale(scale1_r), .quant_shift(shift1_r),
        .quant_zero_point(zp1_r),
        .data_valid(s_valid), .data_in(s_data), .data_ready(l1_data_ready),
        .b_we(l1_bias_we), .b_addr(l1_bias_addr), .b_data(bias_data),
        .read_bank(1'b0), .read_addr(l1_read_addr), .read_data(l1_read_raw),
        .done(l1_done), .cycles(l1_cycles),
        .groups(l1_groups), .pages(l1_pages),
        .total_batches(l1_total), .completed_batches(l1_completed),
        .load_slot(), .compute_slot(),
        .load_batch(), .compute_batch(),
        .overlap_cycles(l1_overlap), .output_written(l1_written)
    );

    t_ran_sync_byte_reader u_l1_output_reader (
        .clk(clk), .rst_n(engine_rst_n),
        .ram_rdata(l1_read_raw),
        .read_data(l1_read_sync)
    );

    t_ran_sync_byte_rom #(
        .WIDTH(W_ROM_WORDS),
        .ADDR_W(RAM_ADDR_W)
    ) u_w2_rom (
        .clk(clk),
        .addr(bridge_w_addr),
        .rdata(bridge_w_data)
    );

    t_ran_output_to_x_bridge #(
        .VALID_X(SUPPORT_OUT1),
        .PAGE_SIZE(PAGE_SIZE),
        .PAGE_COUNT(SUPPORT_PAGES2),
        .W_BYTES(GROUP_SIZE * PAGE_SIZE),
        .BATCH_COUNT(SUPPORT_BATCHES2),
        .ADDR_W(RAM_ADDR_W),
        .COUNT_W(16),
        .READ_LATENCY(1)
    ) u_bridge (
        .clk(clk), .rst_n(engine_rst_n), .start(bridge_start_r),
        .src_read_addr(bridge_x_addr), .src_read_data(l1_read_sync),
        .w_read_addr(bridge_w_addr), .w_read_data(bridge_w_data),
        .dst_valid(l2_data_valid), .dst_ready(l2_data_ready),
        .dst_data(l2_data_in),
        .busy(bridge_busy), .done(bridge_done),
        .bytes_sent(bridge_bytes), .first_byte_cycles()
    );

    t_ran_stream_layer_engine #(
        .GROUP_SIZE(GROUP_SIZE),
        .PAGE_SIZE(PAGE_SIZE),
        .DATA_W(DATA_W),
        .ACC_W(ACC_W),
        .RAM_W(RAM_W),
        .RAM_ADDR_W(RAM_ADDR_W),
        .BIAS_W(BIAS_W),
        .B_ADDR_W(B_ADDR_W),
        .QUANT_EN(QUANT_EN)
    ) u_layer2 (
        .clk(clk), .rst_n(engine_rst_n), .start(start2_r),
        .in_dim(SUPPORT_IN2), .out_dim(SUPPORT_OUT2),
        .bias_offset(bias_offset_r), .output_bank(1'b1),
        .activation(2'd1),
        .quant_scale(scale2_r), .quant_shift(shift2_r),
        .quant_zero_point(zp2_r),
        .data_valid(l2_data_valid), .data_in(l2_data_in),
        .data_ready(l2_data_ready),
        .b_we(l2_bias_we), .b_addr(l2_bias_addr), .b_data(bias_data),
        .read_bank(1'b1), .read_addr(l2_read_addr), .read_data(l2_read_data),
        .done(l2_done), .cycles(l2_cycles),
        .groups(l2_groups), .pages(l2_pages),
        .total_batches(l2_total), .completed_batches(l2_completed),
        .load_slot(), .compute_slot(),
        .load_batch(), .compute_batch(),
        .overlap_cycles(l2_overlap), .output_written(l2_written)
    );

    t_ran_output_streamer #(
        .ADDR_W(RAM_ADDR_W),
        .COUNT_W(16)
    ) u_output_streamer (
        .clk(clk), .rst_n(engine_rst_n),
        .start(out_start_r),
        .output_count(SUPPORT_OUT2),
        .read_addr(l2_read_addr),
        .read_data(l2_read_data),
        .m_valid(m_valid), .m_ready(m_ready), .m_data(m_data),
        .busy(out_stream_busy), .done(out_stream_done),
        .bytes_sent(out_stream_bytes)
    );

    assign l1_read_addr = bridge_busy ? bridge_x_addr : {RAM_ADDR_W{1'b0}};

    t_ran_valid_ready_watchdog #(
        .TIMEOUT_CYCLES(16384), .COUNT_W(16)
    ) u_watchdog_l1 (
        .clk(clk), .rst_n(engine_rst_n), .clear(start1_r),
        .valid(s_valid), .ready(l1_data_ready),
        .stall_cycles(stall1_current),
        .max_stall_cycles(stall1_max),
        .timeout(wd1_timeout)
    );

    t_ran_valid_ready_watchdog #(
        .TIMEOUT_CYCLES(16384), .COUNT_W(16)
    ) u_watchdog_l2 (
        .clk(clk), .rst_n(engine_rst_n), .clear(start2_r),
        .valid(l2_data_valid), .ready(l2_data_ready),
        .stall_cycles(stall2_current),
        .max_stall_cycles(stall2_max),
        .timeout(wd2_timeout)
    );

endmodule

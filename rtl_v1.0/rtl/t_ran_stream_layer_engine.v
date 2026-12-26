// T-RAN v0.6 streaming full-layer page engine.
//
// This extends the v0.5 byte-stream double-buffer page engine with:
//   - multiple input pages per output group,
//   - external bias memory,
//   - ReLU and optional per-tensor requantization,
//   - invalid output-lane masking,
//   - A/B output RAM banks and a read port,
//   - scheduler completion delayed until finalization/writeback.
//
// The external source streams one padded 32-byte X page followed by the
// 8*32-byte weight page for every (group,page) batch.  Invalid X/W positions
// are expected to be zero; invalid output lanes are masked after finalize.

`timescale 1ns/1ps

module t_ran_stream_layer_engine #(
    parameter integer GROUP_SIZE   = 8,
    parameter integer PAGE_SIZE    = 32,
    parameter integer DATA_W       = 8,
    parameter integer ACC_W        = 24,
    parameter integer ARCH         = 1,
    parameter integer SATURATE     = 1,
    parameter integer RAM_W        = 512,
    parameter integer RAM_ADDR_W   = 10,
    parameter integer BIAS_W       = 4096,
    parameter integer B_ADDR_W     = 12,
    parameter integer QUANT_EN     = 1,
    parameter integer SCALE_W      = 32,
    parameter integer SHIFT_W      = 8,
    parameter integer ZP_W         = 8
) (
    input  wire                         clk,
    input  wire                         rst_n,
    input  wire                         start,

    input  wire [15:0]                  in_dim,
    input  wire [15:0]                  out_dim,
    input  wire [15:0]                  bias_offset,
    input  wire                         output_bank,
    input  wire [1:0]                   activation,

    input  wire signed [SCALE_W-1:0]    quant_scale,
    input  wire [SHIFT_W-1:0]           quant_shift,
    input  wire signed [ZP_W-1:0]       quant_zero_point,

    input  wire                         data_valid,
    input  wire [DATA_W-1:0]            data_in,
    output wire                         data_ready,

    input  wire                         b_we,
    input  wire [B_ADDR_W-1:0]          b_addr,
    input  wire [7:0]                   b_data,

    input  wire                         read_bank,
    input  wire [RAM_ADDR_W-1:0]        read_addr,
    output wire [7:0]                   read_data,

    output wire                         done,
    output wire [31:0]                  cycles,
    output wire [15:0]                  groups,
    output wire [15:0]                  pages,
    output wire [15:0]                  total_batches,
    output wire [15:0]                  completed_batches,
    output wire [1:0]                   load_slot,
    output wire [1:0]                   compute_slot,
    output wire [15:0]                  load_batch,
    output wire [15:0]                  compute_batch,
    output wire [31:0]                  overlap_cycles,
    output wire                         output_written
);

    localparam integer X_BYTES = PAGE_SIZE;
    localparam integer W_BYTES = GROUP_SIZE * PAGE_SIZE;
    localparam integer LOAD_BYTES = X_BYTES + W_BYTES;
    localparam integer X_ADDR_W = $clog2(PAGE_SIZE);

    localparam [2:0] S_RUN             = 3'd0;
    localparam [2:0] S_FINAL_BIAS_WAIT = 3'd1;
    localparam [2:0] S_FINAL_BIAS_CAP  = 3'd2;
    localparam [2:0] S_FINAL_WRITE     = 3'd3;
    localparam [2:0] S_DONE_PULSE      = 3'd4;

    reg [2:0] state;
    reg [15:0] in_dim_r;
    reg [15:0] out_dim_r;
    reg [15:0] bias_offset_r;
    reg        output_bank_r;
    reg [1:0]  activation_r;

    // Counts are combinational from the live layer dimensions so the
    // scheduler sees a nonzero batch_count on the same start edge.
    wire [15:0] page_count = (in_dim + 16'd31) >> 5;
    wire [15:0] group_count = (out_dim + 16'd7) >> 3;

    reg [15:0] cur_page;
    reg [15:0] cur_group;
    reg [2:0]  final_k;
    reg [7:0]  bias_captured;
    reg signed [ACC_W-1:0] sum_captured;
    reg [15:0] valid_out_count;

    reg [DATA_W-1:0] x_mem [0:1][0:PAGE_SIZE-1];
    reg [DATA_W-1:0] w_mem [0:1][0:W_BYTES-1];

    reg [15:0] load_addr;
    reg        load_active_r;
    reg        load_done_r;

    wire       load_start;
    wire       compute_start;
    wire       load_active;
    wire       compute_active;
    wire       scheduler_done;
    wire [31:0] scheduler_cycles;

    reg [PAGE_SIZE*DATA_W-1:0] x_flat;
    reg [GROUP_SIZE*PAGE_SIZE*DATA_W-1:0] w_flat;
    wire [GROUP_SIZE*ACC_W-1:0] mac_acc;
    wire [GROUP_SIZE-1:0] mac_overflow;
    wire       mac_done_raw;
    reg        mac_done_d;
    wire       mac_done_pulse;

    reg signed [ACC_W-1:0] acc_r [0:GROUP_SIZE-1];
    reg [31:0] overlap_count_r;
    reg        final_done_pulse;
    reg        output_written_r;

    wire [B_ADDR_W-1:0] bias_read_addr;
    wire [7:0] bias_rdata;
    wire       compute_done;

    wire       out_we;
    wire [RAM_ADDR_W-1:0] out_addr;
    wire [7:0] out_byte;
    wire       ram_a_we;
    wire       ram_b_we;
    wire [RAM_ADDR_W-1:0] ram_a_addr;
    wire [RAM_ADDR_W-1:0] ram_b_addr;
    wire [7:0] ram_a_wdata;
    wire [7:0] ram_b_wdata;
    wire [7:0] ram_a_rdata;
    wire [7:0] ram_b_rdata;

    assign groups = group_count;
    assign pages = page_count;
    assign total_batches = group_count * page_count;
    assign data_ready = load_active_r;
    assign done = scheduler_done;
    assign cycles = scheduler_cycles;
    assign overlap_cycles = overlap_count_r;
    assign output_written = output_written_r;

    assign valid_out_count =
        (out_dim_r >= cur_group * GROUP_SIZE)
            ? (out_dim_r - cur_group * GROUP_SIZE)
            : 16'd0;

    assign bias_read_addr = bias_offset_r + cur_group * GROUP_SIZE + final_k;
    assign out_addr = cur_group * GROUP_SIZE + final_k;

    t_ran_prefetch_scheduler #(.BATCH_W(16)) u_sched (
        .clk(clk),
        .rst_n(rst_n),
        .start(start),
        .batch_count(total_batches),
        .load_done(load_done_r),
        .compute_done(compute_done),
        .load_start(load_start),
        .compute_start(compute_start),
        .batch_done(),
        .done(scheduler_done),
        .cycles(scheduler_cycles),
        .load_slot(load_slot),
        .compute_slot(compute_slot),
        .load_batch(load_batch),
        .compute_batch(compute_batch),
        .completed_batches(completed_batches),
        .prefetch_ready(),
        .load_active(load_active),
        .compute_active(compute_active)
    );

    // Scheduler completion is delayed for the last page of each group until
    // bias/activation/quantization/output writeback has finished.
    wire last_page = (cur_page == page_count - 16'd1);
    assign compute_done =
        (mac_done_pulse && !last_page) || final_done_pulse;

    // Byte loader.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            load_addr <= 16'd0;
            load_active_r <= 1'b0;
            load_done_r <= 1'b0;
        end else begin
            load_done_r <= 1'b0;

            if (load_start) begin
                load_active_r <= 1'b1;
                load_addr <= 16'd0;
            end else if (load_active_r && data_valid) begin
                if (load_addr < X_BYTES)
                    x_mem[load_slot][load_addr[X_ADDR_W-1:0]] <= data_in;
                else
                    w_mem[load_slot][load_addr - X_BYTES] <= data_in;

                if (load_addr == LOAD_BYTES-1) begin
                    load_active_r <= 1'b0;
                    load_done_r <= 1'b1;
                end else begin
                    load_addr <= load_addr + 16'd1;
                end
            end
        end
    end

    always @* begin
        for (integer j = 0; j < PAGE_SIZE; j = j + 1)
            x_flat[j*DATA_W +: DATA_W] = x_mem[compute_slot][j];

        for (integer k = 0; k < GROUP_SIZE; k = k + 1) begin
            for (integer j = 0; j < PAGE_SIZE; j = j + 1)
                w_flat[(k*PAGE_SIZE+j)*DATA_W +: DATA_W] =
                    w_mem[compute_slot][k*PAGE_SIZE+j];
        end
    end

    t_ran_mac_core #(
        .GROUP_SIZE(GROUP_SIZE),
        .PAGE_SIZE(PAGE_SIZE),
        .DATA_W(DATA_W),
        .PRODUCT_W(16),
        .ACC_W(ACC_W),
        .ARCH(ARCH),
        .SATURATE(SATURATE)
    ) u_mac (
        .clk(clk),
        .rst_n(rst_n),
        .start(compute_start),
        .x_flat(x_flat),
        .w_flat(w_flat),
        .done(mac_done_raw),
        .cycle_count(),
        .acc_flat(mac_acc),
        .overflow_flat(mac_overflow)
    );

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            mac_done_d <= 1'b0;
        else
            mac_done_d <= mac_done_raw;
    end

    assign mac_done_pulse = mac_done_raw && !mac_done_d;

    t_ran_byte_ram #(
        .WIDTH(BIAS_W),
        .ADDR_W(B_ADDR_W),
        .READ_LATENCY(1)
    ) u_bias_ram (
        .clk(clk),
        .we(b_we),
        .addr(b_we ? b_addr : bias_read_addr),
        .wdata(b_data),
        .rdata(bias_rdata)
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

    function [7:0] finalize_lane;
        input signed [ACC_W-1:0] sum;
        input [7:0] bias_byte;
        input [2:0] lane;
        reg signed [ACC_W-1:0] biased;
        reg signed [ACC_W-1:0] activated;
        begin
            biased = sum + $signed(bias_byte);

            if (activation_r == 2'd1 && biased < 0)
                activated = {ACC_W{1'b0}};
            else
                activated = biased;

            if (lane < valid_out_count) begin
                if (QUANT_EN)
                    finalize_lane = quantize_s8(
                        activated, quant_scale, quant_shift, quant_zero_point);
                else if (activated > 127)
                    finalize_lane = 8'd127;
                else if (activated < -128)
                    finalize_lane = 8'h80;
                else
                    finalize_lane = activated[7:0];
            end else begin
                finalize_lane = 8'd0;
            end
        end
    endfunction

    // Output RAMs.  The streaming engine only writes the selected output bank;
    // external readback uses the other bank when ping-ponging across layers.
    assign out_we = (state == S_FINAL_WRITE);
    assign ram_a_we = out_we && (output_bank_r == 1'b0);
    assign ram_b_we = out_we && (output_bank_r == 1'b1);
    assign ram_a_addr = out_we ? out_addr : read_addr;
    assign ram_b_addr = out_we ? out_addr : read_addr;
    assign ram_a_wdata = out_byte;
    assign ram_b_wdata = out_byte;
    assign read_data = read_bank ? ram_b_rdata : ram_a_rdata;

    t_ran_byte_ram #(.WIDTH(RAM_W), .ADDR_W(RAM_ADDR_W)) u_out_a (
        .clk(clk), .we(ram_a_we), .addr(ram_a_addr),
        .wdata(ram_a_wdata), .rdata(ram_a_rdata)
    );

    t_ran_byte_ram #(.WIDTH(RAM_W), .ADDR_W(RAM_ADDR_W)) u_out_b (
        .clk(clk), .we(ram_b_we), .addr(ram_b_addr),
        .wdata(ram_b_wdata), .rdata(ram_b_rdata)
    );

    // Bias and accumulator are registered before quantization so the output
    // write cannot sample an asynchronous RAM transition or a stale lane.
    assign out_byte = finalize_lane(sum_captured, bias_captured, final_k);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_RUN;
            in_dim_r <= 16'd0;
            out_dim_r <= 16'd0;
            bias_offset_r <= 16'd0;
            output_bank_r <= 1'b0;
            activation_r <= 2'd0;
            cur_page <= 16'd0;
            cur_group <= 16'd0;
            final_k <= 3'd0;
            bias_captured <= 8'd0;
            sum_captured <= {ACC_W{1'b0}};
            overlap_count_r <= 32'd0;
            final_done_pulse <= 1'b0;
            output_written_r <= 1'b0;
            for (integer k = 0; k < GROUP_SIZE; k = k + 1)
                acc_r[k] <= {ACC_W{1'b0}};
        end else begin
            final_done_pulse <= 1'b0;
            output_written_r <= 1'b0;

            if (start) begin
                in_dim_r <= in_dim;
                out_dim_r <= out_dim;
                bias_offset_r <= bias_offset;
                output_bank_r <= output_bank;
                activation_r <= activation;
                cur_page <= 16'd0;
                cur_group <= 16'd0;
                final_k <= 3'd0;
                bias_captured <= 8'd0;
                sum_captured <= {ACC_W{1'b0}};
                state <= S_RUN;
                for (integer k = 0; k < GROUP_SIZE; k = k + 1)
                    acc_r[k] <= {ACC_W{1'b0}};
            end else begin
                if (load_active && compute_active)
                    overlap_count_r <= overlap_count_r + 32'd1;

                if (compute_start) begin
                    // Page 0 of each group starts a fresh accumulation.
                    if (cur_page == 16'd0) begin
                        for (integer k = 0; k < GROUP_SIZE; k = k + 1)
                            acc_r[k] <= {ACC_W{1'b0}};
                    end
                end

                if (mac_done_pulse) begin
                    for (integer k = 0; k < GROUP_SIZE; k = k + 1)
                        acc_r[k] <= acc_r[k] + mac_acc[k*ACC_W +: ACC_W];

                    if (cur_page == page_count - 16'd1) begin
                        final_k <= 3'd0;
                        state <= S_FINAL_BIAS_WAIT;
                    end else begin
                        cur_page <= cur_page + 16'd1;
                    end
                end

                if (state == S_FINAL_BIAS_WAIT) begin
                    // The bias RAM has one registered read cycle.  The address
                    // for the current lane was launched when this state was
                    // entered, so capture on the following edge.
                    state <= S_FINAL_BIAS_CAP;
                end else if (state == S_FINAL_BIAS_CAP) begin
                    bias_captured <= bias_rdata;
                    sum_captured <= acc_r[final_k];
                    state <= S_FINAL_WRITE;
                end else if (state == S_FINAL_WRITE) begin
                    if (final_k == GROUP_SIZE-1) begin
                        state <= S_DONE_PULSE;
                    end else begin
                        final_k <= final_k + 3'd1;
                        state <= S_FINAL_BIAS_WAIT;
                    end
                end else if (state == S_DONE_PULSE) begin
                    final_done_pulse <= 1'b1;
                    output_written_r <= 1'b1;
                    state <= S_RUN;

                    // Advance group/page counters for the next scheduler batch.
                    if (cur_page == page_count - 16'd1) begin
                        cur_page <= 16'd0;
                        cur_group <= cur_group + 16'd1;
                    end else begin
                        cur_page <= cur_page + 16'd1;
                    end
                end
            end
        end
    end

endmodule

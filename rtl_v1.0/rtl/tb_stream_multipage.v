// v0.8 multi-page two-layer streamed network:
//   40 -> 40 -> 16
//
// Layer 1 has two input pages and five output groups.  Its 40 output bytes
// span two X pages for layer 2.  The output RAM read path uses a one-cycle
// registered reader; the bridge advances X page and W page together.

`timescale 1ns/1ps

module tb_stream_multipage;
    localparam integer PAGE_SIZE = 32;
    localparam integer GROUP_SIZE = 8;
    localparam integer IN1 = 40;
    localparam integer H1 = 40;
    localparam integer IN2 = 40;
    localparam integer H2 = 16;
    localparam integer PAGES1 = 2;
    localparam integer GROUPS1 = 5;
    localparam integer BATCHES1 = PAGES1 * GROUPS1;
    localparam integer BYTES_PER_BATCH = PAGE_SIZE + GROUP_SIZE * PAGE_SIZE;
    localparam integer TOTAL_BYTES1 = BATCHES1 * BYTES_PER_BATCH;
    localparam integer PAGES2 = 2;
    localparam integer GROUPS2 = 2;
    localparam integer BATCHES2 = PAGES2 * GROUPS2;
    localparam integer W2_BYTES = BATCHES2 * GROUP_SIZE * PAGE_SIZE;
    localparam integer BIAS_OFFSET = 64;
    localparam integer BIAS1_END = BIAS_OFFSET + GROUPS1 * GROUP_SIZE + 15;
    localparam integer BIAS2_END = BIAS_OFFSET + GROUPS2 * GROUP_SIZE + 15;

    reg clk = 1'b0;
    reg rst_n = 1'b0;

    reg start1 = 1'b0;
    reg start2 = 1'b0;
    reg bridge_start = 1'b0;

    reg [15:0] in1_dim = IN1;
    reg [15:0] out1_dim = H1;
    reg [15:0] in2_dim = IN2;
    reg [15:0] out2_dim = H2;
    reg [15:0] bias_offset1 = BIAS_OFFSET;
    reg [15:0] bias_offset2 = BIAS_OFFSET;
    reg output_bank1 = 1'b0;
    reg output_bank2 = 1'b1;
    reg [1:0] activation1 = 2'd1;
    reg [1:0] activation2 = 2'd1;

    reg signed [31:0] scale1 = 32'sd128;
    reg signed [31:0] scale2 = 32'sd8;
    reg [7:0] shift = 8'd8;
    reg signed [7:0] zero_point = 8'sd0;

    reg data_valid1 = 1'b0;
    reg [7:0] data_in1 = 8'd0;
    wire data_ready1;

    wire data_valid2;
    wire data_ready2;
    wire [7:0] data_in2;

    reg b_we1 = 1'b0;
    reg [11:0] b_addr1 = 12'd0;
    reg [7:0] b_data1 = 8'd0;
    reg b_we2 = 1'b0;
    reg [11:0] b_addr2 = 12'd0;
    reg [7:0] b_data2 = 8'd0;

    reg read_bank1 = 1'b0;
    reg [9:0] read_addr1 = 10'd0;
    wire [7:0] read_data1_raw;
    wire [7:0] read_data1_sync;

    reg read_bank2 = 1'b1;
    reg [9:0] read_addr2 = 10'd0;
    wire [7:0] read_data2;

    wire done1, done2;
    wire [31:0] cycles1, cycles2;
    wire [15:0] groups1, pages1, total1, completed1;
    wire [15:0] groups2, pages2, total2, completed2;
    wire [1:0] load_slot1, compute_slot1, load_slot2, compute_slot2;
    wire [15:0] load_batch1, compute_batch1, load_batch2, compute_batch2;
    wire [31:0] overlap1, overlap2;
    wire output_written1, output_written2;

    wire [9:0] engine1_read_addr;
    wire [9:0] bridge_x_addr;
    wire [9:0] bridge_w_addr;
    wire [7:0] bridge_w_data;
    wire bridge_busy, bridge_done;
    wire [15:0] bridge_bytes;
    wire [15:0] bridge_first_byte;

    wire [15:0] stall1_current, stall1_max, stall2_current, stall2_max;
    wire wd_timeout1, wd_timeout2;

    reg [7:0] stream1_mem [0:TOTAL_BYTES1-1];
    reg [7:0] expected_h1 [0:H1-1];
    reg [7:0] expected_y [0:H2-1];

    integer errors = 0;
    integer byte_idx = 0;
    integer b;
    integer i;
    integer n;
    integer writes1 = 0;
    integer writes2 = 0;
    string mem_dir = "generated/stream_multipage";

    always #5 clk = ~clk;

    always @(posedge clk) begin
        if (output_written1) writes1 = writes1 + 1;
        if (output_written2) writes2 = writes2 + 1;
    end

    t_ran_stream_layer_engine #(
        .GROUP_SIZE(GROUP_SIZE),
        .PAGE_SIZE(PAGE_SIZE),
        .DATA_W(8),
        .ACC_W(24),
        .RAM_W(512),
        .RAM_ADDR_W(10),
        .BIAS_W(4096),
        .B_ADDR_W(12),
        .QUANT_EN(1)
    ) u_layer1 (
        .clk(clk), .rst_n(rst_n), .start(start1),
        .in_dim(in1_dim), .out_dim(out1_dim),
        .bias_offset(bias_offset1), .output_bank(output_bank1),
        .activation(activation1),
        .quant_scale(scale1), .quant_shift(shift),
        .quant_zero_point(zero_point),
        .data_valid(data_valid1), .data_in(data_in1), .data_ready(data_ready1),
        .b_we(b_we1), .b_addr(b_addr1), .b_data(b_data1),
        .read_bank(read_bank1), .read_addr(engine1_read_addr),
        .read_data(read_data1_raw),
        .done(done1), .cycles(cycles1), .groups(groups1), .pages(pages1),
        .total_batches(total1), .completed_batches(completed1),
        .load_slot(load_slot1), .compute_slot(compute_slot1),
        .load_batch(load_batch1), .compute_batch(compute_batch1),
        .overlap_cycles(overlap1), .output_written(output_written1)
    );

    t_ran_sync_byte_reader u_output_reader (
        .clk(clk), .rst_n(rst_n),
        .ram_rdata(read_data1_raw),
        .read_data(read_data1_sync)
    );

    t_ran_sync_byte_rom #(
        .WIDTH(W2_BYTES),
        .ADDR_W(10)
    ) u_w_rom (
        .clk(clk),
        .addr(bridge_w_addr),
        .rdata(bridge_w_data)
    );

    t_ran_valid_ready_watchdog #(
        .TIMEOUT_CYCLES(16384),
        .COUNT_W(16)
    ) u_watchdog1 (
        .clk(clk), .rst_n(rst_n), .clear(start1),
        .valid(data_valid1), .ready(data_ready1),
        .stall_cycles(stall1_current),
        .max_stall_cycles(stall1_max),
        .timeout(wd_timeout1)
    );

    t_ran_valid_ready_watchdog #(
        .TIMEOUT_CYCLES(16384),
        .COUNT_W(16)
    ) u_watchdog2 (
        .clk(clk), .rst_n(rst_n), .clear(start2),
        .valid(data_valid2), .ready(data_ready2),
        .stall_cycles(stall2_current),
        .max_stall_cycles(stall2_max),
        .timeout(wd_timeout2)
    );

    t_ran_stream_layer_engine #(
        .GROUP_SIZE(GROUP_SIZE),
        .PAGE_SIZE(PAGE_SIZE),
        .DATA_W(8),
        .ACC_W(24),
        .RAM_W(512),
        .RAM_ADDR_W(10),
        .BIAS_W(4096),
        .B_ADDR_W(12),
        .QUANT_EN(1)
    ) u_layer2 (
        .clk(clk), .rst_n(rst_n), .start(start2),
        .in_dim(in2_dim), .out_dim(out2_dim),
        .bias_offset(bias_offset2), .output_bank(output_bank2),
        .activation(activation2),
        .quant_scale(scale2), .quant_shift(shift),
        .quant_zero_point(zero_point),
        .data_valid(data_valid2), .data_in(data_in2), .data_ready(data_ready2),
        .b_we(b_we2), .b_addr(b_addr2), .b_data(b_data2),
        .read_bank(read_bank2), .read_addr(read_addr2), .read_data(read_data2),
        .done(done2), .cycles(cycles2), .groups(groups2), .pages(pages2),
        .total_batches(total2), .completed_batches(completed2),
        .load_slot(load_slot2), .compute_slot(compute_slot2),
        .load_batch(load_batch2), .compute_batch(compute_batch2),
        .overlap_cycles(overlap2), .output_written(output_written2)
    );

    t_ran_output_to_x_bridge #(
        .VALID_X(H1),
        .PAGE_SIZE(PAGE_SIZE),
        .PAGE_COUNT(PAGES2),
        .W_BYTES(GROUP_SIZE * PAGE_SIZE),
        .BATCH_COUNT(BATCHES2),
        .ADDR_W(10),
        .COUNT_W(16)
    ) u_x_bridge (
        .clk(clk), .rst_n(rst_n), .start(bridge_start),
        .src_read_addr(bridge_x_addr), .src_read_data(read_data1_sync),
        .w_read_addr(bridge_w_addr), .w_read_data(bridge_w_data),
        .dst_valid(data_valid2), .dst_ready(data_ready2),
        .dst_data(data_in2),
        .busy(bridge_busy), .done(bridge_done), .bytes_sent(bridge_bytes),
        .first_byte_cycles(bridge_first_byte)
    );

    assign engine1_read_addr = bridge_busy ? bridge_x_addr : read_addr1;

    initial begin
        if ($value$plusargs("MEM_DIR=%s", mem_dir)) begin
        end

        $readmemh({mem_dir, "/stream1.hex"}, stream1_mem, 0, TOTAL_BYTES1-1);
        $readmemh({mem_dir, "/w2.hex"}, u_w_rom.mem, 0, W2_BYTES-1);
        $readmemh({mem_dir, "/expected_h1.hex"}, expected_h1, 0, H1-1);
        $readmemh({mem_dir, "/expected.hex"}, expected_y, 0, H2-1);
        $readmemh({mem_dir, "/bias1.hex"}, u_layer1.u_bias_ram.mem,
                  BIAS_OFFSET, BIAS1_END);
        $readmemh({mem_dir, "/bias2.hex"}, u_layer2.u_bias_ram.mem,
                  BIAS_OFFSET, BIAS2_END);

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        start1 = 1'b1;
        @(posedge clk);
        start1 = 1'b0;

        for (b = 0; b < BATCHES1; b = b + 1) begin
            wait (u_layer1.load_start == 1'b1);
            @(posedge clk);

            for (i = 0; i < BYTES_PER_BATCH; i = i + 1) begin
                if ((byte_idx % 17) == 0)
                    repeat (2) @(posedge clk);

                while (!data_ready1)
                    @(posedge clk);

                data_valid1 = 1'b1;
                data_in1 = stream1_mem[byte_idx];
                @(posedge clk);
                data_valid1 = 1'b0;
                byte_idx = byte_idx + 1;
            end
        end

        wait (done1 == 1'b1);
        repeat (4) @(posedge clk);

        for (n = 0; n < H1; n = n + 1) begin
            read_bank1 = 1'b0;
            read_addr1 = n[9:0];
            @(posedge clk);
            #1;
            if (read_data1_sync !== expected_h1[n]) begin
                $display("FAIL H1 addr=%0d got=%02x exp=%02x",
                    n, read_data1_sync, expected_h1[n]);
                errors = errors + 1;
            end
        end

        $display("MULTIPAGE L1 cycles=%0d batches=%0d overlap=%0d writes=%0d",
            cycles1, completed1, overlap1, writes1);

        start2 = 1'b1;
        bridge_start = 1'b1;
        @(posedge clk);
        start2 = 1'b0;
        bridge_start = 1'b0;

        wait (done2 == 1'b1);
        repeat (4) @(posedge clk);

        if (bridge_bytes != BATCHES2 * BYTES_PER_BATCH) begin
            $display("FAIL bridge bytes=%0d exp=%0d",
                bridge_bytes, BATCHES2 * BYTES_PER_BATCH);
            errors = errors + 1;
        end
        if (writes2 != GROUPS2) begin
            $display("FAIL L2 output writes=%0d exp=%0d", writes2, GROUPS2);
            errors = errors + 1;
        end
        if (completed2 != BATCHES2) begin
            $display("FAIL L2 completed batches=%0d", completed2);
            errors = errors + 1;
        end
        if (bridge_first_byte != 16'd1) begin
            $display("FAIL bridge first byte latency=%0d exp=1",
                bridge_first_byte);
            errors = errors + 1;
        end
        if (wd_timeout1 || wd_timeout2) begin
            $display("FAIL watchdog timeout L1=%0b L2=%0b",
                wd_timeout1, wd_timeout2);
            errors = errors + 1;
        end

        $display("BACKPRESSURE max_stall L1=%0d L2=%0d first_byte=%0d",
            stall1_max, stall2_max, bridge_first_byte);

        for (n = 0; n < H2; n = n + 1) begin
            read_bank2 = 1'b1;
            read_addr2 = n[9:0];
            #1;
            if (read_data2 !== expected_y[n]) begin
                $display("FAIL Y addr=%0d got=%02x exp=%02x",
                    n, read_data2, expected_y[n]);
                errors = errors + 1;
            end
        end

        $display("MULTIPAGE L2 cycles=%0d batches=%0d overlap=%0d writes=%0d bridge_bytes=%0d",
            cycles2, completed2, overlap2, writes2, bridge_bytes);

        if (errors == 0)
            $display("RESULT STREAM_MULTIPAGE_PASS");
        else
            $display("RESULT STREAM_MULTIPAGE_FAIL errors=%0d", errors);

        $finish(errors == 0 ? 0 : 1);
    end

    initial begin
        #3000000;
        $display("FAIL timeout");
        $finish(1);
    end
endmodule

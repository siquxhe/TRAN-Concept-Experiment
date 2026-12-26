// v0.6 streamed full-layer regression: 40->16, two pages and two groups.

`timescale 1ns/1ps

module tb_stream_layer;
    localparam integer IN_DIM = 40;
    localparam integer OUT_DIM = 16;
    localparam integer PAGE_SIZE = 32;
    localparam integer GROUP_SIZE = 8;
    localparam integer PAGES = 2;
    localparam integer GROUPS = 2;
    localparam integer BATCHES = PAGES * GROUPS;
    localparam integer BYTES_PER_BATCH = PAGE_SIZE + GROUP_SIZE * PAGE_SIZE;
    localparam integer TOTAL_BYTES = BATCHES * BYTES_PER_BATCH;
    localparam integer BIAS_OFFSET = 64;

    reg clk = 1'b0;
    reg rst_n = 1'b0;
    reg start = 1'b0;

    reg [15:0] in_dim = IN_DIM;
    reg [15:0] out_dim = OUT_DIM;
    reg [15:0] bias_offset = BIAS_OFFSET;
    reg output_bank = 1'b0;
    reg [1:0] activation = 2'd1;

    reg signed [31:0] quant_scale = 32'sd128;
    reg [7:0] quant_shift = 8'd8;
    reg signed [7:0] quant_zero_point = 8'sd0;

    reg data_valid = 1'b0;
    reg [7:0] data_in = 8'd0;
    wire data_ready;

    reg b_we = 1'b0;
    reg [11:0] b_addr = 12'd0;
    reg [7:0] b_data = 8'd0;

    reg read_bank = 1'b0;
    reg [9:0] read_addr = 10'd0;
    wire [7:0] read_data;

    wire done;
    wire [31:0] cycles;
    wire [15:0] groups;
    wire [15:0] pages;
    wire [15:0] total_batches;
    wire [15:0] completed_batches;
    wire [1:0] load_slot;
    wire [1:0] compute_slot;
    wire [15:0] load_batch;
    wire [15:0] compute_batch;
    wire [31:0] overlap_cycles;
    wire output_written;

    reg [7:0] stream_mem [0:TOTAL_BYTES-1];
    reg [7:0] expected_mem [0:OUT_DIM-1];
    integer errors = 0;
    integer byte_idx = 0;
    integer b;
    integer i;
    integer n;
    integer write_count = 0;
    string mem_dir = "generated/stream_layer";

    t_ran_stream_layer_engine #(
        .GROUP_SIZE(GROUP_SIZE),
        .PAGE_SIZE(PAGE_SIZE),
        .DATA_W(8),
        .ACC_W(24),
        .ARCH(1),
        .SATURATE(1),
        .RAM_W(512),
        .RAM_ADDR_W(10),
        .BIAS_W(4096),
        .B_ADDR_W(12),
        .QUANT_EN(1),
        .SCALE_W(32),
        .SHIFT_W(8),
        .ZP_W(8)
    ) dut (
        .clk(clk), .rst_n(rst_n), .start(start),
        .in_dim(in_dim), .out_dim(out_dim), .bias_offset(bias_offset),
        .output_bank(output_bank), .activation(activation),
        .quant_scale(quant_scale), .quant_shift(quant_shift),
        .quant_zero_point(quant_zero_point),
        .data_valid(data_valid), .data_in(data_in), .data_ready(data_ready),
        .b_we(b_we), .b_addr(b_addr), .b_data(b_data),
        .read_bank(read_bank), .read_addr(read_addr), .read_data(read_data),
        .done(done), .cycles(cycles), .groups(groups), .pages(pages),
        .total_batches(total_batches), .completed_batches(completed_batches),
        .load_slot(load_slot), .compute_slot(compute_slot),
        .load_batch(load_batch), .compute_batch(compute_batch),
        .overlap_cycles(overlap_cycles), .output_written(output_written)
    );

    always #5 clk = ~clk;

    always @(posedge clk) begin
        if (output_written)
            write_count = write_count + 1;
    end

    initial begin
        if ($value$plusargs("MEM_DIR=%s", mem_dir)) begin
            // Relative path avoids Windows backslash escaping.
        end

        $readmemh({mem_dir, "/stream.hex"}, stream_mem, 0, TOTAL_BYTES-1);
        $readmemh({mem_dir, "/expected.hex"}, expected_mem, 0, OUT_DIM-1);
        $readmemh({mem_dir, "/bias.hex"}, dut.u_bias_ram.mem,
                  BIAS_OFFSET, BIAS_OFFSET + 31);

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        start = 1'b1;
        @(posedge clk);
        start = 1'b0;

        for (b = 0; b < BATCHES; b = b + 1) begin
            wait (dut.load_start == 1'b1);
            @(posedge clk);

            for (i = 0; i < BYTES_PER_BATCH; i = i + 1) begin
                if ((byte_idx % 13) == 0)
                    repeat (2) @(posedge clk);

                while (!data_ready)
                    @(posedge clk);

                data_valid = 1'b1;
                data_in = stream_mem[byte_idx];
                @(posedge clk);
                data_valid = 1'b0;
                byte_idx = byte_idx + 1;
            end
        end

        wait (done == 1'b1);
        repeat (4) @(posedge clk);

        $display("STREAM_LAYER cycles=%0d groups=%0d pages=%0d batches=%0d completed=%0d overlap=%0d writes=%0d",
            cycles, groups, pages, total_batches, completed_batches,
            overlap_cycles, write_count);

        for (n = 0; n < OUT_DIM; n = n + 1) begin
            read_bank = 1'b0;
            read_addr = n[9:0];
            #1;
            if (read_data !== expected_mem[n]) begin
                $display("FAIL addr=%0d got=%02x exp=%02x",
                    n, read_data, expected_mem[n]);
                errors = errors + 1;
            end
        end

        if (write_count != GROUPS) begin
            $display("FAIL output group writes=%0d exp=%0d", write_count, GROUPS);
            errors = errors + 1;
        end
        if (completed_batches != BATCHES) begin
            $display("FAIL completed batches=%0d", completed_batches);
            errors = errors + 1;
        end
        if (overlap_cycles < (BATCHES - 1) * (PAGE_SIZE - 2)) begin
            $display("FAIL overlap too small=%0d", overlap_cycles);
            errors = errors + 1;
        end

        if (errors == 0)
            $display("RESULT STREAM_LAYER_PASS");
        else
            $display("RESULT STREAM_LAYER_FAIL errors=%0d", errors);
        $finish(errors == 0 ? 0 : 1);
    end

    initial begin
        #500000;
        $display("FAIL timeout");
        $finish(1);
    end
endmodule

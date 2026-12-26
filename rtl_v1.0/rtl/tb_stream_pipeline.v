// Self-checking streaming double-buffer page engine test.
//
// The source applies deterministic small stalls to exercise valid/ready
// backpressure.  Three 8x32 pages are streamed; each output lane is compared
// with the Python-generated signed 24-bit expectation.

`timescale 1ns/1ps

module tb_stream_pipeline;
    localparam integer BATCHES = 3;
    localparam integer IN_DIM = 32;
    localparam integer OUT_DIM = 8;
    localparam integer ACC_W = 24;
    localparam integer BYTES_PER_BATCH = IN_DIM + OUT_DIM * IN_DIM;
    localparam integer TOTAL_BYTES = BATCHES * BYTES_PER_BATCH;

    reg clk = 1'b0;
    reg rst_n = 1'b0;
    reg start = 1'b0;
    reg [15:0] batch_count = BATCHES;

    reg data_valid = 1'b0;
    reg [7:0] data_in = 8'd0;
    wire data_ready;

    wire [1:0] load_slot;
    wire [1:0] compute_slot;
    wire [15:0] load_batch;
    wire [15:0] compute_batch;
    wire [15:0] completed_batches;
    wire batch_done;
    wire done;
    wire [31:0] cycles;
    wire [31:0] overlap_cycles;
    wire out_valid;
    wire [15:0] out_batch;
    wire [OUT_DIM*ACC_W-1:0] out_data;
    wire mac_start;
    wire mac_done;

    reg [7:0] stream_mem [0:TOTAL_BYTES-1];
    reg [ACC_W-1:0] expected_mem [0:BATCHES*OUT_DIM-1];

    integer errors = 0;
    integer byte_idx = 0;
    integer b;
    integer i;
    integer k;
    integer expected_idx;
    integer received_batches = 0;
    string mem_dir = "generated/stream";

    t_ran_stream_page_engine #(
        .IN_DIM(IN_DIM),
        .OUT_DIM(OUT_DIM),
        .DATA_W(8),
        .ACC_W(ACC_W),
        .ARCH(1),
        .SATURATE(1)
    ) dut (
        .clk(clk), .rst_n(rst_n), .start(start), .batch_count(batch_count),
        .data_valid(data_valid), .data_in(data_in), .data_ready(data_ready),
        .load_slot(load_slot), .compute_slot(compute_slot),
        .load_batch(load_batch), .compute_batch(compute_batch),
        .completed_batches(completed_batches),
        .batch_done(batch_done), .done(done), .cycles(cycles),
        .overlap_cycles(overlap_cycles),
        .out_valid(out_valid), .out_batch(out_batch), .out_data(out_data),
        .mac_start(mac_start), .mac_done(mac_done)
    );

    always #5 clk = ~clk;

    always @(posedge clk) begin
        if (out_valid) begin
            received_batches = received_batches + 1;
            for (k = 0; k < OUT_DIM; k = k + 1) begin
                expected_idx = out_batch * OUT_DIM + k;
                if (out_data[k*ACC_W +: ACC_W] !== expected_mem[expected_idx]) begin
                    $display("FAIL batch=%0d lane=%0d got=%06x exp=%06x",
                        out_batch, k,
                        out_data[k*ACC_W +: ACC_W],
                        expected_mem[expected_idx]);
                    errors = errors + 1;
                end
            end
        end
    end

    initial begin
        if ($value$plusargs("MEM_DIR=%s", mem_dir)) begin
            // Relative path avoids Windows backslash escaping in plusargs.
        end

        $readmemh({mem_dir, "/stream.hex"}, stream_mem, 0, TOTAL_BYTES-1);
        $readmemh({mem_dir, "/expected.hex"}, expected_mem,
                  0, BATCHES*OUT_DIM-1);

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
                // Deterministic source stalls; the loader must remain ready
                // only while it is actively accepting the current batch.
                if ((byte_idx % 11) == 0) begin
                    repeat (3) @(posedge clk);
                end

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
        repeat (3) @(posedge clk);

        $display("STREAM cycles=%0d completed=%0d received=%0d overlap=%0d",
            cycles, completed_batches, received_batches, overlap_cycles);

        if (received_batches != BATCHES) begin
            $display("FAIL received batches=%0d", received_batches);
            errors = errors + 1;
        end
        if (completed_batches != BATCHES) begin
            $display("FAIL completed batches=%0d", completed_batches);
            errors = errors + 1;
        end
        if (overlap_cycles < 2 * (IN_DIM - 2)) begin
            $display("FAIL expected MAC/load overlap, got %0d", overlap_cycles);
            errors = errors + 1;
        end
        // The source stalls three cycles every 11 bytes; the upper margin also
        // covers registered load/compute done pulses and FSM transitions.
        if (cycles < BATCHES * BYTES_PER_BATCH ||
            cycles > BATCHES * BYTES_PER_BATCH +
                     3 * ((TOTAL_BYTES + 10) / 11) + 128) begin
            $display("FAIL unexpected stream schedule length=%0d", cycles);
            errors = errors + 1;
        end

        if (errors == 0)
            $display("RESULT STREAM_PIPELINE_PASS");
        else
            $display("RESULT STREAM_PIPELINE_FAIL errors=%0d", errors);
        $finish(errors == 0 ? 0 : 1);
    end

    initial begin
        #200000;
        $display("FAIL stream timeout");
        $finish(1);
    end
endmodule

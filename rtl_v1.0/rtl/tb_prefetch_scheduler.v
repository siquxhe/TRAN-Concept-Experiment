// Self-checking double-buffer scheduler test.
// Load latency is 256 cycles and MAC compute latency is 32 cycles.

`timescale 1ns/1ps

module tb_prefetch_scheduler;
    localparam integer LOAD_LATENCY = 256;
    localparam integer COMPUTE_LATENCY = 32;
    localparam integer BATCH_COUNT = 3;

    reg clk = 1'b0;
    reg rst_n = 1'b0;
    reg start = 1'b0;
    reg [15:0] batch_count = BATCH_COUNT;
    wire load_done;
    wire compute_done;

    wire load_start;
    wire compute_start;
    wire batch_done;
    wire done;
    wire [31:0] cycles;
    wire [1:0] load_slot;
    wire [1:0] compute_slot;
    wire [15:0] load_batch;
    wire [15:0] compute_batch;
    wire [15:0] completed_batches;
    wire prefetch_ready;
    wire load_active;
    wire compute_active;

    reg [15:0] load_timer = 16'd0;
    reg [15:0] compute_timer = 16'd0;
    reg load_running = 1'b0;
    reg compute_running = 1'b0;
    reg load_done_r = 1'b0;
    reg compute_done_r = 1'b0;

    integer i;
    integer errors = 0;
    integer compute_count = 0;
    integer overlap_count = 0;
    reg [1:0] expected_slots [0:BATCH_COUNT-1];
    reg [15:0] expected_batches [0:BATCH_COUNT-1];

    t_ran_prefetch_scheduler #(.BATCH_W(16)) dut (
        .clk(clk), .rst_n(rst_n), .start(start), .batch_count(batch_count),
        .load_done(load_done), .compute_done(compute_done),
        .load_start(load_start), .compute_start(compute_start),
        .batch_done(batch_done), .done(done), .cycles(cycles),
        .load_slot(load_slot), .compute_slot(compute_slot),
        .load_batch(load_batch), .compute_batch(compute_batch),
        .completed_batches(completed_batches),
        .prefetch_ready(prefetch_ready),
        .load_active(load_active), .compute_active(compute_active)
    );

    always #5 clk = ~clk;
    assign load_done = load_done_r;
    assign compute_done = compute_done_r;

    always @(posedge clk) begin
        if (!rst_n) begin
            load_timer <= 16'd0;
            load_running <= 1'b0;
            load_done_r <= 1'b0;
        end else begin
            load_done_r <= 1'b0;
            if (load_start) begin
                load_running <= 1'b1;
                load_timer <= 16'd0;
            end else if (load_running) begin
                if (load_timer == LOAD_LATENCY-1) begin
                    load_running <= 1'b0;
                    load_done_r <= 1'b1;
                end else begin
                    load_timer <= load_timer + 16'd1;
                end
            end
        end
    end

    always @(posedge clk) begin
        if (!rst_n) begin
            compute_timer <= 16'd0;
            compute_running <= 1'b0;
            compute_done_r <= 1'b0;
        end else begin
            compute_done_r <= 1'b0;
            if (compute_start) begin
                compute_running <= 1'b1;
                compute_timer <= 16'd0;
            end else if (compute_running) begin
                if (compute_timer == COMPUTE_LATENCY-1) begin
                    compute_running <= 1'b0;
                    compute_done_r <= 1'b1;
                end else begin
                    compute_timer <= compute_timer + 16'd1;
                end
            end
        end
    end

    reg compute_start_d = 1'b0;
    reg [1:0] compute_slot_d = 2'd0;
    reg [15:0] compute_batch_d = 16'd0;

    always @(posedge clk) begin
        compute_start_d <= compute_start;
        compute_slot_d <= compute_slot;
        compute_batch_d <= compute_batch;

        if (load_active && compute_active)
            overlap_count = overlap_count + 1;

        if (compute_start_d) begin
            if (compute_count < BATCH_COUNT) begin
                if (compute_slot_d !== expected_slots[compute_count]) begin
                    $display("FAIL compute slot count=%0d got=%0d exp=%0d",
                        compute_count, compute_slot_d, expected_slots[compute_count]);
                    errors = errors + 1;
                end
                if (compute_batch_d !== expected_batches[compute_count]) begin
                    $display("FAIL compute batch count=%0d got=%0d exp=%0d",
                        compute_count, compute_batch_d, expected_batches[compute_count]);
                    errors = errors + 1;
                end
            end
            compute_count = compute_count + 1;
        end
    end

    initial begin
        expected_slots[0] = 2'd0;
        expected_slots[1] = 2'd1;
        expected_slots[2] = 2'd0;
        expected_batches[0] = 16'd0;
        expected_batches[1] = 16'd1;
        expected_batches[2] = 16'd2;

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);
        start = 1'b1;
        @(posedge clk);
        start = 1'b0;

        wait(done == 1'b1);
        repeat (2) @(posedge clk);

        $display("PREFETCH cycles=%0d completed=%0d compute_starts=%0d overlap_cycles=%0d",
            cycles, completed_batches, compute_count, overlap_count);

        if (completed_batches !== BATCH_COUNT) begin
            $display("FAIL completed batches=%0d", completed_batches);
            errors = errors + 1;
        end
        if (compute_count !== BATCH_COUNT) begin
            $display("FAIL compute starts=%0d", compute_count);
            errors = errors + 1;
        end
        if (overlap_count < COMPUTE_LATENCY) begin
            $display("FAIL no meaningful load/compute overlap: %0d", overlap_count);
            errors = errors + 1;
        end
        // N*load plus the final compute tail.  The small upper margin covers
        // the registered done pulse and FSM state-transition handshakes in
        // this testbench; it is not a synthesized timing estimate.
        if (cycles < BATCH_COUNT*LOAD_LATENCY ||
            cycles > BATCH_COUNT*LOAD_LATENCY + COMPUTE_LATENCY + 16) begin
            $display("FAIL unexpected schedule length=%0d", cycles);
            errors = errors + 1;
        end

        if (errors == 0)
            $display("RESULT PREFETCH_SCHEDULER_PASS");
        else
            $display("RESULT PREFETCH_SCHEDULER_FAIL errors=%0d", errors);
        $finish(errors == 0 ? 0 : 1);
    end

    initial begin
        #50000;
        $display("FAIL timeout");
        $finish(1);
    end
endmodule

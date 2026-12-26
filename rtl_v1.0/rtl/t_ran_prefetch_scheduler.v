// T-RAN double-buffer prefetch scheduler v0.4.
//
// This is a slot-ownership/control FSM for two input+weight page buffers.
// It does not contain the byte RAMs or MAC datapath; those are driven by the
// existing address generator/layer engine.  The scheduler proves the overlap
// rule: while batch B computes, the other buffer may load B+1.  If weight
// loading is longer than MAC, the next compute waits for load completion,
// but the current MAC latency is hidden.
//
// Timeline for load=256, compute=32, N batches:
//   first load 256 + N*256? Actual final compute tail gives
//   256 + (N-1)*256 + 32 = N*256 + 32.

`timescale 1ns/1ps

module t_ran_prefetch_scheduler #(
    parameter integer BATCH_W = 16
) (
    input  wire                       clk,
    input  wire                       rst_n,
    input  wire                       start,
    input  wire [BATCH_W-1:0]         batch_count,

    input  wire                       load_done,
    input  wire                       compute_done,

    output reg                        load_start,
    output reg                        compute_start,
    output reg                        batch_done,
    output reg                        done,
    output reg  [31:0]                cycles,

    output reg  [1:0]                 load_slot,
    output reg  [1:0]                 compute_slot,
    output reg  [BATCH_W-1:0]         load_batch,
    output reg  [BATCH_W-1:0]         compute_batch,
    output reg  [BATCH_W-1:0]         completed_batches,
    output reg                        prefetch_ready,
    output wire                       load_active,
    output wire                       compute_active
);

    localparam [2:0] S_IDLE    = 3'd0;
    localparam [2:0] S_LOAD    = 3'd1;
    localparam [2:0] S_COMPUTE = 3'd2;
    localparam [2:0] S_WAIT    = 3'd3;
    localparam [2:0] S_DONE    = 3'd4;

    reg [2:0] state;
    reg [BATCH_W-1:0] current_batch;
    reg [BATCH_W-1:0] next_batch;
    reg [1:0] current_slot;
    reg [1:0] next_slot;
    reg load_busy;
    reg compute_busy;

    assign load_active = load_busy;
    assign compute_active = compute_busy;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            load_start <= 1'b0;
            compute_start <= 1'b0;
            batch_done <= 1'b0;
            done <= 1'b0;
            cycles <= 32'd0;
            load_slot <= 2'd0;
            compute_slot <= 2'd0;
            load_batch <= {BATCH_W{1'b0}};
            compute_batch <= {BATCH_W{1'b0}};
            completed_batches <= {BATCH_W{1'b0}};
            prefetch_ready <= 1'b0;
            current_batch <= {BATCH_W{1'b0}};
            next_batch <= {BATCH_W{1'b0}};
            current_slot <= 2'd0;
            next_slot <= 2'd0;
            load_busy <= 1'b0;
            compute_busy <= 1'b0;
        end else begin
            load_start <= 1'b0;
            compute_start <= 1'b0;
            batch_done <= 1'b0;

            if (state != S_IDLE && state != S_DONE)
                cycles <= cycles + 32'd1;

            case (state)
                S_IDLE: begin
                    done <= 1'b0;
                    if (start && batch_count != 0) begin
                        current_batch <= {BATCH_W{1'b0}};
                        current_slot <= 2'd0;
                        next_batch <= {BATCH_W{1'b0}} + 1'b1;
                        next_slot <= 2'd1;
                        load_batch <= {BATCH_W{1'b0}};
                        load_slot <= 2'd0;
                        load_busy <= 1'b1;
                        prefetch_ready <= 1'b0;
                        load_start <= 1'b1;
                        state <= S_LOAD;
                    end
                end

                S_LOAD: begin
                    if (load_done) begin
                        load_busy <= 1'b0;
                        compute_batch <= load_batch;
                        compute_slot <= load_slot;
                        compute_busy <= 1'b1;
                        compute_start <= 1'b1;

                        if (load_batch + 1'b1 < batch_count) begin
                            // Prefetch B+1 into the other buffer while B
                            // computes.
                            next_batch <= load_batch + 1'b1;
                            next_slot <= load_slot ^ 2'd1;
                            load_batch <= load_batch + 1'b1;
                            load_slot <= load_slot ^ 2'd1;
                            load_busy <= 1'b1;
                            prefetch_ready <= 1'b0;
                            load_start <= 1'b1;
                            state <= S_COMPUTE;
                        end else begin
                            prefetch_ready <= 1'b0;
                            state <= S_COMPUTE;
                        end
                    end
                end

                S_COMPUTE: begin
                    if (load_done) begin
                        load_busy <= 1'b0;
                        prefetch_ready <= 1'b1;
                    end

                    if (compute_done) begin
                        compute_busy <= 1'b0;
                        batch_done <= 1'b1;
                        completed_batches <= completed_batches + 1'b1;

                        if (compute_batch + 1'b1 >= batch_count) begin
                            state <= S_DONE;
                        end else if (prefetch_ready || load_done) begin
                            // B+1 is ready.  Start it and, if B+2 exists,
                            // prefetch it into the just-released slot.
                            compute_batch <= next_batch;
                            compute_slot <= next_slot;
                            current_slot <= next_slot;
                            compute_busy <= 1'b1;
                            compute_start <= 1'b1;
                            prefetch_ready <= 1'b0;

                            if (next_batch + 1'b1 < batch_count) begin
                                load_batch <= next_batch + 1'b1;
                                load_slot <= current_slot;
                                next_batch <= next_batch + 1'b1;
                                next_slot <= current_slot;
                                load_busy <= 1'b1;
                                load_start <= 1'b1;
                                state <= S_COMPUTE;
                            end else begin
                                state <= S_COMPUTE;
                            end
                        end else begin
                            // B+1 is still loading.  The compute slot is free
                            // but the next compute cannot start until load
                            // completion.
                            state <= S_WAIT;
                        end
                    end
                end

                S_WAIT: begin
                    if (load_done) begin
                        load_busy <= 1'b0;
                        compute_batch <= next_batch;
                        compute_slot <= next_slot;
                        current_slot <= next_slot;
                        prefetch_ready <= 1'b0;
                        compute_busy <= 1'b1;
                        compute_start <= 1'b1;

                        if (next_batch + 1'b1 < batch_count) begin
                            load_batch <= next_batch + 1'b1;
                            load_slot <= current_slot;
                            next_batch <= next_batch + 1'b1;
                            next_slot <= current_slot;
                            load_busy <= 1'b1;
                            load_start <= 1'b1;
                            state <= S_COMPUTE;
                        end else begin
                            state <= S_COMPUTE;
                        end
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

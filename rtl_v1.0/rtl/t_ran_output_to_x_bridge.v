// T-RAN v0.9 multi-page layer-to-layer X feeder.
//
// The previous layer's output RAM is read as the next layer's X pages.  For
// each input page, valid X lanes are followed by zero padding to PAGE_SIZE;
// the W page is read from a synchronous weight ROM.  Batch order is
// (output group, input page), matching t_ran_stream_layer_engine.
//
// X and W both use a one-cycle registered read path.  The FSM therefore waits
// READ_LATENCY cycles after every address change before presenting valid data
// to the downstream byte loader.  READ_LATENCY is fixed to one for the current
// registered RAM/ROM models.

`timescale 1ns/1ps

module t_ran_output_to_x_bridge #(
    parameter integer VALID_X     = 16,
    parameter integer PAGE_SIZE    = 32,
    parameter integer PAGE_COUNT   = 1,
    parameter integer W_BYTES     = 256,
    parameter integer BATCH_COUNT = 2,
    parameter integer ADDR_W      = 10,
    parameter integer COUNT_W    = 16,
    parameter integer READ_LATENCY = 1
) (
    input  wire                       clk,
    input  wire                       rst_n,
    input  wire                       start,

    output wire [ADDR_W-1:0]          src_read_addr,
    input  wire [7:0]                 src_read_data,

    output wire [ADDR_W-1:0]          w_read_addr,
    input  wire [7:0]                 w_read_data,

    output wire                       dst_valid,
    input  wire                       dst_ready,
    output wire [7:0]                 dst_data,

    output wire                       busy,
    output wire                       done,
    output wire [COUNT_W-1:0]         bytes_sent,
    output wire [COUNT_W-1:0]         first_byte_cycles
);

    localparam [2:0] S_IDLE    = 3'd0;
    localparam [2:0] S_X_WAIT  = 3'd1;
    localparam [2:0] S_X_SEND  = 3'd2;
    localparam [2:0] S_W_WAIT  = 3'd3;
    localparam [2:0] S_W_SEND  = 3'd4;

    reg [2:0] state;
    reg [COUNT_W-1:0] x_idx;
    reg [COUNT_W-1:0] x_page;
    reg [COUNT_W-1:0] w_idx;
    reg [COUNT_W-1:0] batch_idx;
    reg [COUNT_W-1:0] sent_count;
    reg [COUNT_W-1:0] wait_count;
    reg [COUNT_W-1:0] first_byte_count;
    reg first_valid_seen;
    reg done_r;

    wire [COUNT_W-1:0] x_global =
        x_page * PAGE_SIZE + x_idx;
    wire x_last = (x_idx == PAGE_SIZE-1);
    wire x_valid = (x_global < VALID_X);
    // W_BYTES is the per-batch page size.  The total ROM address may be wider
    // than $clog2(W_BYTES) when several groups/pages are streamed, so use the
    // page-local low bits rather than the full ROM address width.
    wire w_last = (w_idx[$clog2(W_BYTES)-1:0] == W_BYTES-1);
    wire last_batch = (batch_idx == BATCH_COUNT-1);
    wire [COUNT_W-1:0] w_idx_next = w_idx + 16'd1;
    wire [COUNT_W-1:0] x_page_next =
        (x_page == PAGE_COUNT-1) ? {COUNT_W{1'b0}} : x_page + 16'd1;

    assign src_read_addr = x_global[ADDR_W-1:0];
    assign w_read_addr = w_idx[ADDR_W-1:0];

    assign dst_valid = (state == S_X_SEND) || (state == S_W_SEND);
    assign dst_data =
        (state == S_X_SEND)
            ? (x_valid ? src_read_data : 8'd0)
            : w_read_data;

    assign busy = (state != S_IDLE);
    assign done = done_r;
    assign bytes_sent = sent_count;
    assign first_byte_cycles = first_byte_count;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            x_idx <= {COUNT_W{1'b0}};
            x_page <= {COUNT_W{1'b0}};
            w_idx <= {COUNT_W{1'b0}};
            batch_idx <= {COUNT_W{1'b0}};
            sent_count <= {COUNT_W{1'b0}};
            wait_count <= {COUNT_W{1'b0}};
            first_byte_count <= {COUNT_W{1'b0}};
            first_valid_seen <= 1'b0;
            done_r <= 1'b0;
        end else begin
            done_r <= 1'b0;

            if (start && state == S_IDLE) begin
                x_idx <= {COUNT_W{1'b0}};
                x_page <= {COUNT_W{1'b0}};
                w_idx <= {COUNT_W{1'b0}};
                batch_idx <= {COUNT_W{1'b0}};
                sent_count <= {COUNT_W{1'b0}};
                wait_count <= {COUNT_W{1'b0}};
                first_byte_count <= {COUNT_W{1'b0}};
                first_valid_seen <= 1'b0;
                state <= S_X_WAIT;
            end else begin
                if (!first_valid_seen) begin
                    if (dst_valid)
                        first_valid_seen <= 1'b1;
                    else
                        first_byte_count <= first_byte_count + 16'd1;
                end

                case (state)
                    S_X_WAIT: begin
                        if (wait_count == READ_LATENCY-1) begin
                            wait_count <= {COUNT_W{1'b0}};
                            state <= S_X_SEND;
                        end else begin
                            wait_count <= wait_count + 16'd1;
                        end
                    end

                    S_X_SEND: begin
                        if (dst_ready) begin
                            sent_count <= sent_count + 16'd1;
                            if (x_last) begin
                                wait_count <= {COUNT_W{1'b0}};
                                state <= S_W_WAIT;
                            end else begin
                                x_idx <= x_idx + 16'd1;
                                wait_count <= {COUNT_W{1'b0}};
                                state <= S_X_WAIT;
                            end
                        end
                    end

                    S_W_WAIT: begin
                        if (wait_count == READ_LATENCY-1) begin
                            wait_count <= {COUNT_W{1'b0}};
                            state <= S_W_SEND;
                        end else begin
                            wait_count <= wait_count + 16'd1;
                        end
                    end

                    S_W_SEND: begin
                        if (dst_ready) begin
                            sent_count <= sent_count + 16'd1;
                            // Always advance the total ROM index.  The lower
                            // address bits wrap to the next W page; keeping
                            // the total index also prevents the final byte of
                            // one batch from being replayed for the next batch.
                            w_idx <= w_idx_next;

                            if (w_last) begin
                                if (last_batch) begin
                                    done_r <= 1'b1;
                                    state <= S_IDLE;
                                end else begin
                                    batch_idx <= batch_idx + 16'd1;
                                    x_idx <= {COUNT_W{1'b0}};
                                    x_page <= x_page_next;
                                    wait_count <= {COUNT_W{1'b0}};
                                    state <= S_X_WAIT;
                                end
                            end else begin
                                wait_count <= {COUNT_W{1'b0}};
                                state <= S_W_WAIT;
                            end
                        end
                    end

                    default: begin
                        state <= S_IDLE;
                    end
                endcase
            end
        end
    end

endmodule

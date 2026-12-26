// T-RAN v0.5 streaming double-buffer page engine.
//
// This is a batch-level integration experiment, not a full multi-page layer:
// each batch is one 8-output x 32-input S8 MAC page.  Two X/W slot memories
// allow the loader to fill batch B+1 while the MAC core computes batch B.
//
// The external byte source uses valid/ready backpressure.  The scheduler owns
// slot ownership and load/compute overlap; the page engine owns byte writing,
// X/W packing, MAC execution and result capture.

`timescale 1ns/1ps

module t_ran_stream_page_engine #(
    parameter integer IN_DIM    = 32,
    parameter integer OUT_DIM   = 8,
    parameter integer DATA_W    = 8,
    parameter integer ACC_W     = 24,
    parameter integer ARCH      = 1,
    parameter integer SATURATE  = 1
) (
    input  wire                         clk,
    input  wire                         rst_n,
    input  wire                         start,
    input  wire [15:0]                  batch_count,

    // Byte-stream loader interface.  The source may stall by withholding
    // data_valid; data_ready is low outside an active load.
    input  wire                         data_valid,
    input  wire [DATA_W-1:0]            data_in,
    output wire                         data_ready,

    output wire [1:0]                   load_slot,
    output wire [1:0]                   compute_slot,
    output wire [15:0]                  load_batch,
    output wire [15:0]                  compute_batch,
    output wire [15:0]                  completed_batches,
    output wire                         batch_done,
    output wire                         done,
    output wire [31:0]                  cycles,
    output wire [31:0]                  overlap_cycles,

    output reg                           out_valid,
    output reg  [15:0]                  out_batch,
    output reg  [OUT_DIM*ACC_W-1:0]      out_data,

    output wire                         mac_start,
    output wire                         mac_done
);

    localparam integer X_BYTES = IN_DIM;
    localparam integer W_BYTES = OUT_DIM * IN_DIM;
    localparam integer LOAD_BYTES = X_BYTES + W_BYTES;
    localparam integer X_ADDR_W = $clog2(IN_DIM);

    reg [DATA_W-1:0] x_mem [0:1][0:IN_DIM-1];
    reg [DATA_W-1:0] w_mem [0:1][0:W_BYTES-1];

    reg [15:0] load_addr;
    reg        load_active_r;
    reg        load_done_r;

    wire       load_start;
    wire       compute_start;
    wire       load_active;
    wire       compute_active;
    wire       scheduler_batch_done;
    wire       scheduler_done;
    wire [31:0] scheduler_cycles;

    reg [IN_DIM*DATA_W-1:0] x_flat;
    reg [OUT_DIM*IN_DIM*DATA_W-1:0] w_flat;
    wire [OUT_DIM*ACC_W-1:0] acc_flat;
    wire mac_done_raw;
    wire [OUT_DIM-1:0] overflow_flat;

    reg mac_done_d;
    wire compute_done_pulse;
    reg [31:0] overlap_count_r;

    integer i;
    integer j;

    // Scheduler: abstract load/compute handshake, now driven by real loader
    // and MAC completion pulses.
    t_ran_prefetch_scheduler #(.BATCH_W(16)) u_sched (
        .clk(clk),
        .rst_n(rst_n),
        .start(start),
        .batch_count(batch_count),
        .load_done(load_done_r),
        .compute_done(compute_done_pulse),
        .load_start(load_start),
        .compute_start(compute_start),
        .batch_done(scheduler_batch_done),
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

    assign data_ready = load_active_r;
    assign cycles = scheduler_cycles;
    assign batch_done = scheduler_batch_done;
    assign done = scheduler_done;
    assign overlap_cycles = overlap_count_r;
    assign mac_start = compute_start;
    assign mac_done = compute_done_pulse;

    // Byte loader.  Addresses 0..X_BYTES-1 are X; the rest are W row-major.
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
                if (load_addr < X_BYTES) begin
                    x_mem[load_slot][load_addr[X_ADDR_W-1:0]] <= data_in;
                end else begin
                    w_mem[load_slot][load_addr - X_BYTES] <= data_in;
                end

                if (load_addr == LOAD_BYTES-1) begin
                    load_active_r <= 1'b0;
                    load_done_r <= 1'b1;
                end else begin
                    load_addr <= load_addr + 16'd1;
                end
            end
        end
    end

    // Asynchronous read packing for the currently computing slot.  The other
    // slot may be written by the loader without read-port contention.
    always @* begin
        for (j = 0; j < IN_DIM; j = j + 1)
            x_flat[j*DATA_W +: DATA_W] = x_mem[compute_slot][j];

        for (i = 0; i < OUT_DIM; i = i + 1) begin
            for (j = 0; j < IN_DIM; j = j + 1)
                w_flat[(i*IN_DIM+j)*DATA_W +: DATA_W] =
                    w_mem[compute_slot][i*IN_DIM+j];
        end
    end

    t_ran_mac_core #(
        .GROUP_SIZE(OUT_DIM),
        .PAGE_SIZE(IN_DIM),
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
        .acc_flat(acc_flat),
        .overflow_flat(overflow_flat)
    );

    // MAC done is a level until the next start; edge-detect it for the
    // scheduler and result capture.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mac_done_d <= 1'b0;
        end else begin
            mac_done_d <= mac_done_raw;
        end
    end

    assign compute_done_pulse = mac_done_raw && !mac_done_d;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            overlap_count_r <= 32'd0;
            out_valid <= 1'b0;
            out_batch <= 16'd0;
            out_data <= {OUT_DIM*ACC_W{1'b0}};
        end else begin
            out_valid <= 1'b0;

            if (load_active && compute_active)
                overlap_count_r <= overlap_count_r + 32'd1;

            if (compute_done_pulse) begin
                out_valid <= 1'b1;
                out_batch <= compute_batch;
                out_data <= acc_flat;
            end
        end
    end

endmodule

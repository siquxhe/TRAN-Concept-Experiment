// T-RAN v1.1 release-hardening testbench.
//
// Deterministic LFSR-driven checks:
//   1. first/last error history and error-clear retention;
//   2. configuration lock and blocked write counters during a run;
//   3. blocked bias writes during compute;
//   4. random input gaps and random output ready/backpressure;
//   5. mid-stream soft reset, counter cleanup, reload and successful restart;
//   6. byte-exact golden comparison after the recovered run.
//
// It does not claim formal coverage, FPGA timing closure, or real redstone
// behavior.  Run with +SEED=<integer>; the Python runner uses several seeds.

`timescale 1ns/1ps

module tb_v11_hardening;
    localparam integer PAGE_SIZE = 32;
    localparam integer GROUP_SIZE = 8;
    localparam integer IN1 = 40;
    localparam integer H1 = 40;
    localparam integer H2 = 16;
    localparam integer PAGES1 = 2;
    localparam integer GROUPS1 = 5;
    localparam integer BATCHES1 = PAGES1 * GROUPS1;
    localparam integer BYTES_PER_BATCH = PAGE_SIZE + GROUP_SIZE * PAGE_SIZE;
    localparam integer TOTAL_BYTES1 = BATCHES1 * BYTES_PER_BATCH;
    localparam integer W2_BYTES = 4 * GROUP_SIZE * PAGE_SIZE;
    localparam integer BIAS_OFFSET = 64;
    localparam integer BIAS1_LEN = GROUPS1 * GROUP_SIZE + 16;
    localparam integer BIAS2_LEN = 2 * GROUP_SIZE + 16;

    reg clk = 1'b0;
    reg rst_n = 1'b0;

    reg s_valid = 1'b0;
    wire s_ready;
    reg [7:0] s_data = 8'd0;

    wire m_valid;
    reg m_ready = 1'b1;
    wire [7:0] m_data;

    reg [7:0] cfg_addr = 8'd0;
    reg cfg_we = 1'b0;
    reg [31:0] cfg_wdata = 32'd0;
    wire [31:0] cfg_rdata;

    reg bias_we = 1'b0;
    reg bias_sel = 1'b0;
    reg [11:0] bias_addr = 12'd0;
    reg [7:0] bias_data = 8'd0;
    reg w_we = 1'b0;
    reg [9:0] w_addr = 10'd0;
    reg [7:0] w_data = 8'd0;

    wire busy, done, error, irq;
    wire [7:0] error_code;
    wire [31:0] cycles;
    wire [15:0] bytes_in, bytes_out, bridge_bytes;
    wire [15:0] stall1, stall2;
    wire [15:0] comp1, comp2;

    reg [7:0] stream1_mem [0:TOTAL_BYTES1-1];
    reg [7:0] w2_mem [0:W2_BYTES-1];
    reg [7:0] bias1_mem [0:BIAS1_LEN-1];
    reg [7:0] bias2_mem [0:BIAS2_LEN-1];
    reg [7:0] expected_y [0:H2-1];
    reg [7:0] received_y [0:H2-1];

    integer errors = 0;
    integer n;
    integer byte_idx;
    integer out_idx;
    integer wait_cycles;
    integer seed;
    reg input_active = 1'b0;
    reg [31:0] rng_state = 32'h12345678;
    reg [31:0] status_data;
    reg [31:0] history_data;
    reg [31:0] count_data;
    reg [31:0] bias1_count_data;
    reg [31:0] bias2_count_data;
    string mem_dir = "generated/stream_multipage";

    always #5 clk = ~clk;

    function [31:0] rng_next;
        input [31:0] value;
        begin
            rng_next = {value[30:0],
                        value[31] ^ value[21] ^ value[1] ^ value[0]};
        end
    endfunction

    always @(posedge clk) begin
        if (!rst_n)
            rng_state <= 32'h12345678;
        else
            rng_state <= rng_next(rng_state);
    end

    always @(posedge clk) begin
        if (!rst_n) begin
            m_ready <= 1'b1;
        end else begin
            // Roughly 74% ready: enough backpressure to exercise stalls
            // without making the deterministic simulation excessively long.
            m_ready <= (rng_state[15:8] < 190);
        end
    end

    always @(posedge clk) begin
        if (!rst_n) begin
            s_valid <= 1'b0;
            s_data <= 8'd0;
            byte_idx <= 0;
        end else if (input_active) begin
            if (s_valid && s_ready) begin
                if (byte_idx == TOTAL_BYTES1 - 1) begin
                    s_valid <= 1'b0;
                    input_active <= 1'b0;
                    byte_idx <= TOTAL_BYTES1;
                end else begin
                    byte_idx <= byte_idx + 1;
                    s_data <= stream1_mem[byte_idx + 1];
                end
            end else if (!s_valid && (rng_state[7:0] < 210)) begin
                s_valid <= 1'b1;
                s_data <= stream1_mem[byte_idx];
            end
        end
    end

    always @(posedge clk) begin
        if (!rst_n) begin
            out_idx <= 0;
        end else if (m_valid && m_ready && (out_idx < H2)) begin
            received_y[out_idx] <= m_data;
            out_idx <= out_idx + 1;
        end
    end

    t_ran_accelerator #(
        .PAGE_SIZE(PAGE_SIZE),
        .GROUP_SIZE(GROUP_SIZE),
        .TIMEOUT_CYCLES(100000),
        .W_ROM_WORDS(W2_BYTES)
    ) u_accel (
        .clk(clk), .rst_n(rst_n),
        .s_valid(s_valid), .s_ready(s_ready), .s_data(s_data),
        .m_valid(m_valid), .m_ready(m_ready), .m_data(m_data),
        .cfg_addr(cfg_addr), .cfg_we(cfg_we),
        .cfg_wdata(cfg_wdata), .cfg_rdata(cfg_rdata),
        .bias_we(bias_we), .bias_sel(bias_sel),
        .bias_addr(bias_addr), .bias_data(bias_data),
        .w_we(w_we), .w_addr(w_addr), .w_data(w_data),
        .busy(busy), .done(done), .error(error),
        .error_code(error_code), .irq(irq),
        .cycles(cycles), .bytes_in(bytes_in), .bytes_out(bytes_out),
        .bridge_bytes(bridge_bytes),
        .max_stall_l1(stall1), .max_stall_l2(stall2),
        .completed_batches_l1(comp1), .completed_batches_l2(comp2)
    );

    task write_reg(input [7:0] addr, input [31:0] data);
        begin
            @(negedge clk);
            cfg_addr = addr;
            cfg_wdata = data;
            cfg_we = 1'b1;
            @(posedge clk);
            #1;
            cfg_we = 1'b0;
            @(negedge clk);
        end
    endtask

    task read_reg(input [7:0] addr, output [31:0] data);
        begin
            @(negedge clk);
            cfg_addr = addr;
            cfg_we = 1'b0;
            #1;
            data = cfg_rdata;
        end
    endtask

    function [31:0] crc32_step;
        input [31:0] crc_in;
        input [7:0] data_in;
        integer bit_i;
        reg [31:0] c;
        begin
            c = crc_in ^ {24'd0, data_in};
            for (bit_i = 0; bit_i < 8; bit_i = bit_i + 1) begin
                if (c[0])
                    c = (c >> 1) ^ 32'hEDB88320;
                else
                    c = c >> 1;
            end
            crc32_step = c;
        end
    endfunction

    function [31:0] crc32_bias1;
        integer j;
        reg [31:0] c;
        begin
            c = 32'hFFFFFFFF;
            for (j = 0; j < BIAS1_LEN; j = j + 1)
                c = crc32_step(c, bias1_mem[j]);
            crc32_bias1 = c ^ 32'hFFFFFFFF;
        end
    endfunction

    function [31:0] crc32_bias2;
        integer j;
        reg [31:0] c;
        begin
            c = 32'hFFFFFFFF;
            for (j = 0; j < BIAS2_LEN; j = j + 1)
                c = crc32_step(c, bias2_mem[j]);
            crc32_bias2 = c ^ 32'hFFFFFFFF;
        end
    endfunction

    function [31:0] crc32_w2;
        integer j;
        reg [31:0] c;
        begin
            c = 32'hFFFFFFFF;
            for (j = 0; j < W2_BYTES; j = j + 1)
                c = crc32_step(c, w2_mem[j]);
            crc32_w2 = c ^ 32'hFFFFFFFF;
        end
    endfunction

    task arm_load(input [1:0] target, input integer len,
                  input [31:0] expected_crc);
        begin
            write_reg(8'h6C, len[31:0]);
            write_reg(8'h70, expected_crc);
            write_reg(8'h68, {23'd0, 1'b1, 5'd0, target, 1'b1});
        end
    endtask

    task load_bias(input sel, input [11:0] base, input integer len);
        integer j;
        reg [31:0] expected_crc;
        begin
            expected_crc = (sel == 1'b0) ? crc32_bias1() : crc32_bias2();
            arm_load(sel ? 2'd1 : 2'd0, len, expected_crc);
            for (j = 0; j < len; j = j + 1) begin
                @(negedge clk);
                bias_sel = sel;
                bias_addr = base + j[11:0];
                if (sel == 1'b0)
                    bias_data = bias1_mem[j];
                else
                    bias_data = bias2_mem[j];
                bias_we = 1'b1;
                @(posedge clk);
                #1;
                bias_we = 1'b0;
            end
            @(negedge clk);
        end
    endtask

    task load_w2;
        integer j;
        begin
            arm_load(2'd2, W2_BYTES, crc32_w2());
            for (j = 0; j < W2_BYTES; j = j + 1) begin
                @(negedge clk);
                w_addr = j[9:0];
                w_data = w2_mem[j];
                w_we = 1'b1;
                @(posedge clk);
                #1;
                w_we = 1'b0;
            end
            @(negedge clk);
        end
    endtask

    task wait_done(input integer max_cycles);
        begin
            wait_cycles = 0;
            while (!done && wait_cycles < max_cycles) begin
                @(posedge clk);
                wait_cycles = wait_cycles + 1;
            end
            if (!done) begin
                $display("FAIL timeout waiting done cycles=%0d state=%0d",
                    wait_cycles, u_accel.state);
                errors = errors + 1;
            end
        end
    endtask

    task soft_reset;
        begin
            input_active = 1'b0;
            s_valid = 1'b0;
            write_reg(8'h04, 32'h2);
            repeat (3) @(posedge clk);
            byte_idx = 0;
            out_idx = 0;
        end
    endtask

    task error_clear;
        begin
            write_reg(8'h04, 32'h4);
            repeat (2) @(posedge clk);
        end
    endtask

    task configure_normal;
        begin
            write_reg(8'h10, 32'd40);
            write_reg(8'h14, 32'd40);
            write_reg(8'h18, 32'd40);
            write_reg(8'h1C, 32'd16);
            write_reg(8'h20, 32'sd128);
            write_reg(8'h24, {16'd0, 8'd0, 8'd8});
            write_reg(8'h28, 32'sd8);
            write_reg(8'h2C, {16'd0, 8'd0, 8'd8});
            write_reg(8'h30, 32'd64);
        end
    endtask

    task start_stream;
        begin
            write_reg(8'h04, 32'h1);
            input_active = 1'b1;
        end
    endtask

    initial begin
        if ($value$plusargs("MEM_DIR=%s", mem_dir)) begin
        end
        if ($value$plusargs("SEED=%d", seed)) begin
            rng_state = seed[31:0];
        end else begin
            rng_state = 32'h12345678;
        end

        $readmemh({mem_dir, "/stream1.hex"}, stream1_mem, 0, TOTAL_BYTES1-1);
        $readmemh({mem_dir, "/w2.hex"}, w2_mem, 0, W2_BYTES-1);
        $readmemh({mem_dir, "/bias1.hex"}, bias1_mem, 0, BIAS1_LEN-1);
        $readmemh({mem_dir, "/bias2.hex"}, bias2_mem, 0, BIAS2_LEN-1);
        $readmemh({mem_dir, "/expected.hex"}, expected_y, 0, H2-1);

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        // First error: zero input dimension.
        write_reg(8'h10, 32'd0);
        write_reg(8'h04, 32'h1);
        wait_done(100);
        if (!error || error_code != 8'd1) begin
            $display("FAIL first error code=%0d", error_code);
            errors = errors + 1;
        end

        read_reg(8'h54, history_data);
        if (history_data !== {16'd1, 8'd1, 8'd1}) begin
            $display("FAIL first history=%08x", history_data);
            errors = errors + 1;
        end

        // Writes while error-held must be locked and counted.
        write_reg(8'h14, 32'd80);
        read_reg(8'h14, status_data);
        if (status_data !== 32'd40) begin
            $display("FAIL locked dimension changed=%0d", status_data);
            errors = errors + 1;
        end
        read_reg(8'h50, status_data);
        if (!status_data[3] || !status_data[1]) begin
            $display("FAIL lock status=%08x", status_data);
            errors = errors + 1;
        end

        // Error clear retains history but clears current error/lock.
        error_clear;
        if (error || done) begin
            $display("FAIL error clear error=%0b done=%0b", error, done);
            errors = errors + 1;
        end
        read_reg(8'h54, history_data);
        if (history_data !== {16'd1, 8'd1, 8'd1}) begin
            $display("FAIL history lost after clear=%08x", history_data);
            errors = errors + 1;
        end

        // Second error: dimension mismatch; history count becomes two.
        configure_normal;
        write_reg(8'h18, 32'd16);
        write_reg(8'h04, 32'h1);
        wait_done(100);
        if (!error || error_code != 8'd2) begin
            $display("FAIL mismatch code=%0d", error_code);
            errors = errors + 1;
        end
        read_reg(8'h54, history_data);
        if (history_data !== {16'd2, 8'd2, 8'd1}) begin
            $display("FAIL second history=%08x", history_data);
            errors = errors + 1;
        end

        soft_reset;
        configure_normal;
        load_bias(1'b0, BIAS_OFFSET, BIAS1_LEN);
        load_bias(1'b1, BIAS_OFFSET, BIAS2_LEN);
        load_w2;

        read_reg(8'h50, status_data);
        if (!status_data[0] || !status_data[4] || !status_data[5]) begin
            $display("FAIL bias ready status=%08x", status_data);
            errors = errors + 1;
        end

        // First randomized run with lock/blocked-write injection.
        start_stream;
        wait (bytes_in >= 100);

        write_reg(8'h10, 32'd0);
        read_reg(8'h10, status_data);
        if (status_data !== 32'd40) begin
            $display("FAIL active config write changed=%0d", status_data);
            errors = errors + 1;
        end

        @(negedge clk);
        bias_sel = 1'b0;
        bias_addr = BIAS_OFFSET;
        bias_data = 8'hff;
        bias_we = 1'b1;
        @(posedge clk);
        #1;
        bias_we = 1'b0;

        read_reg(8'h50, status_data);
        if (!status_data[3] || !status_data[2] || !status_data[1]) begin
            $display("FAIL active rejection status=%08x", status_data);
            errors = errors + 1;
        end
        read_reg(8'h58, count_data);
        if (count_data[31:16] !== 16'd1 || count_data[15:0] !== 16'd1) begin
            $display("FAIL blocked counts=%08x", count_data);
            errors = errors + 1;
        end

        wait_done(100000);
        if (!done || error) begin
            $display("FAIL randomized run done=%0b error=%0b code=%0d",
                done, error, error_code);
            errors = errors + 1;
        end

        for (n = 0; n < H2; n = n + 1) begin
            if (received_y[n] !== expected_y[n]) begin
                $display("FAIL first output %0d got=%02x exp=%02x",
                    n, received_y[n], expected_y[n]);
                errors = errors + 1;
            end
        end

        // Mid-stream soft reset recovery.
        start_stream;
        wait (bytes_in >= 50);
        soft_reset;
        if (error || done || bytes_in != 0) begin
            $display("FAIL mid-reset state error=%0b done=%0b in=%0d",
                error, done, bytes_in);
            errors = errors + 1;
        end
        read_reg(8'h5C, bias1_count_data);
        read_reg(8'h60, bias2_count_data);
        if (bias1_count_data !== 32'd0 || bias2_count_data !== 32'd0) begin
            $display("FAIL bias counts not cleared %08x/%08x",
                bias1_count_data, bias2_count_data);
            errors = errors + 1;
        end

        load_bias(1'b0, BIAS_OFFSET, BIAS1_LEN);
        load_bias(1'b1, BIAS_OFFSET, BIAS2_LEN);
        load_w2;
        start_stream;
        wait_done(100000);

        if (!done || error) begin
            $display("FAIL recovered run done=%0b error=%0b code=%0d",
                done, error, error_code);
            errors = errors + 1;
        end
        for (n = 0; n < H2; n = n + 1) begin
            if (received_y[n] !== expected_y[n]) begin
                $display("FAIL recovered output %0d got=%02x exp=%02x",
                    n, received_y[n], expected_y[n]);
                errors = errors + 1;
            end
        end

        $display("V11_HARDENING seed=%0d cycles=%0d in=%0d out=%0d bridge=%0d stall=%0d/%0d cfg_reject=%0d bias_reject=%0d err_count=%0d first=%0d last=%0d",
            seed, cycles, bytes_in, bytes_out, bridge_bytes,
            stall1, stall2,
            count_data[15:0], count_data[31:16],
            history_data[31:16], history_data[7:0], history_data[15:8]);

        if (errors == 0)
            $display("RESULT V11_HARDENING_PASS");
        else
            $display("RESULT V11_HARDENING_FAIL errors=%0d", errors);

        $finish(errors == 0 ? 0 : 1);
    end

    initial begin
        #3000000;
        $display("FAIL v1.1 global timeout");
        $finish(1);
    end
endmodule

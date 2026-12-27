// T-RAN v1.0 release-candidate closed-loop test.
//
// Coverage:
//   1. register version read;
//   2. invalid dimension rejection;
//   3. layer dimension mismatch rejection;
//   4. bias range rejection;
//   5. input timeout and soft-reset recovery;
//   6. normal byte-stream load, two-layer execution, output stream and
//      golden comparison.
//
// This is a functional simulation release test.  It does not prove FPGA
// timing, silicon bring-up, or redstone behavior.

`timescale 1ns/1ps

module tb_release_closed_loop;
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
    localparam integer W2_BYTES = 4 * GROUP_SIZE * PAGE_SIZE;
    localparam integer BIAS_OFFSET = 64;
    // The generated mirrors include 16 trailing padding bytes per layer,
    // matching the original $readmemh range used by the v0.8 testbench.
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
    reg [7:0] expected_h1 [0:H1-1];
    reg [7:0] expected_y [0:H2-1];
    reg [7:0] received_y [0:H2-1];
    integer out_idx;

    integer errors = 0;
    integer i;
    integer n;
    reg [31:0] version_data;
    integer byte_idx;
    integer wait_cycles;
    string mem_dir = "generated/stream_multipage";

    always #5 clk = ~clk;

    always @(posedge clk) begin
        if (!rst_n) begin
            out_idx <= 0;
        end else if (m_valid && m_ready && out_idx < H2) begin
            received_y[out_idx] <= m_data;
            out_idx <= out_idx + 1;
        end
    end

    t_ran_accelerator #(
        .PAGE_SIZE(PAGE_SIZE),
        .GROUP_SIZE(GROUP_SIZE),
        .TIMEOUT_CYCLES(20000),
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
            write_reg(8'h04, 32'h2);
            repeat (3) @(posedge clk);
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

    initial begin
        if ($value$plusargs("MEM_DIR=%s", mem_dir)) begin
        end

        $readmemh({mem_dir, "/stream1.hex"}, stream1_mem, 0, TOTAL_BYTES1-1);
        $readmemh({mem_dir, "/w2.hex"}, w2_mem, 0, W2_BYTES-1);
        $readmemh({mem_dir, "/bias1.hex"}, bias1_mem, 0, BIAS1_LEN-1);
        $readmemh({mem_dir, "/bias2.hex"}, bias2_mem, 0, BIAS2_LEN-1);
        $readmemh({mem_dir, "/expected_h1.hex"}, expected_h1, 0, H1-1);
        $readmemh({mem_dir, "/expected.hex"}, expected_y, 0, H2-1);

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        // Version register.
        read_reg(8'h00, version_data);
        if (version_data !== 32'h00010200) begin
            $display("FAIL version got=%08x", version_data);
            errors = errors + 1;
        end

        // Error injection 1: zero input dimension.
        write_reg(8'h10, 32'd0);
        write_reg(8'h04, 32'h1);
        wait_done(100);
        if (!error || error_code != 8'd1) begin
            $display("FAIL invalid-dim error=%0b code=%0d", error, error_code);
            errors = errors + 1;
        end
        soft_reset;

        // Error injection 2: layer dimension mismatch.
        write_reg(8'h10, 32'd40);
        write_reg(8'h14, 32'd40);
        write_reg(8'h18, 32'd16);
        write_reg(8'h1C, 32'd16);
        write_reg(8'h04, 32'h1);
        wait_done(100);
        if (!error || error_code != 8'd2) begin
            $display("FAIL mismatch error=%0b code=%0d", error, error_code);
            errors = errors + 1;
        end
        soft_reset;

        // Error injection 3: bias range.
        configure_normal;
        write_reg(8'h30, 32'd4095);
        write_reg(8'h04, 32'h1);
        wait_done(100);
        if (!error || error_code != 8'd3) begin
            $display("FAIL bias-range error=%0b code=%0d", error, error_code);
            errors = errors + 1;
        end
        soft_reset;

        // Error injection 4: no input bytes -> global timeout.  Bias must be
        // loaded because v1.1 rejects a start with incomplete bias counts.
        configure_normal;
        load_bias(1'b0, BIAS_OFFSET, BIAS1_LEN);
        load_bias(1'b1, BIAS_OFFSET, BIAS2_LEN);
        load_w2;
        write_reg(8'h04, 32'h1);
        wait_done(25000);
        if (!error || error_code != 8'd5) begin
            $display("FAIL timeout error=%0b code=%0d cycles=%0d",
                error, error_code, cycles);
            errors = errors + 1;
        end
        soft_reset;

        // Normal closed-loop run.  Soft reset clears the write counters, so
        // the bias images are loaded again for the successful run.
        configure_normal;
        load_bias(1'b0, BIAS_OFFSET, BIAS1_LEN);
        load_bias(1'b1, BIAS_OFFSET, BIAS2_LEN);
        load_w2;

        write_reg(8'h04, 32'h1);

        byte_idx = 0;
        while (byte_idx < TOTAL_BYTES1) begin
            while (!s_ready)
                @(posedge clk);

            @(negedge clk);
            s_valid = 1'b1;
            s_data = stream1_mem[byte_idx];
            @(posedge clk);
            #1;
            s_valid = 1'b0;
            byte_idx = byte_idx + 1;
        end

        wait_done(100000);

        if (!done || error) begin
            $display("FAIL normal run done=%0b error=%0b code=%0d cycles=%0d",
                done, error, error_code, cycles);
            errors = errors + 1;
        end

        for (n = 0; n < H2; n = n + 1) begin
            if (received_y[n] !== expected_y[n]) begin
                $display("FAIL output addr=%0d got=%02x exp=%02x",
                    n, received_y[n], expected_y[n]);
                errors = errors + 1;
            end
        end

        repeat (4) @(posedge clk);

        if (bytes_in != TOTAL_BYTES1) begin
            $display("FAIL bytes_in=%0d exp=%0d", bytes_in, TOTAL_BYTES1);
            errors = errors + 1;
        end
        if (bytes_out != H2) begin
            $display("FAIL bytes_out=%0d exp=%0d", bytes_out, H2);
            errors = errors + 1;
        end
        if (out_idx != H2) begin
            $display("FAIL captured output count=%0d exp=%0d", out_idx, H2);
            errors = errors + 1;
        end
        if (bridge_bytes != 16'd1152) begin
            $display("FAIL bridge_bytes=%0d exp=1152", bridge_bytes);
            errors = errors + 1;
        end
        if (comp1 != 10 || comp2 != 4) begin
            $display("FAIL batches l1=%0d l2=%0d", comp1, comp2);
            errors = errors + 1;
        end

        $display("RELEASE cycles=%0d in=%0d out=%0d bridge=%0d stall=%0d/%0d",
            cycles, bytes_in, bytes_out, bridge_bytes, stall1, stall2);

        if (errors == 0)
            $display("RESULT RELEASE_CLOSED_LOOP_PASS");
        else
            $display("RESULT RELEASE_CLOSED_LOOP_FAIL errors=%0d", errors);

        $finish(errors == 0 ? 0 : 1);
    end

    initial begin
        #2000000;
        $display("FAIL release global timeout");
        $finish(1);
    end
endmodule

// T-RAN v1.2 host-integration testbench.
//
// This testbench is the RTL-side execution of the minimal host transaction
// sequence: reset, arm/load bias and W2, CRC failure/recovery, interrupt
// enable/status/W1C, configure, start, external-memory latency, poll or IRQ
// completion, output collection and Golden comparison.
//
// It is not a real AXI/DMA driver.  The Python host library generates and
// checks the same transaction model; this file executes the register/byte
// transactions in Icarus Verilog.

`timescale 1ns/1ps

module tb_v12_host_driver;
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
    localparam integer BIAS1_LEN = GROUPS1 * GROUP_SIZE + 16;
    localparam integer BIAS2_LEN = 2 * GROUP_SIZE + 16;

    reg clk = 1'b0;
    reg rst_n = 1'b0;

    wire s_ready;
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
    wire [15:0] stall1, stall2, comp1, comp2;

    reg x_start = 1'b0;
    wire x_valid;
    wire x_ready;
    wire [7:0] x_data;
    wire x_last;
    wire x_busy, x_done;
    wire [15:0] x_sent;
    wire x_addr_error;

    reg [7:0] stream1_mem [0:TOTAL_BYTES1-1];
    reg [7:0] w2_mem [0:W2_BYTES-1];
    reg [7:0] bias1_mem [0:BIAS1_LEN-1];
    reg [7:0] bias2_mem [0:BIAS2_LEN-1];
    reg [7:0] expected_y [0:H2-1];
    reg [7:0] received_y [0:H2-1];

    integer errors = 0;
    integer j;
    integer wait_cycles;
    integer out_idx;
    integer crc_error_seen = 0;
    integer irq_events_seen = 0;
    integer poll_events_seen = 0;
    integer latency;
    string mem_dir = "generated/stream_multipage";
    string wait_mode = "poll";

    reg [31:0] version_data;
    reg [31:0] status_data;
    reg [31:0] irq_status_data;
    reg [31:0] irq_enable_data;
    reg [31:0] count_data;
    reg [31:0] crc_data;

    always #5 clk = ~clk;

    always @(posedge clk) begin
        if (!rst_n)
            out_idx <= 0;
        else if (m_valid && m_ready && out_idx < H2) begin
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
        .s_valid(x_valid), .s_ready(x_ready), .s_data(x_data),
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

    t_ran_external_byte_source #(
        .WIDTH(TOTAL_BYTES1),
        .ADDR_W(12),
        .COUNT_W(16)
    ) u_x_source (
        .clk(clk), .rst_n(rst_n),
        .write_en(1'b0), .write_addr(12'd0), .write_data(8'd0),
        .start(x_start), .length(TOTAL_BYTES1[15:0]),
        .first_latency(latency[7:0]),
        .m_valid(x_valid), .m_ready(x_ready), .m_data(x_data),
        .m_last(x_last),
        .busy(x_busy), .done(x_done), .bytes_sent(x_sent),
        .address_error(x_addr_error)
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
        integer i;
        reg [31:0] c;
        begin
            c = 32'hFFFFFFFF;
            for (i = 0; i < BIAS1_LEN; i = i + 1)
                c = crc32_step(c, bias1_mem[i]);
            crc32_bias1 = c ^ 32'hFFFFFFFF;
        end
    endfunction

    function [31:0] crc32_bias2;
        integer i;
        reg [31:0] c;
        begin
            c = 32'hFFFFFFFF;
            for (i = 0; i < BIAS2_LEN; i = i + 1)
                c = crc32_step(c, bias2_mem[i]);
            crc32_bias2 = c ^ 32'hFFFFFFFF;
        end
    endfunction

    function [31:0] crc32_w2;
        integer i;
        reg [31:0] c;
        begin
            c = 32'hFFFFFFFF;
            for (i = 0; i < W2_BYTES; i = i + 1)
                c = crc32_step(c, w2_mem[i]);
            crc32_w2 = c ^ 32'hFFFFFFFF;
        end
    endfunction

    task arm_load(input [1:0] target, input integer len,
                  input [31:0] expected_crc, input crc_en);
        begin
            write_reg(8'h6C, len[31:0]);
            write_reg(8'h70, expected_crc);
            write_reg(8'h68, {23'd0, crc_en, 5'd0, target, 1'b1});
        end
    endtask

    task load_bias(input sel, input integer len, input [31:0] expected_crc);
        integer i;
        begin
            arm_load(sel ? 2'd1 : 2'd0, len, expected_crc, 1'b1);
            for (i = 0; i < len; i = i + 1) begin
                @(negedge clk);
                bias_sel = sel;
                bias_addr = BIAS_OFFSET + i[11:0];
                bias_data = sel ? bias2_mem[i] : bias1_mem[i];
                bias_we = 1'b1;
                @(posedge clk);
                #1;
                bias_we = 1'b0;
            end
            @(negedge clk);
        end
    endtask

    task load_w2(input [31:0] expected_crc);
        integer i;
        begin
            arm_load(2'd2, W2_BYTES, expected_crc, 1'b1);
            for (i = 0; i < W2_BYTES; i = i + 1) begin
                @(negedge clk);
                w_addr = i[9:0];
                w_data = w2_mem[i];
                w_we = 1'b1;
                @(posedge clk);
                #1;
                w_we = 1'b0;
            end
            @(negedge clk);
        end
    endtask

    task wait_poll_done;
        begin
            wait_cycles = 0;
            read_reg(8'h08, status_data);
            while (!status_data[1] && wait_cycles < 100000) begin
                @(posedge clk);
                wait_cycles = wait_cycles + 1;
                read_reg(8'h08, status_data);
            end
            if (!status_data[1] || error) begin
                $display("FAIL poll completion status=%08x error=%0b code=%0d",
                    status_data, error, error_code);
                errors = errors + 1;
            end
            poll_events_seen = poll_events_seen + 1;
        end
    endtask

    task wait_irq_done;
        begin
            wait_cycles = 0;
            while (!irq && wait_cycles < 100000) begin
                @(posedge clk);
                wait_cycles = wait_cycles + 1;
            end
            if (!irq) begin
                $display("FAIL irq timeout");
                errors = errors + 1;
            end
            read_reg(8'h88, irq_status_data);
            if (!irq_status_data[0] && !irq_status_data[1]) begin
                $display("FAIL irq status missing done/error=%08x",
                    irq_status_data);
                errors = errors + 1;
            end
            write_reg(8'h88, 32'h0000000F);
            irq_events_seen = irq_events_seen + 1;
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
        if ($value$plusargs("WAIT_MODE=%s", wait_mode)) begin
        end
        if (!$value$plusargs("X_LATENCY=%d", latency))
            latency = 3;

        $readmemh({mem_dir, "/stream1.hex"}, stream1_mem, 0, TOTAL_BYTES1-1);
        $readmemh({mem_dir, "/w2.hex"}, w2_mem, 0, W2_BYTES-1);
        $readmemh({mem_dir, "/bias1.hex"}, bias1_mem, 0, BIAS1_LEN-1);
        $readmemh({mem_dir, "/bias2.hex"}, bias2_mem, 0, BIAS2_LEN-1);
        $readmemh({mem_dir, "/expected.hex"}, expected_y, 0, H2-1);
        for (j = 0; j < TOTAL_BYTES1; j = j + 1)
            u_x_source.mem[j] = stream1_mem[j];

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        read_reg(8'h00, version_data);
        if (version_data !== 32'h00010200) begin
            $display("FAIL version=%08x", version_data);
            errors = errors + 1;
        end

        // CRC mismatch must produce load error and IRQ status bit3.
        arm_load(2'd0, BIAS1_LEN, 32'hDEADBEEF, 1'b1);
        for (j = 0; j < BIAS1_LEN; j = j + 1) begin
            @(negedge clk);
            bias_sel = 1'b0;
            bias_addr = BIAS_OFFSET + j[11:0];
            bias_data = bias1_mem[j];
            bias_we = 1'b1;
            @(posedge clk);
            #1;
            bias_we = 1'b0;
        end
        repeat (2) @(posedge clk);
        read_reg(8'h0C, status_data);
        read_reg(8'h88, irq_status_data);
        if (!error || error_code != 8'd9 || !irq_status_data[3]) begin
            $display("FAIL crc error error=%0b code=%0d irq=%08x",
                error, error_code, irq_status_data);
            errors = errors + 1;
        end
        crc_error_seen = 1;
        write_reg(8'h04, 32'h4);
        write_reg(8'h88, 32'h00000008);

        // Interrupt enable masks load completion; status remains sticky.
        write_reg(8'h84, 32'h00000000);
        load_bias(1'b0, BIAS1_LEN, crc32_bias1());
        read_reg(8'h88, irq_status_data);
        if (irq || !irq_status_data[2]) begin
            $display("FAIL irq mask status=%08x irq=%0b",
                irq_status_data, irq);
            errors = errors + 1;
        end
        write_reg(8'h88, 32'h00000004);
        write_reg(8'h84, 32'h0000000F);

        load_bias(1'b1, BIAS2_LEN, crc32_bias2());
        load_w2(crc32_w2());
        read_reg(8'h50, status_data);
        if (!status_data[0] || !status_data[4] ||
            !status_data[5] || !status_data[6]) begin
            $display("FAIL ready status=%08x", status_data);
            errors = errors + 1;
        end
        read_reg(8'h74, status_data);
        if (!status_data[0] || !status_data[4] || !status_data[8]) begin
            $display("FAIL session done status=%08x", status_data);
            errors = errors + 1;
        end
        write_reg(8'h88, 32'h0000000F);

        configure_normal;
        write_reg(8'h04, 32'h1);
        x_start = 1'b1;

        if (wait_mode == "irq")
            wait_irq_done;
        else
            wait_poll_done;

        if (!done || error) begin
            $display("FAIL host run done=%0b error=%0b code=%0d cycles=%0d",
                done, error, error_code, cycles);
            errors = errors + 1;
        end

        for (j = 0; j < H2; j = j + 1) begin
            if (received_y[j] !== expected_y[j]) begin
                $display("FAIL output %0d got=%02x exp=%02x",
                    j, received_y[j], expected_y[j]);
                errors = errors + 1;
            end
        end

        $display("V12_HOST mode=%s latency=%0d cycles=%0d in=%0d out=%0d bridge=%0d stall=%0d/%0d crc_err=%0d irq_events=%0d poll_events=%0d",
            wait_mode, latency, cycles, bytes_in, bytes_out, bridge_bytes,
            stall1, stall2, crc_error_seen, irq_events_seen, poll_events_seen);

        if (errors == 0)
            $display("RESULT V12_HOST_PASS");
        else
            $display("RESULT V12_HOST_FAIL errors=%0d", errors);

        $finish(errors == 0 ? 0 : 1);
    end

    initial begin
        #3000000;
        $display("FAIL v1.2 host timeout");
        $finish(1);
    end
endmodule

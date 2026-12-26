`timescale 1ns/1ps

// End-to-end generated two-layer int8 network.
//
// Python emits weights/bias/input/expected hex images.  Layer 1 writes bank B;
// layer 2 reads bank B as its input and writes bank A, so the test also
// verifies layer-to-layer ping-pong without an explicit copy.

module tb_e2e_network;
    localparam RAM_W = 512;
    localparam RAM_ADDR_W = 10;
    localparam W_ADDR_W = 18;
    localparam B_ADDR_W = 12;

    reg clk;
    reg rst_n;
    reg start;
    reg [15:0] in_dim;
    reg [15:0] out_dim;
    reg [15:0] weight_offset;
    reg [15:0] bias_offset;
    reg input_bank;
    reg output_bank;
    reg [1:0] activation;

    wire done;
    wire [31:0] cycles;
    wire [15:0] groups;
    wire [15:0] pages;

    reg ext_we;
    reg ext_bank;
    reg [RAM_ADDR_W-1:0] ext_addr;
    reg [7:0] ext_data;

    reg w_we;
    reg [W_ADDR_W-1:0] w_addr;
    reg [7:0] w_data;
    reg b_we;
    reg [B_ADDR_W-1:0] b_addr;
    reg [7:0] b_data;

    reg read_bank;
    reg [RAM_ADDR_W-1:0] read_addr;
    wire [7:0] read_data;

    reg [511:0] mem_dir;
    reg [7:0] expected_mem [0:7];
    integer n;
    integer errors;

    t_ran_layer_engine #(
        .ARCH(1),
        .ACC_W(24),
        .SATURATE(1),
        .ZERO_PAD(1),
        .RAM_W(RAM_W),
        .RAM_ADDR_W(RAM_ADDR_W),
        .WEIGHT_W(262144),
        .W_ADDR_W(W_ADDR_W),
        .BIAS_W(4096),
        .B_ADDR_W(B_ADDR_W),
        .QUANT_EN(1),
        .SCALE_W(32),
        .SHIFT_W(8),
        .ZP_W(8)
    ) dut (
        .clk(clk), .rst_n(rst_n), .start(start),
        .in_dim(in_dim), .out_dim(out_dim),
        .weight_offset(weight_offset), .bias_offset(bias_offset),
        .input_bank(input_bank), .output_bank(output_bank),
        .activation(activation),
        .quant_scale(32'sd128), .quant_shift(8'd8),
        .quant_zero_point(8'sd0),
        .done(done), .cycles(cycles), .groups(groups), .pages(pages),
        .ext_we(ext_we), .ext_bank(ext_bank),
        .ext_addr(ext_addr), .ext_data(ext_data),
        .w_we(w_we), .w_addr(w_addr), .w_data(w_data),
        .b_we(b_we), .b_addr(b_addr), .b_data(b_data),
        .read_bank(read_bank), .read_addr(read_addr), .read_data(read_data)
    );

    initial clk = 1'b0;
    always #5 clk = ~clk;

    task run_layer;
        input [15:0] id;
        input [15:0] od;
        input [15:0] wo;
        input [15:0] bo;
        input ib;
        input ob;
        input [1:0] act;
        begin
            in_dim = id;
            out_dim = od;
            weight_offset = wo;
            bias_offset = bo;
            input_bank = ib;
            output_bank = ob;
            activation = act;

            @(posedge clk);
            start = 1'b1;
            @(posedge clk);
            start = 1'b0;

            wait (done == 1'b0);
            wait (done == 1'b1);
            @(posedge clk);
            $display("E2E LAYER DONE in=%0d out=%0d cycles=%0d",
                id, od, cycles);
        end
    endtask

    initial begin
        errors = 0;
        start = 1'b0;
        rst_n = 1'b0;
        ext_we = 1'b0;
        w_we = 1'b0;
        b_we = 1'b0;
        read_bank = 1'b0;
        read_addr = 0;
        mem_dir = "generated/e2e";

        if ($value$plusargs("MEM_DIR=%s", mem_dir)) begin
            // The runner normally passes a relative directory so Verilog
            // escape processing cannot corrupt a Windows drive path.
        end

        // Explicit ranges keep the loader from warning that the full 512/
        // 262144/4096-entry RAMs are only partially initialized.  All later
        // valid addresses are inside these initialized ranges.
        $readmemh({mem_dir, "/input_a.hex"}, dut.ram_a.mem, 0, 31);
        $readmemh({mem_dir, "/weight.hex"}, dut.weight_mem.mem, 0, 23);
        $readmemh({mem_dir, "/bias.hex"}, dut.bias_mem.mem, 0, 31);
        $readmemh({mem_dir, "/expected.hex"}, expected_mem, 0, 7);

        repeat (3) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);

        run_layer(16'd4, 16'd4, 16'd0, 16'd0, 1'b0, 1'b1, 2'd1);
        run_layer(16'd4, 16'd2, 16'd16, 16'd16, 1'b1, 1'b0, 2'd1);

        read_bank = 1'b0;
        for (n = 0; n < 8; n = n + 1) begin
            read_addr = n[RAM_ADDR_W-1:0];
            #1;
            if (read_data !== expected_mem[n]) begin
                $display("FAIL E2E addr=%0d got=%0d exp=%0d",
                    n, read_data, expected_mem[n]);
                errors = errors + 1;
            end
        end

        if (errors == 0)
            $display("RESULT E2E_NETWORK_PASS");
        else
            $display("RESULT E2E_NETWORK_FAIL errors=%0d", errors);

        $finish(errors == 0 ? 0 : 1);
    end
endmodule

`timescale 1ns/1ps

// Minimal full-layer FSM/ping-pong/tail-mask regression.
// Layer 1: 8->8 identity weights, ReLU, input 1..8.
// Layer 2: 8->2 all-ones weights, checks 8+2 tail masking and zero padding.
// Layer 3: 33->8 all-ones weights, checks two input pages.
// Layer 4: 8->16 all-ones weights, checks two output groups.
// Layer 5: 4->4 signed identity weights and ReLU.
// Layer 6: 40->16 all-ones weights, exercising two input pages and two
// output groups in the same layer with B->A ping-pong.

module tb_layer_engine;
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

    integer n;
    integer j;
    integer errors;
    integer expected;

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
        .quant_scale(32'sd256), .quant_shift(8'd8),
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

    task write_weight;
        input [W_ADDR_W-1:0] addr;
        input [7:0] data;
        begin
            w_addr = addr;
            w_data = data;
            w_we = 1'b1;
            @(posedge clk);
            #1;
            w_we = 1'b0;
        end
    endtask

    task write_bias;
        input [B_ADDR_W-1:0] addr;
        input [7:0] data;
        begin
            b_addr = addr;
            b_data = data;
            b_we = 1'b1;
            @(posedge clk);
            #1;
            b_we = 1'b0;
        end
    endtask

    task write_input;
        input bank;
        input [RAM_ADDR_W-1:0] addr;
        input [7:0] data;
        begin
            ext_bank = bank;
            ext_addr = addr;
            ext_data = data;
            ext_we = 1'b1;
            @(posedge clk);
            #1;
            ext_we = 1'b0;
        end
    endtask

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

            $display("LAYER DONE in=%0d out=%0d groups=%0d pages=%0d cycles=%0d",
                id, od, groups, pages, cycles);
        end
    endtask

    task check_byte;
        input bank;
        input [RAM_ADDR_W-1:0] addr;
        input [7:0] expected_byte;
        input [127:0] label;
        begin
            read_bank = bank;
            read_addr = addr;
            #1;
            if (read_data !== expected_byte) begin
                $display("FAIL %0s bank=%0d addr=%0d got=%0d exp=%0d",
                    label, bank, addr, read_data, expected_byte);
                errors = errors + 1;
            end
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

        repeat (3) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);

        // Layer 1: identity weights and input 1..8.
        for (n = 0; n < 8; n = n + 1) begin
            for (j = 0; j < 8; j = j + 1) begin
                write_weight(n*8+j, (n == j) ? 8'd1 : 8'd0);
            end
            write_bias(n, 8'd0);
            write_input(0, n, n+1);
        end

        run_layer(16'd8, 16'd8, 16'd0, 16'd0, 1'b0, 1'b1, 2'd1);

        for (n = 0; n < 8; n = n + 1)
            check_byte(1, n, n+1, "identity");

        // Layer 2: 8->2 all-ones weights; tail lanes 2..7 must be zero.
        for (n = 0; n < 2; n = n + 1) begin
            for (j = 0; j < 8; j = j + 1)
                write_weight(64 + n*8+j, 8'd1);
            write_bias(n, 8'd0);
        end

        run_layer(16'd8, 16'd2, 16'd64, 16'd0, 1'b1, 1'b0, 2'd1);
        check_byte(0, 0, 36, "sum0");
        check_byte(0, 1, 36, "sum1");
        for (n = 2; n < 8; n = n + 1)
            check_byte(0, n, 0, "tail-pad");

        // Layer 3: 33->8 all-ones weights; exercises two input pages.
        for (n = 0; n < 8; n = n + 1) begin
            for (j = 0; j < 33; j = j + 1)
                write_weight(80 + n*33+j, 8'd1);
            write_bias(n, 8'd0);
        end

        for (j = 0; j < 33; j = j + 1)
            write_input(0, j, 8'd1);

        run_layer(16'd33, 16'd8, 16'd80, 16'd0, 1'b0, 1'b1, 2'd1);
        for (n = 0; n < 8; n = n + 1)
            check_byte(1, n, 33, "page33");

        // Layer 4: 8->16 all-ones weights; exercises two output groups.
        // Input bank A and output bank B must be distinct for multi-group
        // layers; otherwise group 0's output write corrupts later input reads.
        for (n = 0; n < 8; n = n + 1)
            write_input(0, n, n+1);

        for (n = 0; n < 16; n = n + 1) begin
            for (j = 0; j < 8; j = j + 1)
                write_weight(208 + n*8+j, 8'd1);
            write_bias(16 + n, 8'd0);
        end

        run_layer(16'd8, 16'd16, 16'd208, 16'd16, 1'b0, 1'b1, 2'd1);
        for (n = 0; n < 16; n = n + 1)
            check_byte(1, n, 36, "two-groups");

        // Layer 5: signed identity plus ReLU. Inputs -2,-1,0,1.
        for (n = 0; n < 4; n = n + 1) begin
            for (j = 0; j < 4; j = j + 1)
                write_weight(336 + n*4+j, (n == j) ? 8'd1 : 8'd0);
            write_bias(32 + n, 8'd0);
        end

        write_input(0, 0, 8'hFE);
        write_input(0, 1, 8'hFF);
        write_input(0, 2, 8'h00);
        write_input(0, 3, 8'h01);

        run_layer(16'd4, 16'd4, 16'd336, 16'd32, 1'b0, 1'b1, 2'd1);
        check_byte(1, 0, 8'd0, "relu-neg0");
        check_byte(1, 1, 8'd0, "relu-neg1");
        check_byte(1, 2, 8'd0, "relu-zero");
        check_byte(1, 3, 8'd1, "relu-pos");

        // Layer 6: 40->16, two input pages and two output groups.  Inputs are
        // all ones; every output lane sums to 40 before Q8 identity scale.
        for (j = 0; j < 40; j = j + 1)
            write_input(1, j, 8'd1);

        for (n = 0; n < 16; n = n + 1) begin
            for (j = 0; j < 40; j = j + 1)
                write_weight(640 + n*40+j, 8'd1);
            write_bias(64 + n, 8'd0);
        end

        run_layer(16'd40, 16'd16, 16'd640, 16'd64, 1'b1, 1'b0, 2'd1);
        for (n = 0; n < 16; n = n + 1)
            check_byte(0, n, 8'd40, "two-pages-two-groups");

        if (errors == 0)
            $display("RESULT LAYER_FSM_PASS cycles_reported=1");
        else
            $display("RESULT LAYER_FSM_FAIL errors=%0d", errors);

        $finish(errors == 0 ? 0 : 1);
    end

endmodule

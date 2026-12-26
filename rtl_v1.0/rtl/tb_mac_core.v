`timescale 1ns/1ps

`ifndef T_RAN_ARCH
`define T_RAN_ARCH 0
`endif
`ifndef T_RAN_ACC_W
`define T_RAN_ACC_W 24
`endif
`ifndef T_RAN_SATURATE
`define T_RAN_SATURATE 1
`endif

module tb_mac_core;
    parameter integer ARCH      = `T_RAN_ARCH;
    parameter integer ACC_W     = `T_RAN_ACC_W;
    parameter integer SATURATE  = `T_RAN_SATURATE;
    parameter integer GROUP_SIZE = 8;
    parameter integer PAGE_SIZE  = 32;
    parameter integer DATA_W     = 8;

    reg clk;
    reg rst_n;
    reg start;
    wire done;
    wire [15:0] cycle_count;
    wire [GROUP_SIZE*ACC_W-1:0] acc_flat;
    wire [GROUP_SIZE-1:0] overflow_flat;

    reg [PAGE_SIZE*DATA_W-1:0] x_flat;
    reg [GROUP_SIZE*PAGE_SIZE*DATA_W-1:0] w_flat;

    integer i;
    integer k;
    integer j;
    integer case_id;
    integer errors;
    integer xi;
    integer wi;
    integer prod;
    integer sum;
    integer exp_acc [0:GROUP_SIZE-1];
    integer exp_ovf [0:GROUP_SIZE-1];
    integer actual;
    integer expected_cycles;
    integer hi;
    integer lo;
    integer base;

    t_ran_mac_core #(
        .GROUP_SIZE(GROUP_SIZE),
        .PAGE_SIZE(PAGE_SIZE),
        .DATA_W(DATA_W),
        .ACC_W(ACC_W),
        .ARCH(ARCH),
        .SATURATE(SATURATE)
    ) dut (
        .clk(clk),
        .rst_n(rst_n),
        .start(start),
        .x_flat(x_flat),
        .w_flat(w_flat),
        .done(done),
        .cycle_count(cycle_count),
        .acc_flat(acc_flat),
        .overflow_flat(overflow_flat)
    );

    initial clk = 1'b0;
    always #5 clk = ~clk;

    task pack_vectors;
        input integer test_case;
        reg [7:0] xb;
        reg [7:0] wb;
        begin
            for (j = 0; j < PAGE_SIZE; j = j + 1) begin
                if (test_case == 1)
                    xb = 8'd127;
                else
                    xb = (j*37 + 11) & 8'hff;
                x_flat[j*DATA_W +: DATA_W] = xb;
            end

            for (k = 0; k < GROUP_SIZE; k = k + 1) begin
                for (j = 0; j < PAGE_SIZE; j = j + 1) begin
                    if (test_case == 1)
                        wb = 8'd127;
                    else
                        wb = ((k*31 + j*17 + 7) & 8'hff);
                    w_flat[(k*PAGE_SIZE+j)*DATA_W +: DATA_W] = wb;
                end
            end
        end
    endtask

    task compute_expected;
        input integer test_case;
        integer sign_bit;
        begin
            hi = (1 << (ACC_W-1)) - 1;
            lo = -(1 << (ACC_W-1));
            sign_bit = 1 << (ACC_W-1);

            for (k = 0; k < GROUP_SIZE; k = k + 1) begin
                exp_acc[k] = 0;
                exp_ovf[k] = 0;
            end

            if (ARCH == 0) begin
                // P256: all products are summed combinationally before the
                // page accumulator is updated. Overflow is judged at the
                // final page sum, not after every product.
                for (j = 0; j < PAGE_SIZE; j = j + 1) begin
                    for (k = 0; k < GROUP_SIZE; k = k + 1) begin
                        xi = $signed(x_flat[j*DATA_W +: DATA_W]);
                        wi = $signed(w_flat[(k*PAGE_SIZE+j)*DATA_W +: DATA_W]);
                        exp_acc[k] = exp_acc[k] + xi * wi;
                    end
                end

                for (k = 0; k < GROUP_SIZE; k = k + 1) begin
                    if ((exp_acc[k] > hi) || (exp_acc[k] < lo))
                        exp_ovf[k] = 1;

                    if (SATURATE) begin
                        if (exp_acc[k] > hi)
                            exp_acc[k] = hi;
                        else if (exp_acc[k] < lo)
                            exp_acc[k] = lo;
                    end else begin
                        while (exp_acc[k] >= sign_bit)
                            exp_acc[k] = exp_acc[k] - (1 << ACC_W);
                        while (exp_acc[k] < -sign_bit)
                            exp_acc[k] = exp_acc[k] + (1 << ACC_W);
                    end
                end
            end else begin
                // S8/S1: the accumulator register is updated after each
                // column/product, so intermediate overflow is observable.
                for (j = 0; j < PAGE_SIZE; j = j + 1) begin
                    for (k = 0; k < GROUP_SIZE; k = k + 1) begin
                        xi = $signed(x_flat[j*DATA_W +: DATA_W]);
                        wi = $signed(w_flat[(k*PAGE_SIZE+j)*DATA_W +: DATA_W]);
                        prod = xi * wi;
                        sum = exp_acc[k] + prod;

                        if ((sum > hi) || (sum < lo))
                            exp_ovf[k] = 1;

                        if (SATURATE) begin
                            if (sum > hi)
                                exp_acc[k] = hi;
                            else if (sum < lo)
                                exp_acc[k] = lo;
                            else
                                exp_acc[k] = sum;
                        end else begin
                            exp_acc[k] = sum;
                            if (exp_acc[k] >= sign_bit)
                                exp_acc[k] = exp_acc[k] - (1 << ACC_W);
                            if (exp_acc[k] < -sign_bit)
                                exp_acc[k] = exp_acc[k] + (1 << ACC_W);
                        end
                    end
                end
            end
        end
    endtask

    initial begin
        errors = 0;
        start = 1'b0;
        rst_n = 1'b0;
        x_flat = 0;
        w_flat = 0;

        repeat (3) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);

        if (ARCH == 0)
            expected_cycles = 1;
        else if (ARCH == 1)
            expected_cycles = PAGE_SIZE;
        else
            expected_cycles = GROUP_SIZE * PAGE_SIZE;

        for (case_id = 0; case_id < 2; case_id = case_id + 1) begin
            pack_vectors(case_id);
            compute_expected(case_id);

            @(posedge clk);
            start = 1'b1;
            @(posedge clk);
            start = 1'b0;

            wait (done == 1'b1);
            @(posedge clk);

            if (cycle_count != expected_cycles) begin
                $display("FAIL cycle count arch=%0d accw=%0d sat=%0d case=%0d got=%0d exp=%0d",
                    ARCH, ACC_W, SATURATE, case_id, cycle_count, expected_cycles);
                errors = errors + 1;
            end

            for (k = 0; k < GROUP_SIZE; k = k + 1) begin
                actual = $signed(acc_flat[k*ACC_W +: ACC_W]);
                if (actual != exp_acc[k]) begin
                    $display("FAIL acc arch=%0d accw=%0d sat=%0d case=%0d k=%0d got=%0d exp=%0d",
                        ARCH, ACC_W, SATURATE, case_id, k, actual, exp_acc[k]);
                    errors = errors + 1;
                end

                if (overflow_flat[k] != exp_ovf[k]) begin
                    $display("FAIL overflow arch=%0d accw=%0d sat=%0d case=%0d k=%0d got=%b exp=%0d",
                        ARCH, ACC_W, SATURATE, case_id, k, overflow_flat[k], exp_ovf[k]);
                    errors = errors + 1;
                end
            end
        end

        if (errors == 0) begin
            $display("RESULT PASS arch=%0d accw=%0d sat=%0d cycles=%0d cases=2",
                ARCH, ACC_W, SATURATE, expected_cycles);
        end else begin
            $display("RESULT FAIL arch=%0d accw=%0d sat=%0d errors=%0d",
                ARCH, ACC_W, SATURATE, errors);
            $finish(1);
        end

        $finish(0);
    end

endmodule

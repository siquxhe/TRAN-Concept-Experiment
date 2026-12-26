`timescale 1ns/1ps

// v0.3 operator regression: requantization, integer softmax, generic PRAC.

module tb_v03_operators;
    reg clk;
    reg rst_n;
    integer errors;

    // Requantization
    reg signed [23:0] req_acc;
    reg signed [31:0] req_scale;
    reg [7:0] req_shift;
    reg signed [7:0] req_zp;
    wire signed [7:0] req_y;
    wire req_ovf;

    t_ran_requant #(.ACC_W(24), .SCALE_W(32), .SHIFT_W(8), .ZP_W(8), .OUT_W(8)) req (
        .acc(req_acc), .scale(req_scale), .shift(req_shift),
        .zero_point(req_zp), .result(req_y), .overflow(req_ovf)
    );

    task check_req;
        input signed [23:0] acc;
        input signed [31:0] scale;
        input [7:0] shift;
        input signed [7:0] zp;
        input signed [7:0] exp_y;
        input exp_ovf;
        input [127:0] label;
        begin
            req_acc = acc;
            req_scale = scale;
            req_shift = shift;
            req_zp = zp;
            #1;
            if (req_y !== exp_y || req_ovf !== exp_ovf) begin
                $display("FAIL REQ %0s y=%0d exp=%0d ovf=%0d expovf=%0d",
                    label, req_y, exp_y, req_ovf, exp_ovf);
                errors = errors + 1;
            end
        end
    endtask

    // Softmax
    reg sm_start;
    reg [127:0] sm_x;
    wire [63:0] sm_y;
    wire sm_done;
    wire [15:0] sm_max;
    wire [31:0] sm_sum;
    wire [3:0] sm_state;

    t_ran_softmax8 sm (
        .clk(clk), .rst_n(rst_n), .start(sm_start), .x_flat(sm_x),
        .y_flat(sm_y), .done(sm_done), .max_logit(sm_max),
        .exp_sum(sm_sum), .state(sm_state)
    );

    task run_softmax;
        input [127:0] x;
        begin
            sm_x = x;
            @(posedge clk);
            sm_start = 1'b1;
            @(posedge clk);
            sm_start = 1'b0;
            wait (sm_done == 1'b1);
            @(posedge clk);
        end
    endtask

    task check_sm;
        input [2:0] lane;
        input [7:0] exp;
        input [127:0] label;
        begin
            if (sm_y[lane*8 +: 8] !== exp) begin
                $display("FAIL SM %0s lane=%0d got=%0d exp=%0d",
                    label, lane, sm_y[lane*8 +: 8], exp);
                errors = errors + 1;
            end
        end
    endtask

    // Generic PRAC shell
    reg prac_start;
    reg signed [31:0] prac_x;
    reg [63:0] prac_a;
    reg [63:0] prac_b;
    reg signed [31:0] prac_c;
    wire signed [31:0] prac_y;
    wire prac_done;
    wire prac_den0;
    wire prac_ovf;
    wire [3:0] prac_state;
    wire [7:0] prac_term;

    t_ran_prac_eval #(.TERMS(2), .COEF_W(32), .X_W(32), .ACC_W(64), .OUT_W(32)) prac (
        .clk(clk), .rst_n(rst_n), .start(prac_start), .x(prac_x),
        .a_flat(prac_a), .b_flat(prac_b), .c(prac_c),
        .y(prac_y), .done(prac_done), .den_zero(prac_den0),
        .overflow(prac_ovf), .state(prac_state), .term_idx(prac_term)
    );

    initial clk = 1'b0;
    always #5 clk = ~clk;

    initial begin
        errors = 0;
        rst_n = 1'b0;
        sm_start = 1'b0;
        prac_start = 1'b0;
        repeat (3) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);

        check_req(36, 256, 8, 0, 36, 1'b0, "scale256");
        check_req(36, 128, 7, 0, 36, 1'b0, "scale128");
        check_req(1, 384, 8, 0, 2, 1'b0, "half-round");
        check_req(200, 1, 0, 0, 127, 1'b1, "positive-saturate");
        check_req(-200, 1, 0, 0, -128, 1'b1, "negative-saturate");
        check_req(10, 256, 8, 10, 20, 1'b0, "zero-point");

        // Eight equal logits: each floor(255/8)=31.
        sm_x = {8{16'sd0}};
        run_softmax(sm_x);
        check_sm(0, 31, "equal0");
        check_sm(7, 31, "equal7");

        // Lane 0 is the unique maximum by 1. Q8 exp(-1/4)=199.
        // e0=256, e1..e7=199, sum=1649.
        sm_x = {{7{16'sd0}}, 16'sd1};
        run_softmax(sm_x);
        check_sm(0, 39, "max-lane");
        check_sm(1, 30, "other-lane");
        check_sm(7, 30, "last-lane");

        // y = 10 + 256/(1+1) + 128/(2+1) = 10+128+42 = 180.
        prac_x = 32'sd1;
        prac_a = {32'd128, 32'd256};
        prac_b = {32'd2,   32'd1};
        prac_c = 32'sd10;
        @(posedge clk);
        prac_start = 1'b1;
        @(posedge clk);
        prac_start = 1'b0;
        wait (prac_done == 1'b1);
        @(posedge clk);
        if (prac_y !== 32'sd180 || prac_den0 !== 1'b0 || prac_ovf !== 1'b0) begin
            $display("FAIL PRAC y=%0d den0=%0d ovf=%0d exp=180",
                prac_y, prac_den0, prac_ovf);
            errors = errors + 1;
        end

        if (errors == 0)
            $display("RESULT V03_OPERATORS_PASS");
        else
            $display("RESULT V03_OPERATORS_FAIL errors=%0d", errors);

        $finish(errors == 0 ? 0 : 1);
    end
endmodule

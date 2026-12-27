// T-RAN v1.2 load-session monitor.
//
// This module does not own the physical RAM write port.  It observes the
// accepted byte-write handshake for one model-loading target and checks:
//   * expected byte count;
//   * sequential address progression from BASE_ADDR;
//   * optional CRC32 over the received byte stream.
//
// A session is armed by the host with expected length/CRC.  A successful
// session is sticky until re-arm, abort, external reset, or soft reset.
// This is a functional load-session checker, not a full address-bitmap,
// ECC, secure-boot, or DMA engine.

`timescale 1ns/1ps

module t_ran_load_session #(
    parameter integer ADDR_W    = 12,
    parameter integer COUNT_W   = 16,
    parameter integer CRC_W     = 32
) (
    input  wire                    clk,
    input  wire                    rst_n,

    input  wire [ADDR_W-1:0]       base_addr,
    input  wire                    arm,
    input  wire                    abort,
    input  wire                    crc_enable,
    input  wire [COUNT_W-1:0]      expected_len,
    input  wire [CRC_W-1:0]        expected_crc,

    input  wire                    write_en,
    input  wire [ADDR_W-1:0]       write_addr,
    input  wire [7:0]              write_data,

    output reg                     active,
    output reg                     done,
    output reg                     done_pulse,
    output reg                     error,
    output reg                     error_pulse,
    output reg                     ready,
    output reg [7:0]               error_code,
    output reg [COUNT_W-1:0]       count,
    output reg [CRC_W-1:0]         crc_current,
    output reg [ADDR_W-1:0]        expected_addr,
    output reg [ADDR_W-1:0]        last_addr
);

    localparam [7:0] ERR_CRC    = 8'd9;
    localparam [7:0] ERR_ADDR   = 8'd10;
    localparam [7:0] ERR_LENGTH = 8'd11;
    localparam [7:0] ERR_ABORT  = 8'd12;

    function [CRC_W-1:0] crc32_byte;
        input [CRC_W-1:0] crc_in;
        input [7:0] data_in;
        integer i;
        reg [CRC_W-1:0] c;
        begin
            c = crc_in ^ {24'd0, data_in};
            for (i = 0; i < 8; i = i + 1) begin
                if (c[0])
                    c = (c >> 1) ^ 32'hEDB88320;
                else
                    c = c >> 1;
            end
            crc32_byte = c;
        end
    endfunction

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active <= 1'b0;
            done <= 1'b0;
            done_pulse <= 1'b0;
            error <= 1'b0;
            error_pulse <= 1'b0;
            ready <= 1'b0;
            error_code <= 8'd0;
            count <= {COUNT_W{1'b0}};
            crc_current <= {CRC_W{1'b0}};
            expected_addr <= base_addr;
            last_addr <= {ADDR_W{1'b0}};
        end else begin
            done_pulse <= 1'b0;
            error_pulse <= 1'b0;

            if (arm) begin
                active <= (expected_len != {COUNT_W{1'b0}});
                done <= 1'b0;
                error <= (expected_len == {COUNT_W{1'b0}});
                ready <= 1'b0;
                error_code <= (expected_len == {COUNT_W{1'b0}}) ? ERR_LENGTH : 8'd0;
                count <= {COUNT_W{1'b0}};
                crc_current <= 32'hFFFFFFFF;
                expected_addr <= base_addr;
                last_addr <= {ADDR_W{1'b0}};
                if (expected_len == {COUNT_W{1'b0}}) begin
                    done <= 1'b1;
                    done_pulse <= 1'b1;
                    error_pulse <= 1'b1;
                end
            end else if (abort && active) begin
                active <= 1'b0;
                done <= 1'b1;
                done_pulse <= 1'b1;
                error <= 1'b1;
                error_pulse <= 1'b1;
                ready <= 1'b0;
                error_code <= ERR_ABORT;
            end else if (active && write_en) begin
                last_addr <= write_addr;

                if (write_addr != expected_addr) begin
                    active <= 1'b0;
                    done <= 1'b1;
                    done_pulse <= 1'b1;
                    error <= 1'b1;
                    error_pulse <= 1'b1;
                    ready <= 1'b0;
                    error_code <= ERR_ADDR;
                end else begin
                    crc_current <= crc32_byte(crc_current, write_data);
                    expected_addr <= expected_addr + {{(ADDR_W-1){1'b0}}, 1'b1};
                    count <= count + {{(COUNT_W-1){1'b0}}, 1'b1};

                    if (count + {{(COUNT_W-1){1'b0}}, 1'b1} == expected_len) begin
                        active <= 1'b0;
                        done <= 1'b1;
                        done_pulse <= 1'b1;
                        crc_current <=
                            crc32_byte(crc_current, write_data) ^ 32'hFFFFFFFF;
                        if (crc_enable &&
                            ((crc32_byte(crc_current, write_data) ^
                              32'hFFFFFFFF) != expected_crc)) begin
                            error <= 1'b1;
                            error_pulse <= 1'b1;
                            ready <= 1'b0;
                            error_code <= ERR_CRC;
                        end else begin
                            error <= 1'b0;
                            ready <= 1'b1;
                            error_code <= 8'd0;
                        end
                    end
                end
            end
        end
    end

endmodule

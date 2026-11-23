// ============================================================================
// Testbench: tb_uart_tx
// Description: Verifies 3 Mbaud 8N1 UART TX & 4-Byte LoRa Symbol Telemetry
//              Framer at 27.0 MHz (exact 9 clocks/bit = 3.000 Mbaud).
// ============================================================================

`timescale 1ns / 1ps
`default_nettype none

module tb_uart_tx;

    localparam integer CLK_FREQ     = 27_000_000;
    localparam integer BAUD_RATE    = 3_000_000;
    localparam integer CLKS_PER_BIT = CLK_FREQ / BAUD_RATE; // 9
    localparam real    CLK_PERIOD   = 37.037;               // 27.0 MHz

    reg        clk;
    reg        rst_n;
    reg        sym_valid;
    reg  [6:0] sym_data;
    wire       busy;
    wire       uart_tx;

    reg  [7:0] rx_bytes [0:3];
    integer    err_cnt;

    initial begin
        clk = 1'b0;
        forever #(CLK_PERIOD / 2.0) clk = ~clk;
    end

    uart_symbol_framer #(
        .CLK_FREQ  (CLK_FREQ),
        .BAUD_RATE (BAUD_RATE)
    ) u_dut (
        .clk       (clk),
        .rst_n     (rst_n),
        .sym_valid (sym_valid),
        .sym_data  (sym_data),
        .busy      (busy),
        .uart_tx   (uart_tx)
    );

    // Software UART RX task sampling at mid-bit
    task recv_byte;
        output [7:0] data_out;
        integer b;
        begin
            // Wait for falling edge (start bit)
            @(negedge uart_tx);
            // Advance to middle of start bit
            repeat (CLKS_PER_BIT / 2) @(posedge clk);
            if (uart_tx !== 1'b0) begin
                $display("[-] Start bit framing error!");
                err_cnt = err_cnt + 1;
            end
            // Sample 8 data bits LSB first
            for (b = 0; b < 8; b = b + 1) begin
                repeat (CLKS_PER_BIT) @(posedge clk);
                data_out[b] = uart_tx;
            end
            // Verify stop bit
            repeat (CLKS_PER_BIT) @(posedge clk);
            if (uart_tx !== 1'b1) begin
                $display("[-] Stop bit framing error!");
                err_cnt = err_cnt + 1;
            end
        end
    endtask

    task send_and_verify_symbol;
        input [6:0] test_sym;
        reg [7:0] exp_chk;
        begin
            exp_chk = 8'hAA ^ 8'h55 ^ {1'b0, test_sym};
            fork
                begin
                    @(posedge clk);
                    sym_valid <= 1'b1;
                    sym_data  <= test_sym;
                    @(posedge clk);
                    sym_valid <= 1'b0;
                end
                begin
                    recv_byte(rx_bytes[0]);
                    recv_byte(rx_bytes[1]);
                    recv_byte(rx_bytes[2]);
                    recv_byte(rx_bytes[3]);
                end
            join

            $display("[+] Sent Sym=%0d -> RX Frame: %02X %02X %02X %02X (exp AA 55 %02X %02X)",
                     test_sym, rx_bytes[0], rx_bytes[1], rx_bytes[2], rx_bytes[3],
                     {1'b0, test_sym}, exp_chk);

            if (rx_bytes[0] !== 8'hAA || rx_bytes[1] !== 8'h55 ||
                rx_bytes[2] !== {1'b0, test_sym} || rx_bytes[3] !== exp_chk) begin
                $display("[-] Frame verification mismatch!");
                err_cnt = err_cnt + 1;
            end
            repeat (20) @(posedge clk);
        end
    endtask

    initial begin
        $dumpfile("tb_uart_tx.vcd");
        $dumpvars(0, tb_uart_tx);

        rst_n     = 1'b0;
        sym_valid = 1'b0;
        sym_data  = 7'd0;
        err_cnt   = 0;

        repeat (10) @(posedge clk);
        rst_n = 1'b1;
        repeat (5) @(posedge clk);

        $display("==========================================================");
        $display("[*] TB_UART_TX: 3 Mbaud 8N1 Telemetry Egress @ 27.0 MHz");
        $display("==========================================================");

        send_and_verify_symbol(7'd42);
        send_and_verify_symbol(7'd0);
        send_and_verify_symbol(7'd127);
        send_and_verify_symbol(7'd85);

        $display("----------------------------------------------------------");
        if (err_cnt == 0) begin
            $display("[*] STATUS: [ PASS ] ALL 3 MBAUD UART TELEMETRY FRAMES VERIFIED!");
        end else begin
            $display("[*] STATUS: [ FAIL ] %0d UART ERRORS", err_cnt);
            $fatal(1, "tb_uart_tx failed");
        end
        $display("----------------------------------------------------------");
        $finish;
    end

endmodule
`default_nettype wire

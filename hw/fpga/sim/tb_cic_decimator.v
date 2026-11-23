// ============================================================================
// Testbench: tb_cic_decimator
// Description: Verifies 3rd-Order CIC Decimator (N=3, M=1, R=16, 28-bit internal):
//   1. Exact Decimation Factor R=16 (output strobe count & spacing)
//   2. Unity DC Gain & Full-Scale Overflow Immunity (+32767 and -32768)
//   3. Frequency Response: Passband (50 kHz) vs Stopband Null (2.0 MHz = f_s/R)
// ============================================================================

`timescale 1ns / 1ps
`default_nettype none

module tb_cic_decimator;

    localparam integer CLK_PERIOD_NS = 31; // ~32 MHz
    localparam integer DEC_RATE      = 16;
    localparam real    PI            = 3.14159265358979323846;

    reg                clk_dsp;
    reg                rst_n;
    reg                in_valid;
    reg  signed [15:0] in_data;

    wire               out_valid;
    wire signed [15:0] out_data;

    integer out_count;
    integer cyc_count;
    integer last_out_cyc;
    integer spacing_errors;
    integer test_errors;

    real    pb_peak;
    real    sb_peak;
    real    atten_db;
    integer settled_skip;
    integer i;
    integer sample_val;

    initial begin
        clk_dsp = 1'b0;
        forever #(CLK_PERIOD_NS / 2.0) clk_dsp = ~clk_dsp;
    end

    cic_decimator #(
        .IN_WIDTH  (16),
        .DEC_RATE  (DEC_RATE),
        .ACC_WIDTH (28)
    ) u_dut (
        .clk_dsp   (clk_dsp),
        .rst_n     (rst_n),
        .in_valid  (in_valid),
        .in_data   (in_data),
        .out_valid (out_valid),
        .out_data  (out_data)
    );

    // Track cycle count and output strobe spacing
    always @(posedge clk_dsp) begin
        if (!rst_n) begin
            cyc_count      <= 0;
            out_count      <= 0;
            last_out_cyc   <= -1;
            spacing_errors <= 0;
        end else begin
            cyc_count <= cyc_count + 1;
            if (out_valid) begin
                if (last_out_cyc >= 0 && (cyc_count - last_out_cyc) != DEC_RATE) begin
                    spacing_errors <= spacing_errors + 1;
                end
                last_out_cyc <= cyc_count;
                out_count    <= out_count + 1;
            end
        end
    end

    task reset_dut;
        begin
            rst_n    = 1'b0;
            in_valid = 1'b0;
            in_data  = 16'sd0;
            repeat (5) @(posedge clk_dsp);
            rst_n = 1'b1;
            repeat (2) @(posedge clk_dsp);
        end
    endtask

    initial begin
        $dumpfile("tb_cic_decimator.vcd");
        $dumpvars(0, tb_cic_decimator);

        test_errors = 0;

        $display("==========================================================");
        $display("[*] TB_CIC_DECIMATOR: 3rd-Order CIC (N=3, M=1, R=16, 28b)");
        $display("==========================================================");

        // --------------------------------------------------------------------
        // Test 1: Decimation Factor R=16 & Full-Scale Positive DC (+32767)
        // --------------------------------------------------------------------
        reset_dut();
        for (i = 0; i < 512; i = i + 1) begin
            @(posedge clk_dsp);
            in_valid <= 1'b1;
            in_data  <= 16'sd32767;
        end
        @(posedge clk_dsp);
        in_valid <= 1'b0;
        repeat (10) @(posedge clk_dsp);

        $display("[Test 1] +FS DC (+32767): out_count=%0d (exp 32), spacing_err=%0d, final=%0d",
                 out_count, spacing_errors, out_data);
        if (out_count != 32 || spacing_errors != 0 || out_data != 16'sd32767) begin
            $display("[-] FAIL Test 1 (+FS DC)");
            test_errors = test_errors + 1;
        end

        // --------------------------------------------------------------------
        // Test 2: Full-Scale Negative DC (-32768) Overflow Immunity
        // --------------------------------------------------------------------
        reset_dut();
        for (i = 0; i < 512; i = i + 1) begin
            @(posedge clk_dsp);
            in_valid <= 1'b1;
            in_data  <= -16'sd32768;
        end
        @(posedge clk_dsp);
        in_valid <= 1'b0;
        repeat (10) @(posedge clk_dsp);

        $display("[Test 2] -FS DC (-32768): out_count=%0d (exp 32), final=%0d",
                 out_count, out_data);
        if (out_count != 32 || out_data != -16'sd32768) begin
            $display("[-] FAIL Test 2 (-FS DC)");
            test_errors = test_errors + 1;
        end

        // --------------------------------------------------------------------
        // Test 3A: Passband Tone Response (50 kHz @ 32 MSPS, Amp = 20000)
        // --------------------------------------------------------------------
        reset_dut();
        pb_peak = 0.0;
        settled_skip = 0;
        for (i = 0; i < 4096; i = i + 1) begin
            sample_val = $rtoi(20000.0 * $sin(2.0 * PI * 50000.0 * i / 32000000.0));
            @(posedge clk_dsp);
            in_valid <= 1'b1;
            in_data  <= sample_val[15:0];
            if (out_valid) begin
                settled_skip = settled_skip + 1;
                if (settled_skip > 8) begin
                    if ($itor(out_data) > pb_peak)  pb_peak = $itor(out_data);
                    if (-$itor(out_data) > pb_peak) pb_peak = -$itor(out_data);
                end
            end
        end
        @(posedge clk_dsp);
        in_valid <= 1'b0;
        repeat (10) @(posedge clk_dsp);

        // --------------------------------------------------------------------
        // Test 3B: Stopband Null Response (2.0 MHz = f_s/R @ 32 MSPS, Amp = 20000)
        // --------------------------------------------------------------------
        reset_dut();
        sb_peak = 0.0;
        settled_skip = 0;
        for (i = 0; i < 2048; i = i + 1) begin
            sample_val = $rtoi(20000.0 * $sin(2.0 * PI * 2000000.0 * i / 32000000.0));
            @(posedge clk_dsp);
            in_valid <= 1'b1;
            in_data  <= sample_val[15:0];
            if (out_valid) begin
                settled_skip = settled_skip + 1;
                if (settled_skip > 8) begin
                    if ($itor(out_data) > sb_peak)  sb_peak = $itor(out_data);
                    if (-$itor(out_data) > sb_peak) sb_peak = -$itor(out_data);
                end
            end
        end
        @(posedge clk_dsp);
        in_valid <= 1'b0;
        repeat (10) @(posedge clk_dsp);

        if (sb_peak < 1.0)
            atten_db = 86.0; // >86 dB (below 1 LSB quantization floor)
        else
            atten_db = 20.0 * $log10(pb_peak / sb_peak);

        $display("[Test 3] Freq Response: Passband(50kHz) Peak=%0.1f | Stopband(2MHz) Peak=%0.1f | Rejection=%0.1f dB",
                 pb_peak, sb_peak, atten_db);
        if (pb_peak < 18000.0 || atten_db < 40.0) begin
            $display("[-] FAIL Test 3 (Frequency Response)");
            test_errors = test_errors + 1;
        end

        $display("----------------------------------------------------------");
        if (test_errors == 0) begin
            $display("[*] STATUS: [ PASS ] ALL CIC DECIMATOR TESTS PASSED!");
        end else begin
            $display("[*] STATUS: [ FAIL ] %0d TESTS FAILED", test_errors);
            $fatal(1, "tb_cic_decimator failed");
        end
        $display("----------------------------------------------------------");
        $finish;
    end

endmodule
`default_nettype wire

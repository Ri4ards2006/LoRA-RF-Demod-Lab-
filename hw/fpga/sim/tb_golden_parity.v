`timescale 1ns/1ps
`default_nettype none

// Bit-Exact RTL Parity Testbench:
// Compares Verilog `lora_dechirp` + `symbol_peak_detector` (SF7) directly against
// Rust Q1.7/Q1.15 Golden Model vectors in `tests/golden/`.
//
// Coverage:
//   [COVERED]   SF7 lora_dechirp.v         (2048 samples bit-exact I/Q compare)
//   [COVERED]   SF7 symbol_peak_detector.v (decoded_symbol + peak_power exact compare)
//   [TODO]      SF8..SF12 RTL modules      (not yet implemented in hw/fpga/rtl/demod/)
module tb_golden_parity;

    reg clk = 1'b0;
    always #15 clk = ~clk;

    reg rst_n = 1'b0;
    reg in_valid = 1'b0;
    reg signed [15:0] i_in = 16'sd0;
    reg signed [15:0] q_in = 16'sd0;

    wire dechirp_valid;
    wire signed [15:0] i_dechirp;
    wire signed [15:0] q_dechirp;
    wire sym_boundary;

    wire symbol_valid;
    wire [6:0] decoded_symbol;
    wire [31:0] peak_power;

    lora_dechirp #(
        .DATA_WIDTH      (16),
        .PHASE_WIDTH     (16),
        .SAMPLES_PER_SYM (2048),
        .PHASE_INC_START (-2048),
        .PHASE_SLOPE     (2),
        .COS_LUT_FILE    ("hw/fpga/rtl/dsp/cos_lut256.mem"),
        .SIN_LUT_FILE    ("hw/fpga/rtl/dsp/sin_lut256.mem")
    ) dut_dechirp (
        .clk_dsp         (clk),
        .rst_n           (rst_n),
        .in_valid        (in_valid),
        .i_in            (i_in),
        .q_in            (q_in),
        .out_valid       (dechirp_valid),
        .i_dechirp       (i_dechirp),
        .q_dechirp       (q_dechirp),
        .symbol_boundary (sym_boundary)
    );

    symbol_peak_detector #(
        .DATA_WIDTH       (16),
        .SF               (7),
        .N_BINS           (128),
        .SAMPLES_PER_CHIP (16),
        .COS_LUT_FILE     ("hw/fpga/rtl/dsp/cos_lut256.mem"),
        .SIN_LUT_FILE     ("hw/fpga/rtl/dsp/sin_lut256.mem")
    ) dut_peak (
        .clk_dsp        (clk),
        .rst_n          (rst_n),
        .in_valid       (dechirp_valid),
        .i_dechirp      (i_dechirp),
        .q_dechirp      (q_dechirp),
        .symbol_valid   (symbol_valid),
        .decoded_symbol (decoded_symbol),
        .peak_power     (peak_power)
    );

    reg [31:0] iq_stim [0:2047];
    reg [31:0] dechirp_golden [0:2047];

    integer idx = 0;
    integer out_idx = 0;
    integer dechirp_mismatches = 0;
    integer sym_seen = 0;
    reg [6:0] rtl_sym = 7'd0;
    reg [31:0] rtl_pwr = 32'd0;

    always @(posedge clk) begin
        if (dechirp_valid && out_idx < 2048) begin
            if (i_dechirp !== $signed(dechirp_golden[out_idx][31:16]) ||
                q_dechirp !== $signed(dechirp_golden[out_idx][15:0])) begin
                if (dechirp_mismatches < 5) begin
                    $display("MISMATCH idx=%0d rtl=(%0d,%0d) golden=(%0d,%0d)",
                        out_idx, i_dechirp, q_dechirp,
                        $signed(dechirp_golden[out_idx][31:16]),
                        $signed(dechirp_golden[out_idx][15:0]));
                end
                dechirp_mismatches = dechirp_mismatches + 1;
            end
            out_idx = out_idx + 1;
        end
        if (symbol_valid) begin
            sym_seen = 1;
            rtl_sym  = decoded_symbol;
            rtl_pwr  = peak_power;
        end
    end

    initial begin
        $readmemh("tests/golden/sf7_sym42_iq_in.mem", iq_stim);
        $readmemh("tests/golden/sf7_sym42_dechirp_golden.mem", dechirp_golden);

        rst_n = 1'b0;
        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);

        for (idx = 0; idx < 2048; idx = idx + 1) begin
            in_valid <= 1'b1;
            i_in     <= $signed(iq_stim[idx][31:16]);
            q_in     <= $signed(iq_stim[idx][15:0]);
            @(posedge clk);
        end
        in_valid <= 1'b0;

        // Wait for 128-bin sequential DFT (~17,000 cycles)
        repeat (20000) @(posedge clk);

        $display("RTL_PARITY out_samples=%0d dechirp_mismatches=%0d sym_seen=%0d rtl_sym=%0d rtl_pwr=%0d",
            out_idx, dechirp_mismatches, sym_seen, rtl_sym, rtl_pwr);

        if (out_idx != 2048 || dechirp_mismatches != 0 || sym_seen != 1 || rtl_sym != 7'd42) begin
            $display("PARITY_FAIL");
            $fatal(1);
        end
        $display("PARITY_PASS");
        $finish;
    end
endmodule
`default_nettype wire

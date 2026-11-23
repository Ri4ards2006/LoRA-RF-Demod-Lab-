// ============================================================================
// Testbench: tb_nco_mixer
// Description: Verifies Quarter-Wave 16-bit NCO + Pipelined Quadrature Mixer
//              at 32 MHz against Python-generated golden .mem stimulus/outputs.
// ============================================================================

`timescale 1ns / 1ps
`default_nettype none

module tb_nco_mixer;

    localparam integer CLK_PERIOD_NS = 31;    // ~32.26 MHz (32 MHz target)
    localparam integer NUM_SAMPLES   = 512;
    localparam [15:0]  PHASE_INC     = 16'h1800; // 3.0 MHz IF @ 32.0 MSPS

    reg               clk_dsp;
    reg               rst_n;
    reg               sample_valid;
    reg  signed [7:0] adc_sample;

    wire              iq_valid;
    wire signed [15:0] i_out;
    wire signed [15:0] q_out;

    reg [7:0]  stim_mem   [0:NUM_SAMPLES-1];
    reg [15:0] gold_i_mem [0:NUM_SAMPLES-1];
    reg [15:0] gold_q_mem [0:NUM_SAMPLES-1];

    integer tx_idx;
    integer rx_idx;
    integer err_cnt;

    initial begin
        clk_dsp = 1'b0;
        forever #(CLK_PERIOD_NS / 2.0) clk_dsp = ~clk_dsp;
    end

    nco_quad_mixer #(
        .PHASE_WIDTH   (16),
        .DATA_IN_WIDTH (8),
        .DATA_OUT_WIDTH(16)
    ) u_dut (
        .clk_dsp      (clk_dsp),
        .rst_n        (rst_n),
        .sample_valid (sample_valid),
        .adc_sample   (adc_sample),
        .phase_inc    (PHASE_INC),
        .iq_valid     (iq_valid),
        .i_out        (i_out),
        .q_out        (q_out)
    );

    initial begin
        $dumpfile("tb_nco_mixer.vcd");
        $dumpvars(0, tb_nco_mixer);

        $readmemh("nco_mixer_stim.mem",   stim_mem);
        $readmemh("nco_mixer_gold_i.mem", gold_i_mem);
        $readmemh("nco_mixer_gold_q.mem", gold_q_mem);

        rst_n        = 1'b0;
        sample_valid = 1'b0;
        adc_sample   = 8'sd0;
        tx_idx       = 0;
        rx_idx       = 0;
        err_cnt      = 0;

        repeat (5) @(posedge clk_dsp);
        rst_n = 1'b1;
        repeat (2) @(posedge clk_dsp);

        $display("==========================================================");
        $display("[*] TB_NCO_MIXER: Quarter-Wave 16-bit NCO & Mixer @ 32 MHz");
        $display("[*] Streaming %0d stimulus samples (f_IF=3.0 MHz)...", NUM_SAMPLES);
        $display("==========================================================");

        for (tx_idx = 0; tx_idx < NUM_SAMPLES; tx_idx = tx_idx + 1) begin
            @(posedge clk_dsp);
            sample_valid <= 1'b1;
            adc_sample   <= $signed(stim_mem[tx_idx]);
        end

        @(posedge clk_dsp);
        sample_valid <= 1'b0;
        adc_sample   <= 8'sd0;

        repeat (20) @(posedge clk_dsp);

        $display("----------------------------------------------------------");
        $display("[*] Samples Checked : %0d / %0d", rx_idx, NUM_SAMPLES);
        $display("[*] Mismatches      : %0d", err_cnt);
        if (rx_idx == NUM_SAMPLES && err_cnt == 0) begin
            $display("[*] STATUS: [ PASS ] BIT-EXACT I/Q MATCH (0 LSB ERROR)");
        end else begin
            $display("[*] STATUS: [ FAIL ] NCO MIXER VERIFICATION FAILED");
            $fatal(1, "tb_nco_mixer failed with %0d errors (checked %0d)", err_cnt, rx_idx);
        end
        $display("----------------------------------------------------------");
        $finish;
    end

    always @(posedge clk_dsp) begin
        if (rst_n && iq_valid) begin
            if (rx_idx < NUM_SAMPLES) begin
                if (i_out !== $signed(gold_i_mem[rx_idx]) || q_out !== $signed(gold_q_mem[rx_idx])) begin
                    if (err_cnt < 10) begin
                        $display("[-] MISMATCH @ idx=%0d: got I=%0d Q=%0d | exp I=%0d Q=%0d",
                                 rx_idx, i_out, q_out,
                                 $signed(gold_i_mem[rx_idx]), $signed(gold_q_mem[rx_idx]));
                    end
                    err_cnt <= err_cnt + 1;
                end
            end else begin
                $display("[-] EXTRA OUTPUT STROBE @ rx_idx=%0d", rx_idx);
                err_cnt <= err_cnt + 1;
            end
            rx_idx <= rx_idx + 1;
        end
    end

endmodule
`default_nettype wire

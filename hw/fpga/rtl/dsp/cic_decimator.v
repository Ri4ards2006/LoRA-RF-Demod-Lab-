// ============================================================================
// Module: cic_decimator
// Description: Fully Synthesizable 3rd-Order CIC Decimation Filter
//              (Order N=3, Differential Delay M=1, Decimation Rate R=16)
//
// Mathematical Bit-Growth (Hogenauer 1981):
//   B_growth = ceil(N * log2(R * M)) = ceil(3 * log2(16 * 1)) = 12 bits
//   ACC_WIDTH = IN_WIDTH + B_growth = 16 + 12 = 28 bits
//   DC Gain   = (R * M)^N = 16^3 = 4096 = 2^12
//
// Architecture (Pipelined for >=32 MHz timing closure on Gowin GW1NR-9C):
//   - 3-stage 28-bit cascaded integrators running at full input rate f_s (32 MSPS)
//   - Rate decimation strobe counter (divide by R=16 -> 2 MSPS)
//   - 3-stage 28-bit pipelined comb differentiators (1 clock cycle per stage)
//   - Overflow-safe half-up rounding & right-shift by 12 bits for unity DC gain
//
// Target: Gowin GW1NR-9C (Sipeed Tang Nano 9K)
// ============================================================================

`default_nettype none

module cic_decimator #(
    parameter integer IN_WIDTH  = 16,
    parameter integer DEC_RATE  = 16,             // Decimation factor R
    parameter integer ACC_WIDTH = IN_WIDTH + 12   // 28-bit internal width (16 + 3*log2(16))
)(
    input  wire                       clk_dsp,    // Fast DSP Clock (32 MHz / 27 MHz)
    input  wire                       rst_n,      // Active-low reset
    input  wire                       in_valid,   // Input sample strobe (32 MSPS)
    input  wire signed [IN_WIDTH-1:0] in_data,    // High-rate signed input (I or Q)

    output reg                        out_valid,  // Decimated sample strobe (2 MSPS)
    output reg  signed [IN_WIDTH-1:0] out_data    // Unity-gain rounded 16-bit signed output
);

    localparam integer SHIFT = ACC_WIDTH - IN_WIDTH; // 12 bits for N=3, R=16
    localparam signed [IN_WIDTH-1:0] MAX_POS = {1'b0, {(IN_WIDTH-1){1'b1}}};

    // ------------------------------------------------------------------------
    // 1. 3-Stage Integrator Section (Running at High Sample Rate f_s)
    //    2's complement modular arithmetic guarantees exact reconstruction in
    //    the comb section as long as ACC_WIDTH >= IN_WIDTH + N*log2(R*M).
    // ------------------------------------------------------------------------
    wire signed [ACC_WIDTH-1:0] in_ext = {{SHIFT{in_data[IN_WIDTH-1]}}, in_data};

    reg signed [ACC_WIDTH-1:0] itg_1;
    reg signed [ACC_WIDTH-1:0] itg_2;
    reg signed [ACC_WIDTH-1:0] itg_3;

    always @(posedge clk_dsp or negedge rst_n) begin
        if (!rst_n) begin
            itg_1 <= {ACC_WIDTH{1'b0}};
            itg_2 <= {ACC_WIDTH{1'b0}};
            itg_3 <= {ACC_WIDTH{1'b0}};
        end else if (in_valid) begin
            itg_1 <= itg_1 + in_ext;
            itg_2 <= itg_2 + itg_1;
            itg_3 <= itg_3 + itg_2;
        end
    end

    // ------------------------------------------------------------------------
    // 2. Rate Decimation Strobe Generator (Divide by R = 16)
    // ------------------------------------------------------------------------
    reg [4:0] dec_counter;
    reg       comb_en_1;
    reg signed [ACC_WIDTH-1:0] comb_in_reg;

    always @(posedge clk_dsp or negedge rst_n) begin
        if (!rst_n) begin
            dec_counter <= 5'd0;
            comb_en_1   <= 1'b0;
            comb_in_reg <= {ACC_WIDTH{1'b0}};
        end else if (in_valid) begin
            if (dec_counter == (DEC_RATE - 1)) begin
                dec_counter <= 5'd0;
                comb_en_1   <= 1'b1;
                comb_in_reg <= itg_3;
            end else begin
                dec_counter <= dec_counter + 1'b1;
                comb_en_1   <= 1'b0;
            end
        end else begin
            comb_en_1 <= 1'b0;
        end
    end

    // ------------------------------------------------------------------------
    // 3. 3-Stage Pipelined Comb Differentiators (1 Fast Clock per Stage)
    //    Each stage performs one 28-bit registered subtraction for clean timing.
    // ------------------------------------------------------------------------
    reg signed [ACC_WIDTH-1:0] comb_1_d, comb_2_d, comb_3_d;
    reg signed [ACC_WIDTH-1:0] diff_1,   diff_2,   diff_3;
    reg                        comb_en_2, comb_en_3, comb_en_4;

    always @(posedge clk_dsp or negedge rst_n) begin
        if (!rst_n) begin
            comb_1_d  <= {ACC_WIDTH{1'b0}};
            comb_2_d  <= {ACC_WIDTH{1'b0}};
            comb_3_d  <= {ACC_WIDTH{1'b0}};
            diff_1    <= {ACC_WIDTH{1'b0}};
            diff_2    <= {ACC_WIDTH{1'b0}};
            diff_3    <= {ACC_WIDTH{1'b0}};
            comb_en_2 <= 1'b0;
            comb_en_3 <= 1'b0;
            comb_en_4 <= 1'b0;
        end else begin
            // Comb Stage 1
            if (comb_en_1) begin
                diff_1   <= comb_in_reg - comb_1_d;
                comb_1_d <= comb_in_reg;
            end
            comb_en_2 <= comb_en_1;

            // Comb Stage 2
            if (comb_en_2) begin
                diff_2   <= diff_1 - comb_2_d;
                comb_2_d <= diff_1;
            end
            comb_en_3 <= comb_en_2;

            // Comb Stage 3
            if (comb_en_3) begin
                diff_3   <= diff_2 - comb_3_d;
                comb_3_d <= diff_2;
            end
            comb_en_4 <= comb_en_3;
        end
    end

    // ------------------------------------------------------------------------
    // 4. Unity-Gain Output Scaling with Overflow-Safe Half-Up Rounding
    //    Divide by 2^12 = 4096 (exact DC gain normalization)
    // ------------------------------------------------------------------------
    wire signed [IN_WIDTH-1:0] trunc_out = diff_3[ACC_WIDTH-1 : SHIFT];
    wire                       round_bit = (SHIFT > 0) ? diff_3[SHIFT-1] : 1'b0;

    always @(posedge clk_dsp or negedge rst_n) begin
        if (!rst_n) begin
            out_data  <= {IN_WIDTH{1'b0}};
            out_valid <= 1'b0;
        end else begin
            if (comb_en_4) begin
                if (round_bit && (trunc_out != MAX_POS)) begin
                    out_data <= trunc_out + 1'sb1;
                end else begin
                    out_data <= trunc_out;
                end
            end
            out_valid <= comb_en_4;
        end
    end

endmodule
`default_nettype wire

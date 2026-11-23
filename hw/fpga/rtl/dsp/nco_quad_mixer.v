// ============================================================================
// Module: nco_quad_mixer
// Description: Pipelined Direct Digital Downconverter (16-bit NCO + Quadrature Mixer)
//              Uses a single 64-entry Quarter-Wave Sine LUT (Q1.7) with quadrant
//              symmetry mapping for both cos(theta) and -sin(theta) -> 8x ROM
//              reduction vs dual 256-entry tables, zero BSRAM usage on GW1NR-9C.
//
// Formula: I[n] =  x[n] * cos(theta[n])
//          Q[n] = -x[n] * sin(theta[n])
//
// Pipeline (3 cycles latency from sample_valid to iq_valid):
//   Stage 0: 16-bit Phase Accumulator
//   Stage 1: Quarter-Wave Quadrant Decode & Mirror Addressing
//   Stage 2: Registered Quarter-Wave LUT Lookup & Sign/Peak Reconstruction
//   Stage 3: Registered Signed DSP Multipliers (Gowin MULT18X18 inference)
//
// Target: Gowin GW1NR-9C (Sipeed Tang Nano 9K) @ >=32 MHz
// ============================================================================

`default_nettype none

module nco_quad_mixer #(
    parameter integer PHASE_WIDTH    = 16,
    parameter integer DATA_IN_WIDTH  = 8,
    parameter integer DATA_OUT_WIDTH = 16,
    parameter         COS_LUT_FILE   = "cos_lut256.mem", // Retained for interface compatibility
    parameter         SIN_LUT_FILE   = "sin_lut256.mem"  // Retained for interface compatibility
)(
    input  wire                             clk_dsp,       // DSP Processing Clock (>=32 MHz)
    input  wire                             rst_n,         // Active-low reset
    input  wire                             sample_valid,  // Strobe for incoming ADC sample
    input  wire signed [DATA_IN_WIDTH-1:0]  adc_sample,    // Signed input sample x[n]
    input  wire [PHASE_WIDTH-1:0]           phase_inc,     // Tuning word: (f_IF / f_sample) * 2^16

    output reg                              iq_valid,      // IQ output valid strobe
    output reg  signed [DATA_OUT_WIDTH-1:0] i_out,         // In-phase baseband component
    output reg  signed [DATA_OUT_WIDTH-1:0] q_out          // Quadrature baseband component
);

    // ------------------------------------------------------------------------
    // Quarter-Wave Sine LUT Function: 64 entries for theta in [0, pi/2)
    // Q1.7 unsigned magnitude: round(127 * sin(2*pi * idx / 256))
    // Synthesizes cleanly into Gowin LUT4/MUX2 fabric without BSRAMs.
    // ------------------------------------------------------------------------
    function [7:0] qwave_sin_mag;
        input [5:0] idx;
        begin
            case (idx)
                6'd0:  qwave_sin_mag = 8'd0;
                6'd1:  qwave_sin_mag = 8'd3;
                6'd2:  qwave_sin_mag = 8'd6;
                6'd3:  qwave_sin_mag = 8'd9;
                6'd4:  qwave_sin_mag = 8'd12;
                6'd5:  qwave_sin_mag = 8'd16;
                6'd6:  qwave_sin_mag = 8'd19;
                6'd7:  qwave_sin_mag = 8'd22;
                6'd8:  qwave_sin_mag = 8'd25;
                6'd9:  qwave_sin_mag = 8'd28;
                6'd10: qwave_sin_mag = 8'd31;
                6'd11: qwave_sin_mag = 8'd34;
                6'd12: qwave_sin_mag = 8'd37;
                6'd13: qwave_sin_mag = 8'd40;
                6'd14: qwave_sin_mag = 8'd43;
                6'd15: qwave_sin_mag = 8'd46;
                6'd16: qwave_sin_mag = 8'd49;
                6'd17: qwave_sin_mag = 8'd51;
                6'd18: qwave_sin_mag = 8'd54;
                6'd19: qwave_sin_mag = 8'd57;
                6'd20: qwave_sin_mag = 8'd60;
                6'd21: qwave_sin_mag = 8'd63;
                6'd22: qwave_sin_mag = 8'd65;
                6'd23: qwave_sin_mag = 8'd68;
                6'd24: qwave_sin_mag = 8'd71;
                6'd25: qwave_sin_mag = 8'd73;
                6'd26: qwave_sin_mag = 8'd76;
                6'd27: qwave_sin_mag = 8'd78;
                6'd28: qwave_sin_mag = 8'd81;
                6'd29: qwave_sin_mag = 8'd83;
                6'd30: qwave_sin_mag = 8'd85;
                6'd31: qwave_sin_mag = 8'd88;
                6'd32: qwave_sin_mag = 8'd90;
                6'd33: qwave_sin_mag = 8'd92;
                6'd34: qwave_sin_mag = 8'd94;
                6'd35: qwave_sin_mag = 8'd96;
                6'd36: qwave_sin_mag = 8'd98;
                6'd37: qwave_sin_mag = 8'd100;
                6'd38: qwave_sin_mag = 8'd102;
                6'd39: qwave_sin_mag = 8'd104;
                6'd40: qwave_sin_mag = 8'd106;
                6'd41: qwave_sin_mag = 8'd107;
                6'd42: qwave_sin_mag = 8'd109;
                6'd43: qwave_sin_mag = 8'd110;
                6'd44: qwave_sin_mag = 8'd112;
                6'd45: qwave_sin_mag = 8'd113;
                6'd46: qwave_sin_mag = 8'd115;
                6'd47: qwave_sin_mag = 8'd116;
                6'd48: qwave_sin_mag = 8'd117;
                6'd49: qwave_sin_mag = 8'd118;
                6'd50: qwave_sin_mag = 8'd119;
                6'd51: qwave_sin_mag = 8'd120;
                6'd52: qwave_sin_mag = 8'd121;
                6'd53: qwave_sin_mag = 8'd122;
                6'd54: qwave_sin_mag = 8'd123;
                6'd55: qwave_sin_mag = 8'd124;
                6'd56: qwave_sin_mag = 8'd125;
                6'd57: qwave_sin_mag = 8'd125;
                6'd58: qwave_sin_mag = 8'd126;
                6'd59: qwave_sin_mag = 8'd126;
                6'd60: qwave_sin_mag = 8'd126;
                6'd61: qwave_sin_mag = 8'd127;
                6'd62: qwave_sin_mag = 8'd127;
                6'd63: qwave_sin_mag = 8'd127;
                default: qwave_sin_mag = 8'd0;
            endcase
        end
    endfunction

    // ------------------------------------------------------------------------
    // Stage 0: 16-Bit Phase Accumulator
    // ------------------------------------------------------------------------
    reg [PHASE_WIDTH-1:0] phase_acc;

    always @(posedge clk_dsp or negedge rst_n) begin
        if (!rst_n) begin
            phase_acc <= {PHASE_WIDTH{1'b0}};
        end else if (sample_valid) begin
            phase_acc <= phase_acc + phase_inc;
        end
    end

    // ------------------------------------------------------------------------
    // Stage 1: Quadrant Symmetry Decode & Quarter-Wave Address Generation
    //   sin(theta): quad = phase_acc[15:14], idx = phase_acc[13:8]
    //   cos(theta) = sin(theta + pi/2): cos_quad = quad + 2'd1, same idx
    //   For odd quadrants (Q2, Q4):
    //     if idx == 0 -> exact peak (127), else mirror address = 64 - idx = -idx
    // ------------------------------------------------------------------------
    wire [1:0] sin_quad_w   = phase_acc[PHASE_WIDTH-1 : PHASE_WIDTH-2];
    wire [1:0] cos_quad_w   = sin_quad_w + 2'd1;
    wire [5:0] phase_idx_w  = phase_acc[PHASE_WIDTH-3 : PHASE_WIDTH-8];
    wire [5:0] mirror_idx_w = 6'd0 - phase_idx_w; // 64 - idx in 6-bit unsigned mod-64
    wire       idx_is_zero  = (phase_idx_w == 6'd0);

    reg [5:0]                       r_sin_addr;
    reg [5:0]                       r_cos_addr;
    reg                             r_sin_peak;
    reg                             r_cos_peak;
    reg                             r_neg_sin_sign; // Pre-inverted sign for -sin(theta)
    reg                             r_cos_sign;
    reg signed [DATA_IN_WIDTH-1:0]  r_sample_d1;
    reg                             r_valid_d1;

    always @(posedge clk_dsp or negedge rst_n) begin
        if (!rst_n) begin
            r_sin_addr     <= 6'd0;
            r_cos_addr     <= 6'd0;
            r_sin_peak     <= 1'b0;
            r_cos_peak     <= 1'b0;
            r_neg_sin_sign <= 1'b0;
            r_cos_sign     <= 1'b0;
            r_sample_d1    <= {DATA_IN_WIDTH{1'b0}};
            r_valid_d1     <= 1'b0;
        end else begin
            if (sample_valid) begin
                // Sine addressing (negated for -sin downconversion: flip MSB of quad)
                r_sin_addr     <= sin_quad_w[0] ? mirror_idx_w : phase_idx_w;
                r_sin_peak     <= sin_quad_w[0] & idx_is_zero;
                r_neg_sin_sign <= ~sin_quad_w[1]; // Q1/Q2 -> negative (-sin), Q3/Q4 -> positive

                // Cosine addressing
                r_cos_addr     <= cos_quad_w[0] ? mirror_idx_w : phase_idx_w;
                r_cos_peak     <= cos_quad_w[0] & idx_is_zero;
                r_cos_sign     <= cos_quad_w[1];  // Q3/Q4 of shifted phase -> negative

                r_sample_d1    <= adc_sample;
            end
            r_valid_d1 <= sample_valid;
        end
    end

    // ------------------------------------------------------------------------
    // Stage 2: Registered Quarter-Wave LUT Read & Signed Q1.7 Reconstruction
    // ------------------------------------------------------------------------
    wire [7:0] raw_sin_mag = r_sin_peak ? 8'd127 : qwave_sin_mag(r_sin_addr);
    wire [7:0] raw_cos_mag = r_cos_peak ? 8'd127 : qwave_sin_mag(r_cos_addr);

    reg signed [7:0]                r_cos_d2;
    reg signed [7:0]                r_neg_sin_d2;
    reg signed [DATA_IN_WIDTH-1:0]  r_sample_d2;
    reg                             r_valid_d2;

    always @(posedge clk_dsp or negedge rst_n) begin
        if (!rst_n) begin
            r_cos_d2     <= 8'sd0;
            r_neg_sin_d2 <= 8'sd0;
            r_sample_d2  <= {DATA_IN_WIDTH{1'b0}};
            r_valid_d2   <= 1'b0;
        end else begin
            if (r_valid_d1) begin
                r_cos_d2     <= r_cos_sign     ? -$signed(raw_cos_mag) : $signed(raw_cos_mag);
                r_neg_sin_d2 <= r_neg_sin_sign ? -$signed(raw_sin_mag) : $signed(raw_sin_mag);
                r_sample_d2  <= r_sample_d1;
            end
            r_valid_d2 <= r_valid_d1;
        end
    end

    // ------------------------------------------------------------------------
    // Stage 3: Registered DSP Quadrature Multipliers (Pure MULT18X18 mapping)
    //   I[n] = x[n] *  cos(theta)
    //   Q[n] = x[n] * (-sin(theta))
    // ------------------------------------------------------------------------
    always @(posedge clk_dsp or negedge rst_n) begin
        if (!rst_n) begin
            i_out    <= {DATA_OUT_WIDTH{1'b0}};
            q_out    <= {DATA_OUT_WIDTH{1'b0}};
            iq_valid <= 1'b0;
        end else begin
            if (r_valid_d2) begin
                i_out <= r_sample_d2 * r_cos_d2;
                q_out <= r_sample_d2 * r_neg_sin_d2;
            end
            iq_valid <= r_valid_d2;
        end
    end

endmodule
`default_nettype wire

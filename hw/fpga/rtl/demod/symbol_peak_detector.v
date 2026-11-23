// ============================================================================
// Module: symbol_peak_detector
// Description: Real-Time LoRa CSS 128-Bin DFT Correlator & ArgMax Peak Slicer
//
// Architecture (Optimized for Gowin GW1NR-9C BSRAM & >=32 MHz Timing Closure):
// 1. Chip Accumulator: Integrates 16 decimated samples per chip into 128 complex values Z[c].
// 2. Ping-Pong BSRAM Buffer: Synchronous-read/write 256x16 dual-bank memory (infers 2x Gowin SDP BSRAM).
// 3. Pipelined Fast DFT Search Engine:
//    - ST_SEARCH_PRIME: Issues first BSRAM read address (1-cycle sync read latency)
//    - ST_SEARCH_MAC:   Pipelined complex multiply-accumulate (Z[c] * twiddle)
//    - ST_BIN_PWR:      Dedicated stage for |X[k]|^2 = Re^2 + Im^2 & ArgMax update
//    - ST_FINISH:       Emits decoded symbol & peak power
//
// Target: Gowin GW1NR-9C (Sipeed Tang Nano 9K) @ >=32 MHz
// ============================================================================

`default_nettype none

module symbol_peak_detector #(
    parameter integer DATA_WIDTH        = 16,
    parameter integer SF                = 7,
    parameter integer N_BINS            = 1 << SF, // 128 bins
    parameter integer SAMPLES_PER_CHIP  = 16,      // 2048 / 128
    parameter         COS_LUT_FILE      = "cos_lut256.mem",
    parameter         SIN_LUT_FILE      = "sin_lut256.mem"
)(
    input  wire                              clk_dsp,            // High-speed DSP clock (>=27/32 MHz)
    input  wire                              rst_n,              // Active-low reset
    input  wire                              in_valid,           // Strobe from lora_dechirp core
    input  wire signed [DATA_WIDTH-1:0]      i_dechirp,          // Stationary baseband I
    input  wire signed [DATA_WIDTH-1:0]      q_dechirp,          // Stationary baseband Q

    output reg                               symbol_valid,       // Pulses high when symbol is decoded
    output reg  [SF-1:0]                     decoded_symbol,     // Demodulated symbol index (0..127)
    output reg  [31:0]                       peak_power          // Detected peak spectral magnitude
);

    // ------------------------------------------------------------------------
    // 1. Chip Accumulator & Ping-Pong BSRAM Write Control
    // ------------------------------------------------------------------------
    reg [4:0]         chip_sample_cnt;
    reg [6:0]         chip_idx;
    reg signed [19:0] acc_i, acc_q;
    reg               bank_sel; // Ping-pong bank select

    reg               mem_we;
    reg [7:0]         mem_waddr;
    reg signed [15:0] mem_wdata_re;
    reg signed [15:0] mem_wdata_im;

    reg               trigger_search;
    reg               bank_search;

    wire signed [19:0] next_acc_i = acc_i + $signed({{4{i_dechirp[15]}}, i_dechirp});
    wire signed [19:0] next_acc_q = acc_q + $signed({{4{q_dechirp[15]}}, q_dechirp});

    always @(posedge clk_dsp or negedge rst_n) begin
        if (!rst_n) begin
            chip_sample_cnt <= 5'd0;
            chip_idx        <= 7'd0;
            acc_i           <= 20'sd0;
            acc_q           <= 20'sd0;
            bank_sel        <= 1'b0;
            mem_we          <= 1'b0;
            mem_waddr       <= 8'd0;
            mem_wdata_re    <= 16'sd0;
            mem_wdata_im    <= 16'sd0;
            trigger_search  <= 1'b0;
            bank_search     <= 1'b0;
        end else begin
            mem_we         <= 1'b0;
            trigger_search <= 1'b0;

            if (in_valid) begin
                if (chip_sample_cnt == (SAMPLES_PER_CHIP - 1)) begin
                    chip_sample_cnt <= 5'd0;

                    // Schedule synchronous BSRAM write
                    mem_we       <= 1'b1;
                    mem_waddr    <= {bank_sel, chip_idx};
                    mem_wdata_re <= next_acc_i >>> 4;
                    mem_wdata_im <= next_acc_q >>> 4;

                    acc_i <= 20'sd0;
                    acc_q <= 20'sd0;

                    if (chip_idx == (N_BINS - 1)) begin
                        chip_idx       <= 7'd0;
                        bank_search    <= bank_sel;
                        bank_sel       <= ~bank_sel;
                        trigger_search <= 1'b1;
                    end else begin
                        chip_idx <= chip_idx + 1'b1;
                    end
                end else begin
                    chip_sample_cnt <= chip_sample_cnt + 1'b1;
                    acc_i           <= next_acc_i;
                    acc_q           <= next_acc_q;
                end
            end
        end
    end

    // ------------------------------------------------------------------------
    // 2. Dual-Bank Ping-Pong BSRAM (256 x 16-bit x 2 = 2 Gowin SDP BSRAMs)
    //    Clean synchronous write & synchronous read (no async reset) so Yosys
    //    maps directly to Gowin BSRAM primitives instead of 8,192 DFFEs!
    // ------------------------------------------------------------------------
    reg signed [15:0] z_re_mem [0:255];
    reg signed [15:0] z_im_mem [0:255];

    reg [7:0]         mem_raddr;
    reg signed [15:0] rd_z_re;
    reg signed [15:0] rd_z_im;

    always @(posedge clk_dsp) begin
        if (mem_we) begin
            z_re_mem[mem_waddr] <= mem_wdata_re;
            z_im_mem[mem_waddr] <= mem_wdata_im;
        end
        rd_z_re <= z_re_mem[mem_raddr];
        rd_z_im <= z_im_mem[mem_raddr];
    end

    // ------------------------------------------------------------------------
    // 3. Synchronous Sine / Cosine Twiddle Factor ROM (Q1.7)
    // ------------------------------------------------------------------------
    reg signed [7:0] sin_rom [0:255];
    reg signed [7:0] cos_rom [0:255];

    initial begin
        $readmemh(COS_LUT_FILE, cos_rom);
        $readmemh(SIN_LUT_FILE, sin_rom);
    end

    reg [7:0]        twiddle_addr_r;
    reg signed [7:0] cos_twiddle_r;
    reg signed [7:0] sin_twiddle_r;

    always @(posedge clk_dsp) begin
        cos_twiddle_r <= cos_rom[twiddle_addr_r];
        sin_twiddle_r <= sin_rom[twiddle_addr_r];
    end

    // ------------------------------------------------------------------------
    // 4. Pipelined Sequential DFT Search Engine
    //    Iterates k in [0..127], c in [0..127]
    //    Twiddle phase advances iteratively: phase += 2*k (no k*c multiplier!)
    // ------------------------------------------------------------------------
    localparam [2:0] ST_IDLE         = 3'd0;
    localparam [2:0] ST_PRIME        = 3'd1;
    localparam [2:0] ST_MAC_MUL      = 3'd2;
    localparam [2:0] ST_MAC_FLUSH    = 3'd3;
    localparam [2:0] ST_BIN_SQR      = 3'd4;
    localparam [2:0] ST_BIN_CMP      = 3'd5;
    localparam [2:0] ST_FINISH       = 3'd6;

    reg [2:0]         state;
    reg [6:0]         cur_k;
    reg [6:0]         cur_c;
    reg [7:0]         tw_phase;
    reg               mac_pipe_valid;

    // Registered complex products (Breaks multiplier -> accumulator critical path)
    reg signed [23:0] p_rc, p_is, p_ic, p_rs;
    reg signed [31:0] dft_re_acc, dft_im_acc;

    // Registered bin power squaring stage
    reg signed [15:0] bin_re_r, bin_im_r;
    reg [31:0]        bin_re_sq, bin_im_sq;
    reg [31:0]        max_pwr;
    reg [6:0]         best_symbol;

    always @(posedge clk_dsp or negedge rst_n) begin
        if (!rst_n) begin
            state          <= ST_IDLE;
            cur_k          <= 7'd0;
            cur_c          <= 7'd0;
            tw_phase       <= 8'd0;
            mem_raddr      <= 8'd0;
            twiddle_addr_r <= 8'd0;
            mac_pipe_valid <= 1'b0;
            p_rc           <= 24'sd0;
            p_is           <= 24'sd0;
            p_ic           <= 24'sd0;
            p_rs           <= 24'sd0;
            dft_re_acc     <= 32'sd0;
            dft_im_acc     <= 32'sd0;
            bin_re_r       <= 16'sd0;
            bin_im_r       <= 16'sd0;
            bin_re_sq      <= 32'd0;
            bin_im_sq      <= 32'd0;
            max_pwr        <= 32'd0;
            best_symbol    <= 7'd0;
            symbol_valid   <= 1'b0;
            decoded_symbol <= 7'd0;
            peak_power     <= 32'd0;
        end else begin
            symbol_valid <= 1'b0;

            case (state)
                ST_IDLE: begin
                    if (trigger_search) begin
                        cur_k          <= 7'd0;
                        cur_c          <= 7'd0;
                        tw_phase       <= 8'd0;
                        mem_raddr      <= {bank_search, 7'd0};
                        twiddle_addr_r <= 8'd0;
                        dft_re_acc     <= 32'sd0;
                        dft_im_acc     <= 32'sd0;
                        max_pwr        <= 32'd0;
                        best_symbol    <= 7'd0;
                        mac_pipe_valid <= 1'b0;
                        state          <= ST_PRIME;
                    end
                end

                // 1 cycle for synchronous BSRAM + Twiddle ROM read latency (c=0)
                ST_PRIME: begin
                    // Pre-issue address for c=1 while c=0 data arrives at end of this cycle
                    cur_c          <= 7'd1;
                    tw_phase       <= {cur_k, 1'b0}; // 2*k mod 256
                    mem_raddr      <= {bank_search, 7'd1};
                    twiddle_addr_r <= {cur_k, 1'b0};
                    mac_pipe_valid <= 1'b0;
                    state          <= ST_MAC_MUL;
                end

                ST_MAC_MUL: begin
                    // Stage A: Multiply registered BSRAM & ROM outputs
                    p_rc <= rd_z_re * cos_twiddle_r;
                    p_is <= rd_z_im * sin_twiddle_r;
                    p_ic <= rd_z_im * cos_twiddle_r;
                    p_rs <= rd_z_re * sin_twiddle_r;
                    mac_pipe_valid <= 1'b1;

                    // Stage B: Accumulate previous cycle's products
                    if (mac_pipe_valid) begin
                        dft_re_acc <= dft_re_acc + p_rc + p_is;
                        dft_im_acc <= dft_im_acc + p_ic - p_rs;
                    end

                    if (cur_c == (N_BINS - 1)) begin
                        // Last address (c=127) was just presented on mem_raddr;
                        // next cycle will multiply c=127, then flush final accumulate.
                        state <= ST_MAC_FLUSH;
                    end else begin
                        cur_c          <= cur_c + 1'b1;
                        tw_phase       <= tw_phase + {cur_k, 1'b0};
                        mem_raddr      <= {bank_search, cur_c + 7'd1};
                        twiddle_addr_r <= tw_phase + {cur_k, 1'b0};
                    end
                end

                // Multiply c=127 and accumulate c=126
                ST_MAC_FLUSH: begin
                    p_rc <= rd_z_re * cos_twiddle_r;
                    p_is <= rd_z_im * sin_twiddle_r;
                    p_ic <= rd_z_im * cos_twiddle_r;
                    p_rs <= rd_z_re * sin_twiddle_r;

                    dft_re_acc <= dft_re_acc + p_rc + p_is;
                    dft_im_acc <= dft_im_acc + p_ic - p_rs;
                    state      <= ST_BIN_SQR;
                end

                // Final accumulate for c=127 -> scale to 16 bits
                ST_BIN_SQR: begin
                    bin_re_r <= (dft_re_acc + p_rc + p_is) >>> 12;
                    bin_im_r <= (dft_im_acc + p_ic - p_rs) >>> 12;
                    state    <= ST_BIN_CMP;
                end

                // Square & ArgMax compare (registered)
                ST_BIN_CMP: begin
                    begin : blk_pwr
                        reg [31:0] pwr_sum;
                        pwr_sum = (bin_re_r * bin_re_r) + (bin_im_r * bin_im_r);
                        if (pwr_sum > max_pwr) begin
                            max_pwr     <= pwr_sum;
                            best_symbol <= cur_k;
                        end
                    end

                    dft_re_acc     <= 32'sd0;
                    dft_im_acc     <= 32'sd0;
                    mac_pipe_valid <= 1'b0;

                    if (cur_k == (N_BINS - 1)) begin
                        state <= ST_FINISH;
                    end else begin
                        cur_k          <= cur_k + 1'b1;
                        cur_c          <= 7'd0;
                        tw_phase       <= 8'd0;
                        mem_raddr      <= {bank_search, 7'd0};
                        twiddle_addr_r <= 8'd0;
                        state          <= ST_PRIME;
                    end
                end

                ST_FINISH: begin
                    decoded_symbol <= best_symbol;
                    peak_power     <= max_pwr;
                    symbol_valid   <= 1'b1;
                    state          <= ST_IDLE;
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
`default_nettype wire

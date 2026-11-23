// ============================================================================
// Module: uart_tx & uart_symbol_framer
// Description: High-Speed 3 Mbaud 8N1 UART Transmitter & LoRa Symbol Telemetry
//              Framer for Tang Nano 9K -> Heltec ESP32-S3 Link (Pin 17).
//
// Baud Timing:
//   - At 27.0 MHz onboard crystal: CLKS_PER_BIT = 27_000_000 / 3_000_000 = 9 (0.00% error)
//   - At 32.0 MHz DSP clock:       CLKS_PER_BIT = 32_000_000 / 3_000_000 = 11 (2.91 Mbaud)
//
// Telemetry Frame Format (4 Bytes = 40 bit times = 13.3 us @ 3 Mbaud):
//   Byte 0: 0xAA (Sync Header 1)
//   Byte 1: 0x55 (Sync Header 2)
//   Byte 2: {1'b0, decoded_symbol[6:0]} (7-bit LoRa SF7 Symbol 0..127)
//   Byte 3: 0xAA ^ 0x55 ^ Byte2 (XOR Checksum = 0xFF ^ Byte2)
//
// Target: Gowin GW1NR-9C (Sipeed Tang Nano 9K, Pin 17)
// ============================================================================

`default_nettype none

module uart_tx #(
    parameter integer CLK_FREQ  = 27_000_000,
    parameter integer BAUD_RATE = 3_000_000
)(
    input  wire       clk,
    input  wire       rst_n,
    input  wire       tx_valid,
    input  wire [7:0] tx_data,
    output wire       tx_ready,
    output reg        tx_busy,
    output reg        uart_tx
);

    localparam integer CLKS_PER_BIT = (CLK_FREQ + (BAUD_RATE / 2)) / BAUD_RATE;
    localparam integer CNT_WIDTH    = (CLKS_PER_BIT > 1) ? $clog2(CLKS_PER_BIT) : 1;

    localparam [1:0] ST_IDLE  = 2'd0;
    localparam [1:0] ST_START = 2'd1;
    localparam [1:0] ST_DATA  = 2'd2;
    localparam [1:0] ST_STOP  = 2'd3;

    reg [1:0]           state;
    reg [CNT_WIDTH-1:0] baud_cnt;
    reg [2:0]           bit_idx;
    reg [7:0]           shift_reg;

    assign tx_ready = (state == ST_IDLE);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state     <= ST_IDLE;
            baud_cnt  <= {CNT_WIDTH{1'b0}};
            bit_idx   <= 3'd0;
            shift_reg <= 8'h00;
            tx_busy   <= 1'b0;
            uart_tx   <= 1'b1; // Idle high
        end else begin
            case (state)
                ST_IDLE: begin
                    uart_tx <= 1'b1;
                    if (tx_valid) begin
                        shift_reg <= tx_data;
                        baud_cnt  <= {CNT_WIDTH{1'b0}};
                        bit_idx   <= 3'd0;
                        tx_busy   <= 1'b1;
                        uart_tx   <= 1'b0; // Start bit
                        state     <= ST_START;
                    end else begin
                        tx_busy   <= 1'b0;
                    end
                end

                ST_START: begin
                    uart_tx <= 1'b0;
                    if (baud_cnt == (CLKS_PER_BIT - 1)) begin
                        baud_cnt <= {CNT_WIDTH{1'b0}};
                        uart_tx  <= shift_reg[0];
                        state    <= ST_DATA;
                    end else begin
                        baud_cnt <= baud_cnt + 1'b1;
                    end
                end

                ST_DATA: begin
                    uart_tx <= shift_reg[0];
                    if (baud_cnt == (CLKS_PER_BIT - 1)) begin
                        baud_cnt  <= {CNT_WIDTH{1'b0}};
                        shift_reg <= {1'b0, shift_reg[7:1]};
                        if (bit_idx == 3'd7) begin
                            uart_tx <= 1'b1; // Stop bit
                            state   <= ST_STOP;
                        end else begin
                            bit_idx <= bit_idx + 1'b1;
                            uart_tx <= shift_reg[1];
                        end
                    end else begin
                        baud_cnt <= baud_cnt + 1'b1;
                    end
                end

                ST_STOP: begin
                    uart_tx <= 1'b1;
                    if (baud_cnt == (CLKS_PER_BIT - 1)) begin
                        baud_cnt <= {CNT_WIDTH{1'b0}};
                        tx_busy  <= 1'b0;
                        state    <= ST_IDLE;
                    end else begin
                        baud_cnt <= baud_cnt + 1'b1;
                    end
                end

                default: begin
                    state   <= ST_IDLE;
                    uart_tx <= 1'b1;
                    tx_busy <= 1'b0;
                end
            endcase
        end
    end

endmodule

// ============================================================================
// Companion Framer: Serializes 7-bit Decoded LoRa Symbols as 4-Byte Frames
//   [0xAA, 0x55, {1'b0, sym[6:0]}, checksum]
// ============================================================================
module uart_symbol_framer #(
    parameter integer CLK_FREQ  = 27_000_000,
    parameter integer BAUD_RATE = 3_000_000
)(
    input  wire       clk,
    input  wire       rst_n,
    input  wire       sym_valid,
    input  wire [6:0] sym_data,
    output wire       busy,
    output wire       uart_tx
);

    localparam [7:0] SYNC_B0 = 8'hAA;
    localparam [7:0] SYNC_B1 = 8'h55;

    localparam [2:0] FR_IDLE  = 3'd0;
    localparam [2:0] FR_SYNC0 = 3'd1;
    localparam [2:0] FR_SYNC1 = 3'd2;
    localparam [2:0] FR_SYM   = 3'd3;
    localparam [2:0] FR_CHK   = 3'd4;

    reg [2:0] fr_state;
    reg [7:0] latched_sym;
    reg       pending_valid;
    reg [7:0] pending_sym;

    reg       tx_valid;
    reg [7:0] tx_data;
    wire      tx_ready;
    wire      tx_busy;

    assign busy = (fr_state != FR_IDLE) || tx_busy;

    uart_tx #(
        .CLK_FREQ  (CLK_FREQ),
        .BAUD_RATE (BAUD_RATE)
    ) u_uart_tx (
        .clk      (clk),
        .rst_n    (rst_n),
        .tx_valid (tx_valid),
        .tx_data  (tx_data),
        .tx_ready (tx_ready),
        .tx_busy  (tx_busy),
        .uart_tx  (uart_tx)
    );

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fr_state      <= FR_IDLE;
            latched_sym   <= 8'h00;
            pending_valid <= 1'b0;
            pending_sym   <= 8'h00;
            tx_valid      <= 1'b0;
            tx_data       <= 8'h00;
        end else begin
            tx_valid <= 1'b0;

            // 1-deep holding register so back-to-back symbol strobes are never lost
            if (sym_valid && (fr_state != FR_IDLE)) begin
                pending_valid <= 1'b1;
                pending_sym   <= {1'b0, sym_data};
            end

            case (fr_state)
                FR_IDLE: begin
                    if (sym_valid) begin
                        latched_sym <= {1'b0, sym_data};
                        fr_state    <= FR_SYNC0;
                    end else if (pending_valid) begin
                        latched_sym   <= pending_sym;
                        pending_valid <= 1'b0;
                        fr_state      <= FR_SYNC0;
                    end
                end

                FR_SYNC0: begin
                    if (tx_ready && !tx_valid) begin
                        tx_data  <= SYNC_B0;
                        tx_valid <= 1'b1;
                        fr_state <= FR_SYNC1;
                    end
                end

                FR_SYNC1: begin
                    if (tx_ready && !tx_valid) begin
                        tx_data  <= SYNC_B1;
                        tx_valid <= 1'b1;
                        fr_state <= FR_SYM;
                    end
                end

                FR_SYM: begin
                    if (tx_ready && !tx_valid) begin
                        tx_data  <= latched_sym;
                        tx_valid <= 1'b1;
                        fr_state <= FR_CHK;
                    end
                end

                FR_CHK: begin
                    if (tx_ready && !tx_valid) begin
                        tx_data  <= SYNC_B0 ^ SYNC_B1 ^ latched_sym;
                        tx_valid <= 1'b1;
                        fr_state <= FR_IDLE;
                    end
                end

                default: fr_state <= FR_IDLE;
            endcase
        end
    end

endmodule
`default_nettype wire

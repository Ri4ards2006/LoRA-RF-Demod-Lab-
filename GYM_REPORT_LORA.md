# GYM SPRINT REPORT — LoRa-RF-Demod-Lab (`feat/dsp-pipeline-completion`)

**Target Silicon:** Gowin `GW1NR-LV9QN88PC6/I5` (Sipeed Tang Nano 9K)  
**MCU Bridge / Stimulus:** ESP32 / Heltec WiFi LoRa 32 V3 (ESP32-S3)  
**Toolchain:** Yosys + NextPNR-Himbaechel (Gowin) + `gowin_pack` (Apycula) + Icarus Verilog + PlatformIO  
**Status:** All 4 modules implemented, all 4 RTL testbenches **PASS**, ESP32 firmware builds cleanly, and full FPGA bitstream (`top_rf_demod.fs`) synthesized and placed-and-routed with **0 errors, 0 hold violations, and 95.80 MHz Fmax (PASS @ 32.00 MHz)**.

---

## 1. Completed Modules Summary

### Module 1: Quarter-Wave 16-Bit NCO & Pipelined Quadrature Mixer
- **RTL:** `hw/fpga/rtl/dsp/nco_quad_mixer.v`
- **Optimization:** Replaced dual 256-entry ROMs (512 bytes) with a single **64-entry Quarter-Wave Sine LUT** (Q1.7) shared by both $\cos(\theta)$ and $-\sin(\theta)$ via quadrant symmetry ($\cos(\theta) = \sin(\theta + \pi/2)$) and exact `64 - idx` mirroring with peak-at-zero handling (**8× LUT reduction, 0 BSRAMs consumed**).
- **Pipelining (3-cycle latency):**
  1. Stage 0: 16-bit phase accumulator (`phase_acc <= phase_acc + phase_inc`).
  2. Stage 1: Quadrant decode & quarter-wave mirror addressing.
  3. Stage 2: Registered quarter-wave lookup & pre-negated Q1.7 reconstruction (`r_cos_d2`, `r_neg_sin_d2`).
  4. Stage 3: Pure registered signed multipliers (`MULT9X9` / `MULT18X18` inference, zero post-multiply carry logic).
- **Verification:** `hw/fpga/sim/tb_nco_mixer.v` driven by Python-generated vectors (`dsp/tools/gen_nco_test_vectors.py`, 512 samples @ 32 MSPS, $f_{\text{IF}} = 3.0\text{ MHz}$) → **512 / 512 bit-exact I/Q matches (0 LSB error)**.

### Module 2: 3rd-Order CIC Decimator ($R = 16$, $32\text{ MSPS} \to 2\text{ MSPS}$)
- **RTL:** `hw/fpga/rtl/dsp/cic_decimator.v`
- **Bit-Width & Overflow Calculations (Hogenauer 1981):**
  - Filter parameters: Order $N = 3$, Differential Delay $M = 1$, Decimation Factor $R = 16$, Input Width $B_{\text{in}} = 16\text{ bits}$ (signed 2's complement).
  - Exact register bit-growth required to guarantee zero overflow across cascaded integrators and combs:
    $$B_{\text{growth}} = \lceil N \cdot \log_2(R \cdot M) \rceil = \lceil 3 \cdot \log_2(16 \cdot 1) \rceil = 3 \times 4 = 12\text{ bits}$$
  - Exact internal accumulator width:
    $$B_{\text{max}} = B_{\text{in}} + B_{\text{growth}} = 16 + 12 = 28\text{ bits}$$
  - Exact DC gain:
    $$G_{\text{DC}} = (R \cdot M)^N = 16^3 = 4096 = 2^{12}$$
  - Output normalization: Right-shift by 12 bits (`ACC_WIDTH - IN_WIDTH = 12`) with overflow-safe half-up rounding (`+1` when `diff_3[11] == 1` and `trunc_out != +32767`) yields exact unity DC gain ($1.0\times$) without wrap-around.
- **Pipelining:** 3-stage 28-bit integrators at full 32 MHz input rate, followed by a divide-by-16 strobe generator and 3-stage pipelined 28-bit comb differentiators (1 fast clock per comb stage).
- **Verification:** `hw/fpga/sim/tb_cic_decimator.v`:
  - Full-scale positive DC (`+32767`): 32 outputs, 0 spacing errors, steady-state = `+32767`.
  - Full-scale negative DC (`-32768`): 32 outputs, steady-state = `-32768`.
  - Frequency response: Passband (50 kHz) peak = `19911.0`, Stopband null (2.0 MHz = $f_s / R$) peak = `0.0` (**>86.0 dB rejection**).

### Module 3: 3 Mbaud FPGA-to-Heltec UART Telemetry Link
- **FPGA RTL:** `hw/fpga/rtl/uart_tx.v` (integrated into `hw/fpga/rtl/top_rf_demod.v` on **Pin 17**).
  - `uart_tx`: Parameterized 8N1 transmitter (`CLK_FREQ = 27_000_000`, `BAUD_RATE = 3_000_000` → **9 clocks/bit = 3.000 Mbaud exact, 0.00% baud error**).
  - `uart_symbol_framer`: Serializes each ArgMax `symbol_valid` pulse into a 4-byte synchronized frame (`13.3 µs` @ 3 Mbaud vs `1024 µs` SF7 symbol period):
    ```
    [0xAA] [0x55] [{1'b0, sym[6:0]}] [0xAA ^ 0x55 ^ sym]
    ```
  - Includes a 1-deep pending register so back-to-back symbol strobes are never dropped.
  - **Verification:** `hw/fpga/sim/tb_uart_tx.v` verified 8N1 start/data/stop timing and XOR checksums for symbols `42, 0, 127, 85`.
- **ESP32 / Heltec Firmware:** `mcu/esp32_lora_stimulus/src/main.cpp` & `platformio.ini`
  - Added `fpgaTelemetryTask` FreeRTOS task pinned to Core 0 listening on `Serial2` at **3,000,000 baud** (`RX=GPIO16` on `esp32dev`, `RX=GPIO47` on `heltec_wifi_lora_32_V3`, 2048-byte RX buffer).
  - Validates `[0xAA, 0x55, sym, chk]` frames and logs `[FPGA_RX] TS=<ms> SYM=<0..127> COUNT=<n> ERR=<e>` to the 115200 baud USB console protected by a FreeRTOS `SemaphoreHandle_t` mutex.
  - Verified clean compilation via PlatformIO (`esp32dev`: RAM 6.6%, Flash 22.0%).

### Module 4: Real-Time Python Telemetry Decoder & Visualizer
- **Script:** `software/telemetry_monitor.py`
- Connects via `pyserial` to the Heltec debug console (`115200` baud), parses `[FPGA_RX] ... SYM=<val>` telemetry lines in a background thread, and plots a dark-themed dual-panel live `matplotlib` display:
  1. **Live Symbol Histogram** (bins `0..2^SF - 1`, highlighting dominant peak bin & live symbol rate).
  2. **Rolling Symbol Waterfall** (time-vs-symbol heatmap).
- Supports `--demo` mode for offline verification and `--save-csv` for session logging.

---

## 2. Executive Timing & Silicon Fixes Applied

During synthesis and place-and-route on the Gowin GW1NR-9C, three critical issues in the baseline repo were identified and resolved:
1. **BSRAM Inference in `symbol_peak_detector.v`:** Converted `z_re_mem` / `z_im_mem` from async-read/async-reset register arrays (which exploded to 8,239 DFFEs and >26,000 LUTs — 3× over chip capacity) to clean synchronous read/write RAMs + pipelined DFT MAC stages. Result: inferred **2 Gowin SDP BSRAMs**, cutting DFF usage by 84% and LUT4 usage by >90%.
2. **Global Clock Routing (`tangnano9k.cst` & `top_rf_demod.v`):**
   - Corrected the Tang Nano 9K onboard 27 MHz crystal pin from `Pin 35` to **`Pin 52` (`GCLKT_2`)**.
   - Wrapped `adc_clk_out` clock forwarding in a Gowin `ODDR` primitive under `` `ifdef SYNTHESIS `` so `clk_27m` stays exclusively on the dedicated low-skew global clock spine (eliminating all hold-time violations).
   - Constrained `sym_out[6:0]` and `sym_valid` to Bank 3 GPIO Pins `25..32`.
3. **Golden `.mem` Vectors & Toolchain Modernization:** Regenerated truncated `cos_lut256.mem`, `sin_lut256.mem`, and 32,768-sample `lora_if_stimulus.mem` vectors (fixing end-to-end `tb_top_rf_demod` to recover **exact Symbol 42**), and updated `hw/fpga/Makefile` to invoke `nextpnr-himbaechel` with `--freq 32`.

---

## 3. Gowin GW1NR-9C Synthesized Resource Utilization & Timing

From `nextpnr-himbaechel` (`GW1NR-LV9QN88PC6/I5`, `GW1N-9C`, target `32.00 MHz`):

| Resource | Used | Available | Utilization |
| :--- | :---: | :---: | :---: |
| **LUT4** | `1,648` | `8,640` | **19%** |
| **DFF (Registers)** | `1,443` | `6,480` | **22%** |
| **ALU (Carry / Adders)** | `776` | `6,480` | **11%** |
| **MUX2_LUT5 / 6 / 7 / 8** | `163 / 65 / 28 / 9` | `4,320 / 2,160 / 1,080 / 1,080` | **3% / 3% / 2% / <1%** |
| **BSRAM (18 Kb Blocks)** | `2` | `26` | **7%** |
| **DSP `MULT18X18`** | `10` | `20` | **50%** |
| **DSP `MULT9X9`** | `2` | `40` | **5%** |
| **IOB (Pins)** | `27` | `276` | **9%** |
| **IOLOGICO (`ODDR`)** | `1` | `276` | **<1%** |

- **Achieved $F_{\max}$:** **`95.80 MHz`** (**PASS** at `32.00 MHz`, `>20.8 ns` worst-case positive slack, `0` hold violations)
- **Bitstream:** `hw/fpga/build/top_rf_demod.fs` (`3.4 MB`)

---

## 4. CLI Commands to Run Testbenches, Synthesis & Visualizer

### A. Run All FPGA Unit & End-to-End Testbenches
```bash
cd hw/fpga

# Run all 4 testbenches (NCO Mixer, CIC Decimator, 3 Mbaud UART TX, Full LoRa Top-Level)
make sim-all

# Or run individual testbenches:
make sim-nco    # Quarter-Wave NCO & Quadrature Mixer (512-sample bit-exact check)
make sim-cic    # 3rd-Order CIC Decimator (R=16, DC unity gain, >86 dB stopband null)
make sim-uart   # 3 Mbaud 8N1 UART TX & 4-byte symbol framer
make sim        # Full 32,768-sample LoRa SF7 CSS pipeline (Expected: Symbol 42)
```

### B. Synthesize & Program the Tang Nano 9K FPGA
```bash
cd hw/fpga

# Synthesize, Place & Route, and pack bitstream (build/top_rf_demod.fs)
make all

# Program volatile SRAM (fast bench test)
make sram

# Or flash internal non-volatile Flash
make flash
```

### C. Build & Flash the Heltec ESP32-S3 / ESP32 Bridge Firmware
```bash
cd mcu/esp32_lora_stimulus

# For Heltec WiFi LoRa 32 V3 (ESP32-S3, FPGA UART TX Pin 17 -> Heltec GPIO 47):
pio run -e heltec_wifi_lora_32_V3 -t upload

# Or for classic ESP32 Dev Module (FPGA UART TX Pin 17 -> ESP32 GPIO 16):
pio run -e esp32dev -t upload
```

### D. Launch the Real-Time Python Telemetry Visualizer
```bash
# Connect to live Heltec ESP32-S3 debug serial port (replace port if /dev/ttyACM0):
python3 software/telemetry_monitor.py --port /dev/ttyUSB0 --baud 115200

# Optional: save decoded symbols to CSV while plotting
python3 software/telemetry_monitor.py --port /dev/ttyUSB0 --baud 115200 --save-csv lora_capture.csv

# Test visualizer immediately without hardware attached:
python3 software/telemetry_monitor.py --demo
```

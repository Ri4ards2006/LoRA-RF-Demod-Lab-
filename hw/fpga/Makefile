# =============================================================================
# Makefile for Gowin GW1NR-9C (Sipeed Tang Nano 9K)
# Toolchain: Yosys + NextPNR-Himbaechel (Gowin) + Apycula + openFPGALoader + Icarus Verilog
# =============================================================================

PROJECT       := top_rf_demod
DEVICE_FAMILY := GW1N-9C
DEVICE_PART   := GW1NR-LV9QN88PC6/I5
TARGET_FREQ   := 32

# Source Files
RTL_DIR       := rtl
RTL_SRCS      := $(wildcard $(RTL_DIR)/*.v) \
                 $(wildcard $(RTL_DIR)/capture/*.v) \
                 $(wildcard $(RTL_DIR)/dsp/*.v) \
                 $(wildcard $(RTL_DIR)/demod/*.v) \
                 $(wildcard $(RTL_DIR)/comms/*.v)

CST_FILE      := constraints/tangnano9k.cst
SDC_FILE      := constraints/tangnano9k.sdc

BUILD_DIR     := build

.PHONY: all clean flash sram sim sim-nco sim-cic sim-uart sim-all

all: $(BUILD_DIR)/$(PROJECT).fs

# Step 1: Synthesis with Yosys
$(BUILD_DIR)/$(PROJECT).json: $(RTL_SRCS) $(CST_FILE) | $(BUILD_DIR)
	@echo "--- [1/4] Running Synthesis with Yosys ---"
	cp -f rtl/dsp/*.mem ./ 2>/dev/null || true
	cp -f sim/*.mem ./ 2>/dev/null || true
	yosys -p "read_verilog -sv $(RTL_SRCS); synth_gowin -top $(PROJECT) -json $@"

# Step 2: Place & Route with NextPNR-Himbaechel (Gowin uarch)
$(BUILD_DIR)/$(PROJECT)_pnr.json: $(BUILD_DIR)/$(PROJECT).json $(CST_FILE) $(SDC_FILE)
	@echo "--- [2/4] Running Place-and-Route with NextPNR-Himbaechel ---"
	nextpnr-himbaechel \
		--json $< \
		--write $@ \
		--device $(DEVICE_PART) \
		--vopt family=$(DEVICE_FAMILY) \
		--vopt cst=$(CST_FILE) \
		--freq $(TARGET_FREQ) \
		--report $(BUILD_DIR)/$(PROJECT)_report.json

# Step 3: Bitstream Generation with Gowin_Pack (Apycula)
$(BUILD_DIR)/$(PROJECT).fs: $(BUILD_DIR)/$(PROJECT)_pnr.json
	@echo "--- [3/4] Packing Bitstream with gowin_pack ---"
	gowin_pack -d $(DEVICE_FAMILY) -o $@ $<

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

# Step 4: Program Bitstream to Onboard SRAM (Volatile, Fast)
sram: $(BUILD_DIR)/$(PROJECT).fs
	@echo "--- [4/4] Flashing Tang Nano 9K (SRAM) ---"
	openFPGALoader -b tangnano9k -m $<

# Program Bitstream to Internal Flash (Persistent)
flash: $(BUILD_DIR)/$(PROJECT).fs
	@echo "--- [4/4] Flashing Tang Nano 9K (Internal Flash) ---"
	openFPGALoader -b tangnano9k -f $<

# Full Top-Level Simulation Target (Icarus Verilog + GTKWave)
sim: | $(BUILD_DIR)
	@echo "--- [Sim 1/2] Compiling Top-Level Testbench with Icarus Verilog ---"
	cp -f rtl/dsp/*.mem $(BUILD_DIR)/ 2>/dev/null || true
	cp -f sim/*.mem $(BUILD_DIR)/ 2>/dev/null || true
	cp -f *.mem $(BUILD_DIR)/ 2>/dev/null || true
	iverilog -g2012 -I $(RTL_DIR)/dsp -I sim -I . -o $(BUILD_DIR)/sim.vvp sim/tb_top_rf_demod.v $(RTL_SRCS)
	@echo "--- [Sim 2/2] Running VVP Simulation Engine ---"
	cd $(BUILD_DIR) && vvp sim.vvp
	@echo "-----------------------------------------------------------------"
	@echo "Simulation successful. Signal waveform dumped to: $(BUILD_DIR)/dump.vcd"
	@echo "To inspect traces, execute: gtkwave $(BUILD_DIR)/dump.vcd"
	@echo "-----------------------------------------------------------------"

# Module 1 Unit Testbench: Quarter-Wave NCO & Quadrature Mixer
sim-nco: | $(BUILD_DIR)
	@echo "--- [Sim NCO] Running Quarter-Wave NCO & Mixer Testbench ---"
	cp -f sim/nco_mixer_*.mem $(BUILD_DIR)/ 2>/dev/null || true
	iverilog -g2012 -o $(BUILD_DIR)/tb_nco_mixer.vvp sim/tb_nco_mixer.v $(RTL_DIR)/dsp/nco_quad_mixer.v
	cd $(BUILD_DIR) && vvp tb_nco_mixer.vvp

# Module 2 Unit Testbench: 3rd-Order CIC Decimator (R=16, 28-bit)
sim-cic: | $(BUILD_DIR)
	@echo "--- [Sim CIC] Running 3rd-Order CIC Decimator Testbench ---"
	iverilog -g2012 -o $(BUILD_DIR)/tb_cic_decimator.vvp sim/tb_cic_decimator.v $(RTL_DIR)/dsp/cic_decimator.v
	cd $(BUILD_DIR) && vvp tb_cic_decimator.vvp

# Module 3 Unit Testbench: 3 Mbaud UART Telemetry Egress
sim-uart: | $(BUILD_DIR)
	@echo "--- [Sim UART] Running 3 Mbaud UART TX Testbench ---"
	iverilog -g2012 -o $(BUILD_DIR)/tb_uart_tx.vvp sim/tb_uart_tx.v $(RTL_DIR)/uart_tx.v
	cd $(BUILD_DIR) && vvp tb_uart_tx.vvp

# Run all unit + top-level simulations
sim-all: sim-nco sim-cic sim-uart sim

clean:
	rm -rf $(BUILD_DIR)

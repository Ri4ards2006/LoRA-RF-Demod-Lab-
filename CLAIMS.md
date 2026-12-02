# CLAIMS — LoRA-RF-Demod-Lab- (`feat/rust-port`)

| Claim | Beleg-Pfad | Status |
| :--- | :--- | :--- |
| SF7 `lora_dechirp.v` + `symbol_peak_detector.v` bit-exact parity vs. Rust Golden Model | `hw/fpga/sim/tb_golden_parity.v`, `tests/golden/sf7_sym42_*.mem` (`0/2048` Mismatches, `rtl_pwr=680282576`) | OK |
| SF8–SF12 CSS Golden Model | `lora-golden-rs/src/lib.rs` (`demodulate_css_fixed`) | ABGESCHWÄCHT *(Golden Model only — kein SF8–SF12 RTL vorhanden, in Testbench als `TODO` markiert)* |
| Fixed-Point Q1.7 LUT / 16-bit I/Q format matches RTL | `hw/fpga/rtl/dsp/{cos,sin}_lut256.mem`, `lora-golden-rs/src/lib.rs` | OK |

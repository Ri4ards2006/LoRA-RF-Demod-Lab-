use std::env;
use std::fs;
use std::path::Path;
use std::time::Instant;

use lora_golden_rs::channel::{apply_channel, theoretical_lora_ser, ChannelConfig};
use lora_golden_rs::{
    crc32_iq, demodulate_css_fixed, rtl_symbol_peak_detector_sf7, synthesize_baseband_chirp,
    write_iq_mem, Q1_7Lut, RtlDechirp,
};

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let mode = args.first().map(String::as_str).unwrap_or("export");

    let cos_path = Path::new("../hw/fpga/rtl/dsp/cos_lut256.mem");
    let sin_path = Path::new("../hw/fpga/rtl/dsp/sin_lut256.mem");
    let lut =
        Q1_7Lut::from_mem_files(cos_path, sin_path).unwrap_or_else(|_| Q1_7Lut::synthesized());

    match mode {
        "export" => {
            let sym: u16 = 42;
            let iq_in = synthesize_baseband_chirp(7, sym, 16, 8000, &lut);
            let mut dechirp = RtlDechirp::new_sf7_rtl();
            let dechirped = dechirp.process_symbol(&iq_in, &lut);
            let (dec_sym, peak_pwr, _, _) = rtl_symbol_peak_detector_sf7(&dechirped, &lut);
            assert_eq!(dec_sym as u16, sym);

            write_iq_mem(Path::new("../tests/golden/sf7_sym42_iq_in.mem"), &iq_in).unwrap();
            write_iq_mem(
                Path::new("../tests/golden/sf7_sym42_dechirp_golden.mem"),
                &dechirped,
            )
            .unwrap();
            let in_crc = crc32_iq(&iq_in);
            let dec_crc = crc32_iq(&dechirped);
            let summary = format!(
                "sf=7\nsymbol={sym}\ndecoded_symbol={dec_sym}\npeak_power={peak_pwr}\nin_crc32=0x{in_crc:08x}\ndechirp_crc32=0x{dec_crc:08x}\n"
            );
            fs::write("../tests/golden/sf7_sym42_expected.txt", &summary).unwrap();
            print!("{summary}");
        }
        "export-noisy" => {
            let sym: u16 = 42;
            let clean = synthesize_baseband_chirp(7, sym, 16, 4000, &lut);
            let cfg = ChannelConfig {
                snr_db: -5.0,
                cfo_bins: 0.2,
                sto_samples: 2,
                seed: 20261203,
            };
            let noisy = apply_channel(&clean, 16, &cfg);
            let mut dechirp = RtlDechirp::new_sf7_rtl();
            let dechirped = dechirp.process_symbol(&noisy, &lut);
            let (dec_sym, peak_pwr, _, _) = rtl_symbol_peak_detector_sf7(&dechirped, &lut);

            write_iq_mem(Path::new("../tests/golden/sf7_noisy_iq_in.mem"), &noisy).unwrap();
            write_iq_mem(
                Path::new("../tests/golden/sf7_noisy_dechirp_golden.mem"),
                &dechirped,
            )
            .unwrap();
            let dec_crc = crc32_iq(&dechirped);
            println!(
                "NOISY_EXPORT snr_db=-5.0 cfo=0.2 sto=2 decoded_symbol={dec_sym} peak_power={peak_pwr} dechirp_crc32=0x{dec_crc:08x}"
            );
        }
        "ser-eval" => {
            fs::create_dir_all("../tests/eval").unwrap();
            let mut csv = String::from(
                "sf,snr_db,cfo_bins,sto_samples,trials,errors,ser_measured,ser_theory\n",
            );
            let snrs = [
                -22.0, -20.0, -18.0, -16.0, -14.0, -12.0, -10.0, -8.0, -6.0, -4.0, -2.0, 0.0,
            ];

            for sf in 7u8..=12u8 {
                let (osr, trials): (usize, usize) = match sf {
                    7 => (16, 40),
                    8 => (4, 30),
                    9 => (2, 20),
                    10 => (1, 15),
                    11 => (1, 8),
                    _ => (1, 5),
                };
                let n_syms = 1u16 << sf;
                for &snr_db in &snrs {
                    let mut errors = 0usize;
                    for t in 0..trials {
                        let sym = (((t as u32) * 37 + 13) % (n_syms as u32)) as u16;
                        let clean = synthesize_baseband_chirp(sf, sym, osr, 4000, &lut);
                        let cfg = ChannelConfig {
                            snr_db,
                            cfo_bins: 0.0,
                            sto_samples: 0,
                            seed: 20261203u64
                                .wrapping_add((sf as u64) * 10000)
                                .wrapping_add(((snr_db + 30.0) as u64) * 100)
                                .wrapping_add(t as u64),
                        };
                        let rx = apply_channel(&clean, osr, &cfg);
                        let (dec, _) = demodulate_css_fixed(sf, osr, &rx, &lut);
                        if dec != sym {
                            errors += 1;
                        }
                    }
                    let ser_m = (errors as f64) / (trials as f64);
                    let ser_th = theoretical_lora_ser(sf, snr_db);
                    csv.push_str(&format!(
                        "{sf},{snr_db:.1},0.0,0,{trials},{errors},{ser_m:.6},{ser_th:.6}\n"
                    ));
                }
            }
            // Extra CFO & STO impairment sweep at SF7, SNR = -4 dB
            for &(cfo, sto) in &[(0.25f64, 0isize), (0.45, 0), (0.0, 4), (0.0, 8)] {
                let mut errors = 0usize;
                let trials = 40usize;
                for t in 0..trials {
                    let sym = ((t * 19 + 5) % 128) as u16;
                    let clean = synthesize_baseband_chirp(7, sym, 16, 4000, &lut);
                    let cfg = ChannelConfig {
                        snr_db: -4.0,
                        cfo_bins: cfo,
                        sto_samples: sto,
                        seed: 9900 + t as u64,
                    };
                    let rx = apply_channel(&clean, 16, &cfg);
                    let (dec, _) = demodulate_css_fixed(7, 16, &rx, &lut);
                    if dec != sym {
                        errors += 1;
                    }
                }
                let ser_m = (errors as f64) / (trials as f64);
                let ser_th = theoretical_lora_ser(7, -4.0);
                csv.push_str(&format!(
                    "7,-4.0,{cfo:.2},{sto},{trials},{errors},{ser_m:.6},{ser_th:.6}\n"
                ));
            }
            fs::write("../tests/eval/lora_ser_vs_snr.csv", &csv).unwrap();
            println!(
                "Wrote ../tests/eval/lora_ser_vs_snr.csv ({} lines)",
                csv.lines().count()
            );
        }
        "bench" => {
            let iq_in = synthesize_baseband_chirp(7, 42, 16, 8000, &lut);
            let runs = 7usize;
            let mut times_ms = Vec::with_capacity(runs);
            let mut last_sym = 0u16;
            for _ in 0..runs {
                let t0 = Instant::now();
                for _ in 0..100 {
                    let (s, _) = demodulate_css_fixed(7, 16, &iq_in, &lut);
                    last_sym = s;
                }
                times_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
            }
            times_ms.sort_by(|a, b| a.partial_cmp(b).unwrap());
            println!(
                "BENCH lora-golden-rs (100x SF7 dechirp+128-DFT, --release, median of {} runs): {:.3} ms (sym={})",
                runs,
                times_ms[runs / 2],
                last_sym
            );
        }
        _ => {
            eprintln!("usage: lora-golden-rs [export|export-noisy|ser-eval|bench]");
            std::process::exit(1);
        }
    }
}

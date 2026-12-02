use std::env;
use std::path::Path;
use std::time::Instant;

use lora_golden_rs::{
    crc32_iq, demodulate_css_fixed, rtl_symbol_peak_detector_sf7, synthesize_baseband_chirp,
    write_iq_mem, Q1_7Lut, RtlDechirp,
};

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let mode = args.first().map(String::as_str).unwrap_or("export");

    let cos_path = Path::new("../hw/fpga/rtl/dsp/cos_lut256.mem");
    let sin_path = Path::new("../hw/fpga/rtl/dsp/sin_lut256.mem");
    let lut = Q1_7Lut::from_mem_files(cos_path, sin_path).unwrap_or_else(|_| Q1_7Lut::synthesized());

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
            std::fs::write("../tests/golden/sf7_sym42_expected.txt", &summary).unwrap();
            print!("{summary}");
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
            let median = times_ms[runs / 2];
            println!(
                "BENCH lora-golden-rs (100x SF7 full dechirp+128-DFT, --release, median of {} runs): {:.3} ms (sym={})",
                runs, median, last_sym
            );
        }
        _ => {
            eprintln!("usage: lora-golden-rs [export|bench]");
            std::process::exit(1);
        }
    }
}

pub mod channel;

use std::fs;
use std::io;
use std::path::Path;

/// 256-entry Q1.7 signed 8-bit Cosine/Sine ROM matching `hw/fpga/rtl/dsp/{cos,sin}_lut256.mem`.
#[derive(Debug, Clone)]
pub struct Q1_7Lut {
    pub cos: [i8; 256],
    pub sin: [i8; 256],
}

impl Q1_7Lut {
    pub fn from_mem_files(cos_path: &Path, sin_path: &Path) -> io::Result<Self> {
        Ok(Self {
            cos: load_lut256(cos_path)?,
            sin: load_lut256(sin_path)?,
        })
    }

    /// Synthesizes the standard Q1.7 256-entry LUT (fallback if mem files aren't loaded).
    pub fn synthesized() -> Self {
        let mut cos = [0i8; 256];
        let mut sin = [0i8; 256];
        for i in 0..256 {
            let theta = 2.0 * std::f64::consts::PI * (i as f64) / 256.0;
            cos[i] = (theta.cos() * 127.0).round().clamp(-128.0, 127.0) as i8;
            sin[i] = (theta.sin() * 127.0).round().clamp(-128.0, 127.0) as i8;
        }
        Self { cos, sin }
    }
}

fn load_lut256(path: &Path) -> io::Result<[i8; 256]> {
    let text = fs::read_to_string(path)?;
    let mut lut = [0i8; 256];
    let mut idx = 0usize;
    for line in text.lines() {
        let s = line.trim();
        if s.is_empty() || s.starts_with("//") {
            continue;
        }
        if idx >= 256 {
            break;
        }
        let val =
            u8::from_str_radix(s, 16).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
        lut[idx] = val as i8;
        idx += 1;
    }
    if idx != 256 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "expected 256 LUT entries in {}, got {}",
                path.display(),
                idx
            ),
        ));
    }
    Ok(lut)
}

/// Bit-exact fixed-point model of `hw/fpga/rtl/demod/lora_dechirp.v`.
/// - Input: signed 16-bit I/Q (`i16`)
/// - Phase accumulator: 16-bit unsigned (`u16`), `phase_inc` signed 16-bit (`i16`)
/// - Multiplier: `(i16 * i8_Q1_7) -> i24`, sum/diff arithmetic right-shift by 7 -> `i16`.
#[derive(Debug, Clone)]
pub struct RtlDechirp {
    pub samples_per_sym: usize,
    pub phase_inc_start: i16,
    pub phase_slope: i16,
    sample_cnt: usize,
    chirp_phase_inc: i16,
    chirp_phase_acc: u16,
}

impl RtlDechirp {
    pub fn new_sf7_rtl() -> Self {
        Self {
            samples_per_sym: 2048,
            phase_inc_start: -2048,
            phase_slope: 2,
            sample_cnt: 0,
            chirp_phase_inc: -2048,
            chirp_phase_acc: 0,
        }
    }

    pub fn step(&mut self, i_in: i16, q_in: i16, lut: &Q1_7Lut) -> (i16, i16, bool) {
        let lut_addr = (self.chirp_phase_acc >> 8) as usize;
        let cos_d = lut.cos[lut_addr] as i32;
        let sin_d = lut.sin[lut_addr] as i32;

        // Exact Verilog: (I*cos + Q*sin) >>> 7, (Q*cos - I*sin) >>> 7
        let prod_ii = (i_in as i32) * cos_d;
        let prod_qq = (q_in as i32) * sin_d;
        let prod_qi = (q_in as i32) * cos_d;
        let prod_iq = (i_in as i32) * sin_d;

        let i_out = ((prod_ii + prod_qq) >> 7) as i16;
        let q_out = ((prod_qi - prod_iq) >> 7) as i16;

        let boundary = if self.sample_cnt == self.samples_per_sym - 1 {
            self.sample_cnt = 0;
            self.chirp_phase_inc = self.phase_inc_start;
            self.chirp_phase_acc = 0;
            true
        } else {
            self.sample_cnt += 1;
            self.chirp_phase_acc = self
                .chirp_phase_acc
                .wrapping_add(self.chirp_phase_inc as u16);
            self.chirp_phase_inc = self.chirp_phase_inc.wrapping_add(self.phase_slope);
            false
        };

        (i_out, q_out, boundary)
    }

    pub fn process_symbol(&mut self, iq_in: &[(i16, i16)], lut: &Q1_7Lut) -> Vec<(i16, i16)> {
        iq_in
            .iter()
            .map(|&(i, q)| {
                let (di, dq, _) = self.step(i, q, lut);
                (di, dq)
            })
            .collect()
    }
}

/// Bit-exact fixed-point model of `hw/fpga/rtl/demod/symbol_peak_detector.v` (SF7, 128 bins).
/// - Integrates 16 samples/chip into 20-bit signed accumulator -> `>>> 4` -> `i16`
/// - 128-bin DFT with Q1.7 twiddles (`tw_phase = (2 * k * c) & 0xFF`) -> `>>> 12` -> `i16`
/// - Power `re^2 + im^2` (`u32`) and strict `>` ArgMax.
pub fn rtl_symbol_peak_detector_sf7(
    dechirped: &[(i16, i16)],
    lut: &Q1_7Lut,
) -> (u8, u32, [i16; 128], [i16; 128]) {
    assert_eq!(
        dechirped.len(),
        2048,
        "SF7 RTL expects exactly 2048 dechirped samples"
    );

    let mut z_re = [0i16; 128];
    let mut z_im = [0i16; 128];

    for chip in 0..128 {
        let mut acc_i: i32 = 0;
        let mut acc_q: i32 = 0;
        for s in 0..16 {
            let (di, dq) = dechirped[chip * 16 + s];
            acc_i += di as i32;
            acc_q += dq as i32;
        }
        // Sign-extend/wrap to 20-bit signed then arithmetic shift right by 4
        let acc_i_20 = (acc_i << 12) >> 12;
        let acc_q_20 = (acc_q << 12) >> 12;
        z_re[chip] = (acc_i_20 >> 4) as i16;
        z_im[chip] = (acc_q_20 >> 4) as i16;
    }

    let mut max_pwr: u32 = 0;
    let mut best_sym: u8 = 0;

    for k in 0..128u32 {
        let mut dft_re_acc: i32 = 0;
        let mut dft_im_acc: i32 = 0;
        let mut tw_phase: u8 = 0;
        let step = ((k << 1) & 0xFF) as u8;

        for c in 0..128 {
            let ct = lut.cos[tw_phase as usize] as i32;
            let st = lut.sin[tw_phase as usize] as i32;
            let zr = z_re[c] as i32;
            let zi = z_im[c] as i32;

            dft_re_acc = dft_re_acc.wrapping_add(zr * ct + zi * st);
            dft_im_acc = dft_im_acc.wrapping_add(zi * ct - zr * st);
            tw_phase = tw_phase.wrapping_add(step);
        }

        let bin_re = (dft_re_acc >> 12) as i16;
        let bin_im = (dft_im_acc >> 12) as i16;
        let pwr = ((bin_re as i32) * (bin_re as i32) + (bin_im as i32) * (bin_im as i32)) as u32;
        if pwr > max_pwr {
            max_pwr = pwr;
            best_sym = k as u8;
        }
    }

    (best_sym, max_pwr, z_re, z_im)
}

/// Synthesizes a clean Q1.15 baseband LoRa upchirp for any SF7..SF12 symbol at 16x oversampling
/// (for SF7: 2048 samples matching `lora_dechirp.v` exactly).
pub fn synthesize_baseband_chirp(
    sf: u8,
    symbol: u16,
    osr: usize,
    amplitude: i16,
    lut: &Q1_7Lut,
) -> Vec<(i16, i16)> {
    assert!((7..=12).contains(&sf), "SF must be 7..=12");
    let n_chips = 1usize << sf;
    let n_samples = n_chips * osr;
    let mut out = Vec::with_capacity(n_samples);

    if sf == 7 && osr == 16 {
        // Exact phase-matched to lora_dechirp.v so symbol k lands cleanly on DFT bin k.
        let mut phase_acc: u16 = 0;
        let mut phase_inc: i16 = -2048;
        let sym_inc: i16 = ((symbol as i32) * 32) as i16; // k * 65536 / 2048 = k * 32
        for _ in 0..n_samples {
            let idx = (phase_acc >> 8) as usize;
            let i_val = (((lut.cos[idx] as i32) * (amplitude as i32)) >> 7) as i16;
            let q_val = (((lut.sin[idx] as i32) * (amplitude as i32)) >> 7) as i16;
            out.push((i_val, q_val));
            phase_acc = phase_acc.wrapping_add(phase_inc.wrapping_add(sym_inc) as u16);
            phase_inc = phase_inc.wrapping_add(2);
        }
        return out;
    }

    // General SF7..SF12 fixed-point baseband chirp generator (Q1.7 LUT backed)
    let mut phase_f = 0.0f64;
    let n_f = n_samples as f64;
    let sym_f = symbol as f64;
    let chips_f = n_chips as f64;
    for s in 0..n_samples {
        let t_norm = (s as f64) / n_f;
        let f_norm = (t_norm - 0.5) + (sym_f / chips_f);
        let idx = ((phase_f.rem_euclid(1.0) * 256.0) as usize) & 0xFF;
        let i_val = (((lut.cos[idx] as i32) * (amplitude as i32)) >> 7) as i16;
        let q_val = (((lut.sin[idx] as i32) * (amplitude as i32)) >> 7) as i16;
        out.push((i_val, q_val));
        phase_f += f_norm / (osr as f64);
    }
    out
}

/// Full SF7..SF12 fixed-point CSS demodulator (Dechirp + DFT + ArgMax Symbol Decision).
/// For SF7 (osr=16), delegates directly to the bit-exact RTL pipeline.
pub fn demodulate_css_fixed(sf: u8, osr: usize, iq_in: &[(i16, i16)], lut: &Q1_7Lut) -> (u16, u64) {
    assert!((7..=12).contains(&sf));
    if sf == 7 && osr == 16 && iq_in.len() == 2048 {
        let mut dechirp = RtlDechirp::new_sf7_rtl();
        let dec = dechirp.process_symbol(iq_in, lut);
        let (sym, pwr, _, _) = rtl_symbol_peak_detector_sf7(&dec, lut);
        return (sym as u16, pwr as u64);
    }

    let n_chips = 1usize << sf;
    let n_samples = n_chips * osr;
    assert_eq!(iq_in.len(), n_samples);

    // 1. Fixed-point conjugate downchirp + chip integration
    let mut z_re = vec![0i32; n_chips];
    let mut z_im = vec![0i32; n_chips];
    let mut phase_f = 0.0f64;
    let n_f = n_samples as f64;

    for c in 0..n_chips {
        let mut acc_i: i64 = 0;
        let mut acc_q: i64 = 0;
        for s in 0..osr {
            let sample_idx = c * osr + s;
            let t_norm = (sample_idx as f64) / n_f;
            let f_norm = t_norm - 0.5;
            let idx = ((phase_f.rem_euclid(1.0) * 256.0) as usize) & 0xFF;
            let cd = lut.cos[idx] as i64;
            let sd = lut.sin[idx] as i64;
            let (ii, qi) = iq_in[sample_idx];
            acc_i += ((ii as i64) * cd + (qi as i64) * sd) >> 7;
            acc_q += ((qi as i64) * cd - (ii as i64) * sd) >> 7;
            phase_f += f_norm / (osr as f64);
        }
        z_re[c] = (acc_i / (osr as i64)) as i32;
        z_im[c] = (acc_q / (osr as i64)) as i32;
    }

    // 2. Fixed-point DFT peak search (Q1.7 twiddles)
    let mut best_sym = 0u16;
    let mut max_pwr = 0u64;
    for k in 0..n_chips {
        let mut re_acc: i64 = 0;
        let mut im_acc: i64 = 0;
        for c in 0..n_chips {
            let phase_idx = (((k * c) * 256) / n_chips) & 0xFF;
            let ct = lut.cos[phase_idx] as i64;
            let st = lut.sin[phase_idx] as i64;
            re_acc += (z_re[c] as i64) * ct + (z_im[c] as i64) * st;
            im_acc += (z_im[c] as i64) * ct - (z_re[c] as i64) * st;
        }
        let br = re_acc >> 12;
        let bi = im_acc >> 12;
        let pwr = (br * br + bi * bi) as u64;
        if pwr > max_pwr {
            max_pwr = pwr;
            best_sym = k as u16;
        }
    }
    (best_sym, max_pwr)
}

/// IEEE CRC-32 over packed little-endian 16-bit I/Q sample streams for Parity-Hash verification.
pub fn crc32_iq(samples: &[(i16, i16)]) -> u32 {
    let mut crc: u32 = 0xFFFF_FFFF;
    for &(i, q) in samples {
        for b in i.to_le_bytes().into_iter().chain(q.to_le_bytes()) {
            crc ^= b as u32;
            for _ in 0..8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB8_8320;
                } else {
                    crc >>= 1;
                }
            }
        }
    }
    crc ^ 0xFFFF_FFFF
}

/// Writes 32-bit packed `{I[15:0], Q[15:0]}` hex lines for Verilog `$readmemh`.
pub fn write_iq_mem(path: &Path, samples: &[(i16, i16)]) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut out = String::with_capacity(samples.len() * 9);
    for &(i, q) in samples {
        let word = (((i as u16) as u32) << 16) | ((q as u16) as u32);
        out.push_str(&format!("{word:08X}\n"));
    }
    fs::write(path, out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sf7_rtl_golden_model_decodes_exact_symbols() {
        let lut = Q1_7Lut::synthesized();
        for sym in [0u16, 17, 42, 99, 127] {
            let iq = synthesize_baseband_chirp(7, sym, 16, 8000, &lut);
            let (decoded, pwr) = demodulate_css_fixed(7, 16, &iq, &lut);
            assert_eq!(decoded, sym, "SF7 mismatch for sym={sym}");
            assert!(pwr > 0);
        }
    }

    #[test]
    fn sf8_and_sf9_golden_model_decodes_symbols() {
        let lut = Q1_7Lut::synthesized();
        for &(sf, sym) in &[(8u8, 133u16), (9u8, 311u16)] {
            let iq = synthesize_baseband_chirp(sf, sym, 4, 8000, &lut);
            let (decoded, _) = demodulate_css_fixed(sf, 4, &iq, &lut);
            assert_eq!(decoded, sym, "SF{sf} mismatch for sym={sym}");
        }
    }
}

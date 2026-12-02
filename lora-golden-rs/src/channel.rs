use std::f64::consts::PI;

/// Deterministic RF channel impairments: AWGN, fractional-bin CFO, and integer STO.
#[derive(Debug, Clone, Copy)]
pub struct ChannelConfig {
    pub snr_db: f64,
    pub cfo_bins: f64,
    pub sto_samples: isize,
    pub seed: u64,
}

struct XorShift64(u64);

impl XorShift64 {
    fn new(seed: u64) -> Self {
        Self(if seed == 0 {
            0x9E37_79B9_7F4A_7C15
        } else {
            seed
        })
    }

    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn next_f64(&mut self) -> f64 {
        ((self.next_u64() >> 11) as f64) * (1.0 / ((1u64 << 53) as f64))
    }

    fn next_gaussian(&mut self) -> (f64, f64) {
        let u1 = self.next_f64().max(1e-12);
        let u2 = self.next_f64();
        let r = (-2.0 * u1.ln()).sqrt();
        let theta = 2.0 * PI * u2;
        (r * theta.cos(), r * theta.sin())
    }
}

/// Applies integer STO, fractional-bin CFO, and complex AWGN to a Q1.15 I/Q symbol.
pub fn apply_channel(iq: &[(i16, i16)], osr: usize, cfg: &ChannelConfig) -> Vec<(i16, i16)> {
    let n = iq.len();
    if n == 0 {
        return Vec::new();
    }

    // Measure average complex signal power
    let sig_pwr: f64 = iq
        .iter()
        .map(|&(i, q)| (i as f64).powi(2) + (q as f64).powi(2))
        .sum::<f64>()
        / (n as f64);

    // Complex AWGN variance per I/Q component = noise_pwr / 2
    let snr_lin = 10.0f64.powf(cfg.snr_db / 10.0);
    let noise_std = ((sig_pwr / snr_lin) / 2.0).sqrt();

    let mut rng = XorShift64::new(cfg.seed);
    let mut out = Vec::with_capacity(n);

    // CFO in radians per sample: 1 bin = 1 cycle per symbol (N samples)
    let cfo_rad_per_sample = 2.0 * PI * cfg.cfo_bins / (n as f64);
    let _ = osr;

    for idx in 0..n {
        let src_idx = (idx as isize) - cfg.sto_samples;
        let (si, sq) = if src_idx >= 0 && (src_idx as usize) < n {
            let (i, q) = iq[src_idx as usize];
            (i as f64, q as f64)
        } else {
            (0.0, 0.0)
        };

        // Apply CFO rotation
        let phi = cfo_rad_per_sample * (idx as f64);
        let (sin_p, cos_p) = phi.sin_cos();
        let ri = si * cos_p - sq * sin_p;
        let rq = si * sin_p + sq * cos_p;

        // Add complex AWGN
        let (ni, nq) = rng.next_gaussian();
        let oi = (ri + ni * noise_std).round().clamp(-32768.0, 32767.0) as i16;
        let oq = (rq + nq * noise_std).round().clamp(-32768.0, 32767.0) as i16;
        out.push((oi, oq));
    }

    out
}

/// Published asymptotic LoRa AWGN SER approximation:
/// SER ≈ 0.5 * erfc( (sqrt(2 * 2^SF * SNR_lin) - sqrt(2 * ln(2^SF))) / sqrt(2) )
pub fn theoretical_lora_ser(sf: u8, snr_db: f64) -> f64 {
    let m = (1u64 << sf) as f64;
    let snr_lin = 10.0f64.powf(snr_db / 10.0);
    let arg = ((2.0 * m * snr_lin).sqrt() - (2.0 * m.ln()).sqrt()) / std::f64::consts::SQRT_2;
    0.5 * erfc_approx(arg)
}

/// Abramowitz & Stegun 7.1.26 erfc approximation (max error < 1.5e-7).
fn erfc_approx(x: f64) -> f64 {
    let z = x.abs();
    let t = 1.0 / (1.0 + 0.5 * z);
    let ans = t
        * (-z * z - 1.26551223
            + t * (1.00002368
                + t * (0.37409196
                    + t * (0.09678418
                        + t * (-0.18628806
                            + t * (0.27886807
                                + t * (-1.13520398
                                    + t * (1.48851587 + t * (-0.82215223 + t * 0.17087277)))))))))
            .exp();
    if x >= 0.0 {
        ans.clamp(0.0, 1.0)
    } else {
        (2.0 - ans).clamp(0.0, 1.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn channel_deterministic_and_preserves_length() {
        let iq = vec![(4000i16, -2000i16); 64];
        let cfg = ChannelConfig {
            snr_db: 0.0,
            cfo_bins: 0.25,
            sto_samples: 1,
            seed: 42,
        };
        let a = apply_channel(&iq, 1, &cfg);
        let b = apply_channel(&iq, 1, &cfg);
        assert_eq!(a, b);
        assert_eq!(a.len(), 64);
    }
}

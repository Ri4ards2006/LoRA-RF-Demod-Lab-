#!/usr/bin/env python3
"""
gen_nco_test_vectors.py - Generate bit-exact stimulus and golden I/Q vectors
for verifying nco_quad_mixer.v (Quarter-Wave Q1.7 NCO + Quadrature Mixer).

Stimulus: 512 samples @ 32 MSPS of a 3.0 MHz IF carrier modulated by a 125 kHz
baseband tone, quantized to signed 8-bit 2's complement.
Golden I/Q: Exact hardware-equivalent Q1.7 quarter-wave multiplication outputs.
"""

import math
import os


def qwave_sin_mag(idx: int) -> int:
    return int(round(127.0 * math.sin(2.0 * math.pi * idx / 256.0)))


def qwave_lut(phase_8bit: int):
    quad = (phase_8bit >> 6) & 0x3
    idx = phase_8bit & 0x3F
    mirror = (64 - idx) & 0x3F

    # Sine
    if quad & 1:
        sin_mag = 127 if idx == 0 else qwave_sin_mag(mirror)
    else:
        sin_mag = qwave_sin_mag(idx)
    sin_val = -sin_mag if (quad & 2) else sin_mag

    # Cosine = sin(theta + pi/2)
    c_quad = (quad + 1) & 0x3
    if c_quad & 1:
        cos_mag = 127 if idx == 0 else qwave_sin_mag(mirror)
    else:
        cos_mag = qwave_sin_mag(idx)
    cos_val = -cos_mag if (c_quad & 2) else cos_mag

    return cos_val, sin_val


def generate_vectors(num_samples: int = 512, phase_inc: int = 0x1800):
    fs = 32_000_000.0
    f_if = 3_000_000.0
    f_bb = 125_000.0

    stim_hex = []
    gold_i_hex = []
    gold_q_hex = []

    phase_acc = 0
    for n in range(num_samples):
        t = n / fs
        # Composite IF signal: carrier + single-sideband baseband offset
        x_float = 0.7 * math.cos(2.0 * math.pi * (f_if + f_bb) * t) + \
                  0.25 * math.cos(2.0 * math.pi * f_if * t)
        x_q = max(-128, min(127, int(round(127.0 * x_float))))

        theta_8 = (phase_acc >> 8) & 0xFF
        cos_v, sin_v = qwave_lut(theta_8)

        i_out = x_q * cos_v
        q_out = x_q * (-sin_v)

        stim_hex.append(f"{x_q & 0xFF:02X}")
        gold_i_hex.append(f"{i_out & 0xFFFF:04X}")
        gold_q_hex.append(f"{q_out & 0xFFFF:04X}")

        phase_acc = (phase_acc + phase_inc) & 0xFFFF

    base_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    fpga_dir = os.path.join(base_dir, "..", "hw", "fpga")
    out_dirs = [
        os.path.join(base_dir, "test_vectors"),
        os.path.join(fpga_dir, "sim"),
        os.path.join(fpga_dir, "build"),
    ]

    for d in out_dirs:
        os.makedirs(d, exist_ok=True)
        for name, lines in [
            ("nco_mixer_stim.mem", stim_hex),
            ("nco_mixer_gold_i.mem", gold_i_hex),
            ("nco_mixer_gold_q.mem", gold_q_hex),
        ]:
            path = os.path.join(d, name)
            with open(path, "w") as f:
                f.write("\n".join(lines) + "\n")
    print(f"[+] Generated {num_samples} NCO mixer stimulus & golden I/Q vectors.")


if __name__ == "__main__":
    generate_vectors()

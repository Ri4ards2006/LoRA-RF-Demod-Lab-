#!/usr/bin/env python3
"""
telemetry_monitor.py - Real-Time LoRa FPGA Symbol Telemetry Decoder & Visualizer
================================================================================
Connects to the Heltec ESP32-S3 debug serial port (115200 baud), parses decoded
LoRa symbols forwarded from the Tang Nano 9K FPGA (3 Mbaud link), and renders a
live dual-panel matplotlib display:
  1. Top Panel:    Live Symbol Distribution Histogram (Bins 0..2^SF - 1)
  2. Bottom Panel: Rolling Symbol Waterfall / Time-Frequency Spectrogram

Usage:
  python3 software/telemetry_monitor.py --port /dev/ttyUSB0 --baud 115200
  python3 software/telemetry_monitor.py --demo   # Synthetic symbol stream test
"""

import argparse
import collections
import csv
import math
import random
import re
import sys
import threading
import time
from typing import Deque, Optional, Tuple

import matplotlib.animation as animation
import matplotlib.pyplot as plt
import numpy as np

try:
    import serial
except ImportError:
    serial = None


# Matches: [FPGA_RX] TS=12345 SYM=42 COUNT=10 ERR=0
# Also accepts fallback formats like "SYM:42" or "SYM=42"
SYM_PATTERN = re.compile(r"(?:\[FPGA_RX\].*?)?SYM[=:]\s*(\d+)", re.IGNORECASE)


class SymbolBuffer:
    """Thread-safe rolling buffer for decoded LoRa symbols."""

    def __init__(self, max_len: int = 256, num_bins: int = 128, csv_path: Optional[str] = None):
        self.lock = threading.Lock()
        self.num_bins = num_bins
        self.timestamps: Deque[float] = collections.deque(maxlen=max_len)
        self.symbols: Deque[int] = collections.deque(maxlen=max_len)
        self.hist = np.zeros(num_bins, dtype=np.int64)
        self.total_count = 0
        self.start_time = time.monotonic()
        self.csv_file = None
        self.csv_writer = None

        if csv_path:
            self.csv_file = open(csv_path, "w", newline="", encoding="utf-8")
            self.csv_writer = csv.writer(self.csv_file)
            self.csv_writer.writerow(["elapsed_s", "symbol"])

    def push(self, sym: int) -> None:
        if not (0 <= sym < self.num_bins):
            return
        now = time.monotonic() - self.start_time
        with self.lock:
            self.timestamps.append(now)
            self.symbols.append(sym)
            self.hist[sym] += 1
            self.total_count += 1
            if self.csv_writer:
                self.csv_writer.writerow([f"{now:.4f}", sym])
                self.csv_file.flush()

    def snapshot(self) -> Tuple[np.ndarray, np.ndarray, np.ndarray, int, float]:
        with self.lock:
            ts = np.array(self.timestamps, dtype=np.float64)
            syms = np.array(self.symbols, dtype=np.int32)
            hist_copy = self.hist.copy()
            total = self.total_count
            elapsed = max(1e-3, time.monotonic() - self.start_time)
        return ts, syms, hist_copy, total, total / elapsed

    def close(self) -> None:
        with self.lock:
            if self.csv_file:
                self.csv_file.close()
                self.csv_file = None


def parse_symbol_line(line: str) -> Optional[int]:
    """Extract integer symbol index from a telemetry log line."""
    match = SYM_PATTERN.search(line)
    if match:
        return int(match.group(1))
    return None


def serial_reader_worker(port: str, baud: int, buf: SymbolBuffer, stop_event: threading.Event) -> None:
    """Background thread reading lines from the Heltec ESP32-S3 USB serial port."""
    if serial is None:
        print("[-] pyserial is not installed. Run: pip install pyserial", file=sys.stderr)
        stop_event.set()
        return

    try:
        ser = serial.Serial(port=port, baudrate=baud, timeout=0.2)
    except Exception as exc:
        print(f"[-] Failed to open serial port {port} @ {baud}: {exc}", file=sys.stderr)
        stop_event.set()
        return

    print(f"[+] Connected to {port} @ {baud} baud. Listening for [FPGA_RX] symbols...")
    try:
        while not stop_event.is_set():
            raw = ser.readline()
            if not raw:
                continue
            line = raw.decode("utf-8", errors="replace").strip()
            if not line:
                continue
            sym = parse_symbol_line(line)
            if sym is not None:
                buf.push(sym)
    finally:
        ser.close()


def demo_generator_worker(buf: SymbolBuffer, num_bins: int, stop_event: threading.Event) -> None:
    """Synthetic LoRa symbol stream for offline visualization verification."""
    print("[*] Running in --demo mode (synthetic LoRa SF7 symbol stream, peak @ bin 42)...")
    seq = [42, 42, 42, 42, 85, 17, 42, 42, 108, 42]
    idx = 0
    while not stop_event.is_set():
        if random.random() < 0.12:
            sym = random.randint(0, num_bins - 1)
        else:
            sym = seq[idx % len(seq)]
            idx += 1
        buf.push(sym)
        time.sleep(0.08)


def launch_visualizer(buf: SymbolBuffer, num_bins: int, window_size: int, title_suffix: str) -> None:
    """Launch live dual-panel matplotlib histogram & waterfall display."""
    plt.style.use("dark_background")
    fig, (ax_hist, ax_wf) = plt.subplots(
        2, 1, figsize=(11, 7), gridspec_kw={"height_ratios": [1.0, 1.35]}
    )
    fig.canvas.manager.set_window_title(f"LoRa-RF-Demod-Lab Telemetry Monitor ({title_suffix})")

    bins_x = np.arange(num_bins)
    bars = ax_hist.bar(bins_x, np.zeros(num_bins), width=0.85, color="#00E5FF", alpha=0.88)
    ax_hist.set_xlim(-1, num_bins)
    ax_hist.set_ylim(0, 10)
    ax_hist.set_ylabel("Symbol Count")
    ax_hist.set_xlabel("LoRa Symbol Index (0..127)")
    ax_hist.set_title(f"Live LoRa Symbol Histogram  |  {title_suffix}")
    ax_hist.grid(True, alpha=0.22, linestyle="--")

    stats_text = ax_hist.text(
        0.99, 0.92, "Total: 0 | Rate: 0.0 sym/s | Peak: --",
        transform=ax_hist.transAxes, ha="right", va="top",
        fontsize=10, color="#FFD740",
        bbox=dict(boxstyle="round,pad=0.35", facecolor="#1A1F2B", edgecolor="#00E5FF", alpha=0.85)
    )

    # Waterfall matrix: rows = time steps (newest at top), cols = symbol bins
    wf_rows = min(window_size, 100)
    wf_img = ax_wf.imshow(
        np.zeros((wf_rows, num_bins), dtype=np.float32),
        aspect="auto",
        cmap="inferno",
        interpolation="nearest",
        origin="upper",
        vmin=0.0,
        vmax=1.0,
        extent=[-0.5, num_bins - 0.5, wf_rows, 0],
    )
    ax_wf.set_ylabel("Recent Symbol History (Newest = Top)")
    ax_wf.set_xlabel("LoRa Symbol Bin (DFT Peak Index)")
    ax_wf.set_title("Real-Time Symbol Waterfall")
    ax_wf.grid(True, axis="x", alpha=0.2, linestyle=":")

    fig.tight_layout()

    def update(_frame):
        _ts, syms, hist, total, rate = buf.snapshot()

        # Update histogram bars
        max_h = int(hist.max()) if total > 0 else 0
        peak_bin = int(hist.argmax()) if total > 0 else -1
        for i, rect in enumerate(bars):
            rect.set_height(hist[i])
            rect.set_color("#FF6F00" if (i == peak_bin and max_h > 0) else "#00E5FF")

        ax_hist.set_ylim(0, max(10, int(math.ceil(max_h * 1.2))))
        peak_str = f"Bin {peak_bin} ({max_h})" if peak_bin >= 0 else "--"
        stats_text.set_text(f"Total: {total} | Rate: {rate:.1f} sym/s | Peak: {peak_str}")

        # Update waterfall heatmap (newest symbols at row 0)
        wf = np.zeros((wf_rows, num_bins), dtype=np.float32)
        recent = syms[-wf_rows:][::-1]
        for row_idx, s in enumerate(recent):
            wf[row_idx, s] = 1.0
            if s > 0:
                wf[row_idx, s - 1] = max(wf[row_idx, s - 1], 0.35)
            if s < num_bins - 1:
                wf[row_idx, s + 1] = max(wf[row_idx, s + 1], 0.35)
        wf_img.set_data(wf)
        return (*bars, wf_img, stats_text)

    _ani = animation.FuncAnimation(fig, update, interval=100, blit=False, cache_frame_data=False)
    plt.show()


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Real-time LoRa FPGA symbol telemetry decoder & live visualizer."
    )
    parser.add_argument("--port", default="/dev/ttyUSB0", help="Heltec ESP32-S3 serial port (default: /dev/ttyUSB0)")
    parser.add_argument("--baud", type=int, default=115200, help="Debug console baud rate (default: 115200)")
    parser.add_argument("--sf", type=int, default=7, choices=range(6, 13), help="LoRa Spreading Factor (default: 7)")
    parser.add_argument("--window", type=int, default=100, help="Waterfall history depth (default: 100)")
    parser.add_argument("--demo", action="store_true", help="Run with synthetic LoRa symbols (no serial hardware needed)")
    parser.add_argument("--save-csv", default=None, help="Optional CSV path to log received symbols")
    args = parser.parse_args()

    num_bins = 1 << args.sf
    buf = SymbolBuffer(max_len=max(args.window, 256), num_bins=num_bins, csv_path=args.save_csv)
    stop_event = threading.Event()

    if args.demo:
        worker = threading.Thread(target=demo_generator_worker, args=(buf, num_bins, stop_event), daemon=True)
        suffix = f"DEMO SF{args.sf}"
    else:
        worker = threading.Thread(target=serial_reader_worker, args=(args.port, args.baud, buf, stop_event), daemon=True)
        suffix = f"{args.port} @ {args.baud} baud (SF{args.sf})"

    worker.start()
    try:
        launch_visualizer(buf, num_bins, args.window, suffix)
    except KeyboardInterrupt:
        pass
    finally:
        stop_event.set()
        buf.close()

    return 0


if __name__ == "__main__":
    raise SystemExit(main())

/**
 * ============================================================================
 * Project: LoRa-RF-Demod-Lab MCU Stimulus Engine & FPGA Telemetry Bridge
 * File: main.cpp
 * Targets: ESP32 Dev Module (WROOM-32) / Heltec WiFi LoRa 32 V3 (ESP32-S3)
 *
 * Features:
 * - Generates synchronized RF bursts via SX1276 / SX1278 (LoRa / FSK).
 * - Generates hardware baseband / low-IF chirps on DAC/GPIO for bench testing.
 * - Emits a low-jitter 10us SYNC_PULSE on SYNC_PIN before every burst.
 * - Dedicated FreeRTOS task listening on HardwareSerial (Serial2) at 3 Mbaud
 *   for 4-byte framed LoRa symbols [0xAA, 0x55, sym, xor_chk] from Tang Nano 9K.
 * - Thread-safe logging of received FPGA symbols to USB Serial (115200 baud).
 * ============================================================================
 */

#include <Arduino.h>
#include <SPI.h>
#include <LoRa.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include <freertos/semphr.h>

#ifndef SYNC_PIN
#define SYNC_PIN          26
#endif

#ifndef STIMULUS_PIN
#define STIMULUS_PIN      25 // Built-in 8-bit DAC1 on ESP32 (PWM/GPIO on ESP32-S3)
#endif

#ifndef LORA_SS
#define LORA_SS           18
#endif

#ifndef LORA_RST
#define LORA_RST          14
#endif

#ifndef LORA_DIO0
#define LORA_DIO0         27
#endif

#ifndef FPGA_UART_RX_PIN
#define FPGA_UART_RX_PIN  16 // Connect to Tang Nano 9K Pin 17 (UART TX)
#endif

#ifndef FPGA_UART_TX_PIN
#define FPGA_UART_TX_PIN  17 // Unused (RX-only link)
#endif

#ifndef FPGA_UART_BAUD
#define FPGA_UART_BAUD    3000000 // 3 Mbaud FPGA telemetry link
#endif

// FPGA Telemetry Frame Constants
static constexpr uint8_t FPGA_SYNC_B0 = 0xAA;
static constexpr uint8_t FPGA_SYNC_B1 = 0x55;

// Default RF Configuration (Europe 868.1 MHz / ISM 433 MHz)
long  loraFrequency = 868100000;
int   spreadingFactor = 7;
long  signalBandwidth = 125E3;
int   codingRateDenominator = 5;
int   txPower = 14; // dBm
bool  loraHardwarePresent = false;

// Stimulus Sequence Counter
uint32_t packetCounter = 0;
uint32_t lastTxTime = 0;
uint32_t burstIntervalMs = 1000; // 1 second period

// FPGA Telemetry Statistics (updated by FreeRTOS task)
volatile uint32_t fpgaRxSymbolCount = 0;
volatile uint32_t fpgaRxErrorCount  = 0;
volatile uint8_t  fpgaLastSymbol    = 0;

// Mutex to prevent interleaved USB Serial console output across cores
static SemaphoreHandle_t serialMutex = nullptr;

// Function Prototypes
void initLoRaHardware();
void generateBasebandChirp(uint8_t symbol, uint8_t sf, uint32_t bw);
void transmitPacket();
void handleSerialCLI();
void fpgaTelemetryTask(void* pvParameters);

// Thread-safe helper for logging to the 115200 baud debug console
template <typename... Args>
void safeSerialPrintf(const char* fmt, Args... args) {
    if (serialMutex != nullptr && xSemaphoreTake(serialMutex, pdMS_TO_TICKS(50)) == pdTRUE) {
        Serial.printf(fmt, args...);
        xSemaphoreGive(serialMutex);
    } else {
        Serial.printf(fmt, args...);
    }
}

void safeSerialPrintln(const char* msg) {
    if (serialMutex != nullptr && xSemaphoreTake(serialMutex, pdMS_TO_TICKS(50)) == pdTRUE) {
        Serial.println(msg);
        xSemaphoreGive(serialMutex);
    } else {
        Serial.println(msg);
    }
}

// ============================================================================
// FreeRTOS Task: High-Speed 3 Mbaud FPGA Telemetry Receiver (Serial2)
// Parses 4-byte frames: [0xAA, 0x55, {0, sym[6:0]}, (0xAA ^ 0x55 ^ sym)]
// ============================================================================
void fpgaTelemetryTask(void* pvParameters) {
    (void)pvParameters;

    // Allocate generous RX ring buffer for 3 Mbaud bursts
    Serial2.setRxBufferSize(2048);
    Serial2.begin(FPGA_UART_BAUD, SERIAL_8N1, FPGA_UART_RX_PIN, FPGA_UART_TX_PIN);

    safeSerialPrintf("[+] FPGA Telemetry Task started on Core %d | Serial2 @ %lu baud (RX=GPIO%d)\n",
                     xPortGetCoreID(), (unsigned long)FPGA_UART_BAUD, FPGA_UART_RX_PIN);

    enum class FrameState : uint8_t {
        WAIT_SYNC0,
        WAIT_SYNC1,
        WAIT_SYM,
        WAIT_CHK
    };

    FrameState state = FrameState::WAIT_SYNC0;
    uint8_t symByte = 0;

    for (;;) {
        while (Serial2.available() > 0) {
            uint8_t b = static_cast<uint8_t>(Serial2.read());

            switch (state) {
                case FrameState::WAIT_SYNC0:
                    if (b == FPGA_SYNC_B0) {
                        state = FrameState::WAIT_SYNC1;
                    }
                    break;

                case FrameState::WAIT_SYNC1:
                    if (b == FPGA_SYNC_B1) {
                        state = FrameState::WAIT_SYM;
                    } else if (b != FPGA_SYNC_B0) {
                        state = FrameState::WAIT_SYNC0;
                    }
                    break;

                case FrameState::WAIT_SYM:
                    symByte = b;
                    state = FrameState::WAIT_CHK;
                    break;

                case FrameState::WAIT_CHK: {
                    uint8_t expectedChk = FPGA_SYNC_B0 ^ FPGA_SYNC_B1 ^ symByte;
                    if (b == expectedChk && (symByte < 128)) {
                        uint32_t cnt = ++fpgaRxSymbolCount;
                        fpgaLastSymbol = symByte;
                        safeSerialPrintf("[FPGA_RX] TS=%lu SYM=%u COUNT=%lu ERR=%lu\n",
                                         (unsigned long)millis(),
                                         (unsigned int)symByte,
                                         (unsigned long)cnt,
                                         (unsigned long)fpgaRxErrorCount);
                    } else {
                        ++fpgaRxErrorCount;
                    }
                    state = FrameState::WAIT_SYNC0;
                    break;
                }
            }
        }

        // Yield briefly to feed watchdog and avoid starving idle task
        vTaskDelay(pdMS_TO_TICKS(1));
    }
}

void setup() {
    Serial.begin(115200);
    while (!Serial && millis() < 2000);

    serialMutex = xSemaphoreCreateMutex();

    safeSerialPrintln("\n==================================================");
    safeSerialPrintln("  LoRa-RF-Demod-Lab: ESP32 Stimulus & FPGA Bridge ");
    safeSerialPrintln("==================================================");

    // Initialize Sync and Stimulus Pins
    pinMode(SYNC_PIN, OUTPUT);
    digitalWrite(SYNC_PIN, LOW);

    pinMode(STIMULUS_PIN, OUTPUT);
    digitalWrite(STIMULUS_PIN, LOW);

    // Attempt SX127x initialization
    initLoRaHardware();

    // Spawn high-priority FreeRTOS task on Core 0 for 3 Mbaud FPGA UART RX
    xTaskCreatePinnedToCore(
        fpgaTelemetryTask,
        "fpga_uart_rx",
        4096,
        nullptr,
        2,
        nullptr,
        0
    );

    safeSerialPrintln("\n[*] Ready. Type 'HELP' for interactive commands.");
}

void loop() {
    // Check for user commands over USB Serial
    if (Serial.available()) {
        handleSerialCLI();
    }

    // Periodic Burst Generation
    if (millis() - lastTxTime >= burstIntervalMs) {
        lastTxTime = millis();
        transmitPacket();
    }
}

void initLoRaHardware() {
    LoRa.setPins(LORA_SS, LORA_RST, LORA_DIO0);

    safeSerialPrintf("[*] Probing SX127x SPI transceiver on Freq: %ld Hz...\n", loraFrequency);
    if (!LoRa.begin(loraFrequency)) {
        safeSerialPrintln("[-] Warning: SX127x module not detected! Running in Baseband/Bridge Mode.");
        loraHardwarePresent = false;
        return;
    }

    loraHardwarePresent = true;
    LoRa.setSpreadingFactor(spreadingFactor);
    LoRa.setSignalBandwidth(signalBandwidth);
    LoRa.setCodingRate4(codingRateDenominator);
    LoRa.setTxPower(txPower);
    LoRa.setPreambleLength(8);
    LoRa.enableCrc();

    safeSerialPrintf("[+] LoRa Hardware OK: SF=%d, BW=%.1f kHz, CR=4/%d, Pwr=%d dBm\n",
                     spreadingFactor, signalBandwidth / 1e3, codingRateDenominator, txPower);
}

void transmitPacket() {
    packetCounter++;

    // 1. Assert Hardware Sync Marker for Oscilloscope / Logic Analyzer / FPGA Trigger
    digitalWrite(SYNC_PIN, HIGH);
    delayMicroseconds(10); // 10 us trigger pulse
    digitalWrite(SYNC_PIN, LOW);

    // 2. Synthesize Emulated Baseband Chirp (Symbol = packetCounter % 2^SF)
    uint8_t sym = (uint8_t)(packetCounter % (1 << spreadingFactor));
    generateBasebandChirp(sym, spreadingFactor, signalBandwidth);

    // 3. Transmit Over-The-Air RF Packet if Hardware Transceiver is Attached
    if (loraHardwarePresent) {
        LoRa.beginPacket();
        LoRa.printf("PKT:%08lu|SYM:%03u|PRBS:", packetCounter, sym);

        // Append 16-byte PRBS9 test payload
        uint16_t lfsr = 0x01FF;
        for (int i = 0; i < 16; i++) {
            uint8_t byteVal = 0;
            for (int b = 0; b < 8; b++) {
                uint8_t bit = ((lfsr >> 0) ^ (lfsr >> 4)) & 1;
                lfsr = (lfsr >> 1) | (bit << 8);
                byteVal |= (bit << b);
            }
            LoRa.write(byteVal);
        }
        LoRa.endPacket();
    }

    safeSerialPrintf("[TX Burst #%lu] Trigger Pulse Emitted | Symbol=%u | Baseband Sweep Generated\n",
                     packetCounter, sym);
}

/**
 * Generates an emulated baseband chirp on DAC1 (ESP32) or GPIO toggle (ESP32-S3)
 */
void generateBasebandChirp(uint8_t symbol, uint8_t sf, uint32_t bw) {
    (void)bw;
    uint32_t nChips = 1 << sf;
    uint32_t totalSamples = 128;

    for (uint32_t i = 0; i < totalSamples; i++) {
        float progress = (float)i / totalSamples;
        float inst_freq = fmodf((float)symbol + progress * nChips, (float)nChips);
        float angle = 2.0f * PI * (inst_freq / nChips) * i;

#if defined(CONFIG_IDF_TARGET_ESP32S3) || defined(HELTEC_V3_S3)
        // ESP32-S3 has no internal DAC; output 1-bit sigma/sign chirp on STIMULUS_PIN
        digitalWrite(STIMULUS_PIN, (sinf(angle) >= 0.0f) ? HIGH : LOW);
#else
        // 8-bit DAC output (0..255) centered at 128 on classic ESP32
        uint8_t dac_val = (uint8_t)(128.0f + 120.0f * sinf(angle));
        dacWrite(STIMULUS_PIN, dac_val);
#endif
        delayMicroseconds(2);
    }
#if defined(CONFIG_IDF_TARGET_ESP32S3) || defined(HELTEC_V3_S3)
    digitalWrite(STIMULUS_PIN, LOW);
#else
    dacWrite(STIMULUS_PIN, 128);
#endif
}

void handleSerialCLI() {
    String cmd = Serial.readStringUntil('\n');
    cmd.trim();
    cmd.toUpperCase();

    if (cmd == "HELP") {
        safeSerialPrintln("\n--- Available Commands ---");
        safeSerialPrintln("  BURST            - Trigger immediate packet burst & sync pulse");
        safeSerialPrintln("  SET_SF <7-12>    - Set Spreading Factor (e.g. SET_SF 7)");
        safeSerialPrintln("  SET_BW <125|250> - Set Bandwidth in kHz (e.g. SET_BW 125)");
        safeSerialPrintln("  SET_RATE <ms>    - Set repetition interval (e.g. SET_RATE 500)");
        safeSerialPrintln("  STATUS           - Display RF & FPGA telemetry bridge statistics");
    } else if (cmd == "BURST") {
        transmitPacket();
    } else if (cmd.startsWith("SET_SF ")) {
        int val = cmd.substring(7).toInt();
        if (val >= 6 && val <= 12) {
            spreadingFactor = val;
            if (loraHardwarePresent) LoRa.setSpreadingFactor(spreadingFactor);
            safeSerialPrintf("[+] SF updated to %d\n", spreadingFactor);
        } else {
            safeSerialPrintln("[-] Invalid SF! Range: 6..12");
        }
    } else if (cmd.startsWith("SET_BW ")) {
        long val = cmd.substring(7).toInt() * 1000;
        if (val == 125000 || val == 250000 || val == 500000) {
            signalBandwidth = val;
            if (loraHardwarePresent) LoRa.setSignalBandwidth(signalBandwidth);
            safeSerialPrintf("[+] Bandwidth updated to %ld Hz\n", signalBandwidth);
        } else {
            safeSerialPrintln("[-] Invalid BW! Must be 125, 250, or 500");
        }
    } else if (cmd.startsWith("SET_RATE ")) {
        int val = cmd.substring(9).toInt();
        if (val >= 10) {
            burstIntervalMs = val;
            safeSerialPrintf("[+] Burst interval updated to %lu ms\n", burstIntervalMs);
        }
    } else if (cmd == "STATUS") {
        safeSerialPrintf("[STATUS] Freq=%ld Hz, SF=%d, BW=%.1f kHz, Interval=%lu ms, HW=%s | FPGA_RX=%lu (Last=%u, Err=%lu)\n",
                         loraFrequency, spreadingFactor, signalBandwidth / 1e3, burstIntervalMs,
                         loraHardwarePresent ? "SX127x CONNECTED" : "BASEBAND/BRIDGE",
                         (unsigned long)fpgaRxSymbolCount,
                         (unsigned int)fpgaLastSymbol,
                         (unsigned long)fpgaRxErrorCount);
    } else if (cmd.length() > 0) {
        safeSerialPrintln("[-] Unknown command. Type 'HELP' for instructions.");
    }
}

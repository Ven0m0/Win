# fortnite-benchmark.ps1

Measures frame rate, timer wake-up latency and per-driver DPC/ISR duration over the same window while you play a Fortnite benchmark (Creative) map, and logs one row per run so you can compare before/after a tweak. The kernel trace holds only DPC/ISR events (about 3 MB per second), so the result is ready a few seconds after the window ends.

## Requirements

- Admin (PresentMon ETW session); the script self-elevates.
- `presentmon.exe` (`winget install Intel.PresentMon.Console`) on PATH, or via `-PresentMonPath`.
- Optional: `xperf.exe` (Windows Performance Toolkit, `winget install Microsoft.WindowsADK`) on PATH, or via `-XperfPath`. Without it the DPC/ISR columns stay empty.

## Usage

```powershell
.\Scripts\fortnite-benchmark.ps1 -Label before-timer-res
# apply the tweak, reboot if needed
.\Scripts\fortnite-benchmark.ps1 -Label after-timer-res
```

The script waits for `FortniteClient-Win64-Shipping`, asks you to load the map and press Enter, counts down `-StartDelay` seconds (alt-tab back into the game), then records `-Duration` seconds. PresentMon writes the per-frame CSV while a timer probe samples wake-up latency in the same window.

| Parameter | Default | Meaning |
| --- | --- | --- |
| `-Duration` | 60 | Seconds recorded (10-600) |
| `-StartDelay` | 5 | Countdown after Enter |
| `-Label` | none | Text stored with the result |
| `-ProcessName` | `FortniteClient-Win64-Shipping` | Process to wait for and filter frames by |
| `-OutputPath` | `Documents\fortnite-bench` | Run folders and `results.csv` |
| `-PresentMonPath` | auto | Path to `presentmon.exe` |
| `-XperfPath` | auto | Path to `xperf.exe` |
| `-NoPrompt` | off | Skip the Enter prompt |

## Output

Each run folder holds `presentmon.csv` and `dpcisr.txt` (the full `xperf -a dpcisr` report: per-driver DPC and ISR duration histograms). `results.csv` gets one row: AvgFps, Low1Pct, Low01Pct, P99FrameTimeMs, TimerP99Us, TimerP999Us, TimerMaxUs, TimerOver500Us, MaxDpcUs, WorstDpcModule, MaxIsrUs, WorstIsrModule, RunFolder.

MaxDpcUs/MaxIsrUs are the upper bound of the highest non-empty histogram bucket, because xperf only reports power-of-two buckets: 1024 means the longest DPC took 512-1024 us. The worst module is the driver with that bucket (most events in it on a tie). Open `dpcisr.txt` for the per-driver breakdown. The ETL files are deleted after the report is written.

Lows are 1000 / mean of the worst 1% / 0.1% frame times. The timer probe is the ZeroHook method: a 1.25 ms high-resolution waitable timer is slept on repeatedly, and each wake-up's overshoot is measured above the median overshoot (the timer's own baseline, about 274 us here). It reports system-wide scheduling jitter; the DPC/ISR columns name the driver behind it. Compare runs of the same map and duration; short runs make the max values noisy.

An older `results.csv` without the DPC/ISR columns is moved aside on the next run: `results-timer.csv` (timer-only layout) or `results-xtw.csv` (xtw-based layout).

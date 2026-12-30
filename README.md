# llama-live

A live terminal dashboard for [llama.cpp](https://github.com/ggml-org/llama.cpp)'s `llama-server`, in a single PowerShell file. No installation, no dependencies.

![llama-live with the Neon theme: writing speed, throughput chart, request, drafter, GPUs, system and model placement](docs/neon.png)

It reads the server log, the process data and `nvidia-smi`. It never sends a request to the server, so you can keep it open while you work or measure speed.

## What it shows

- **Speed:** tokens per second over the last 3 seconds, average, lowest and peak, with a chart of the whole session.
- **Request:** what the server is doing now, prompt and output tokens, reading progress, how full the context is.
- **Drafter:** acceptance rate and mean accepted run for speculative decoding, also with n-gram drafts.
- **GPUs:** VRAM, load, temperature, power and memory bandwidth of every NVIDIA card.
- **System:** CPU model, load, caches, temperature and power, RAM, memory bandwidth, and the share used by the server.
- **Model placement:** which layers sit on which card, plus output, drafter, image reader, expert cache, and what stayed in system RAM.
- **Recent answers:** context, output, acceptance, time and speed of each one.

## Requirements

- Windows 10 or 11 with Windows PowerShell 5.1 (already included) or PowerShell 7
- `llama-server` started with `--log-file`
- An NVIDIA card for the GPU and placement panels
- A window of at least 100 x 26 characters; 120 x 30 or more is better, ideally in Windows Terminal

It was developed on llama.cpp build b13665. It relies on the wording of the log, so a much older or newer build may need changes.

## Quick start

1. Download [`llama-live.ps1`](llama-live.ps1), or clone this repository.
2. Start your server with a log file:

   ```powershell
   llama-server -m model.gguf --log-file C:\llama\llama-server.log
   ```

3. Start the dashboard in another window:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\llama-live.ps1
   ```

You can also start the dashboard first: it waits for the server, attaches by itself and follows restarts. A server run as administrator works too, even if the dashboard is not.

| Key | Action |
|---|---|
| `Q` or `Esc` | quit (the server keeps running) |
| `T` | next theme |
| `C` | clear the chart and the peak |
| `P` | pause |

## Options

| Option | Default | Meaning |
|---|---|---|
| `-Theme` | `Neon` | `Neon`, `Aurora`, `Ember` or `Matrix` |
| `-ModelTheme` | | theme by model name, for example `-ModelTheme 'mistral=Ember,qwen=Aurora'` |
| `-Reference` | | a speed in tok/s: the session panel shows how far the average is from it |
| `-LogFile` | automatic | log to follow, if it cannot be found from the command line of the server |
| `-LogDir` | folder of the script | where to look for `llama-server*.log` when there is no other clue |
| `-SensorPort` | `8085` | port of the LibreHardwareMonitor web server |
| `-BenchDir` | | shows the benchmark panel, see [below](#benchmark-panel) |
| `-RefreshMs` | `500` | time between two frames |
| `-Once` | | draws one frame and exits |

## Themes

**Ember**, with a mixture-of-experts model split between two cards and system RAM:

![Ember theme](docs/ember.png)

**Aurora**, with a single card:

![Aurora theme](docs/aurora.png)

**Matrix**, with the benchmark panel:

![Matrix theme](docs/matrix.png)

In a small window (100 x 30) the panels shrink and keep the essentials:

![Compact layout](docs/compact.png)

The screenshots replay recorded logs with sample sensor values. They show the interface and are not a benchmark of those models.

## CPU temperature and power

Windows does not offer these two values without a driver, so llama-live reads them from the first of these programs that is running:

1. **HWiNFO**, with the Sensors window open and *Shared Memory Support* turned on. The free version turns it off after 12 hours.
2. **LibreHardwareMonitor**, with *Options > Remote Web Server > Run*. This is the only network connection llama-live makes, and it stays on your PC.
3. **MSI Afterburner**, with *CPU temperature* and *CPU power* enabled in the monitoring settings.

If none is available, the panel shows `n/a` and everything else works as usual.

## How model placement works

`llama-server` does not log where each layer goes at its default verbosity. llama-live works it out from the command line of the server and the headers of the GGUF files, with the same split rule as llama.cpp. It understands `-ngl`, `-ts`, `-sm`, `-dev`, `-ot`, `-cmoe`, `-ncmoe`, the drafter and `--mmproj`.

- *Context & other* is the VRAM in use according to `nvidia-smi` minus the weights: context, compute buffers and other programs.
- When llama.cpp chooses the split by itself, the panel says that the values are an estimate.
- With `-sm row` or `-sm tensor` every layer is shared by all the cards, and the panel says that the values are not reliable.

Memory bandwidth is the theoretical value at the current memory clock, not the actual traffic. It drops when a card is idle.

## Benchmark panel

If you run a benchmark that writes its answers to a text file, `-BenchDir <folder>` shows progress, time left and answers cut short. The newest file written since the server started is used. It must be named `Code-test-<total>-<name>.txt` and have one line like this per answer:

```text
=====[TEST] my-run | question-1 | try 1 | tokens: 1171 | reasoning: 894 | finish: stop | seconds: 10 | CODE =====
```

If the folder also holds a complete run with the same total, its times are used to estimate the time left.

## Limits

- Only the most recent `llama-server` process is followed, one request at a time: with several parallel slots the figures mix.
- GPU data come from `nvidia-smi`, so AMD and Intel cards are not shown.
- Options passed through `LLAMA_ARG_*` environment variables are not visible to the dashboard.

## License

[MIT](LICENSE). This is an independent project, not affiliated with llama.cpp.

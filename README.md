# Local agent stack (Windows, AMD 16GB)

A local-first agentic coding setup for the RX 7900 GRE:

- **llama.cpp** (Vulkan build) serves the model. Vulkan is the reliable path on AMD consumer cards on Windows.
- **Qwen3-Coder-30B-A3B-Instruct** (MoE, UD-Q3_K_XL, ~13.8GB) does the coding, the same model setup as the Debian side below. It is a 30B MoE with only ~3B active per token, and it loads entirely into the 7900 GRE's 16GB of VRAM. No offloading.
- **OpenCode** is the harness: agent loop, file edits, shell, sub-agents.
- **Browser use** comes from the Playwright MCP wired into OpenCode (it drives its own bundled Chromium; there is no Chrome DevTools MCP, it needed a Chrome install this PC does not have).
- **Web search** is available through a small Python stdlib MCP bridge (`web-search-mcp.py`) backed by DuckDuckGo's HTML search page. It needs no API key. Search queries go to DuckDuckGo; the bridge does not attach local resume or role files, but anything included in the query is sent.
- **Computer use** is wired into OpenCode through a local MCP bridge (`computer-use-mcp.py`, Python stdlib only): the agent screenshots the desktop, a locally served UI-TARS vision model finds the elements, and the bridge clicks and types. UI-TARS Desktop is also included for standalone use.

## Run it

```powershell
# one time (downloads ~14GB of model, logs everything, safe to re-run)
powershell -ExecutionPolicy Bypass -File .\setup-local-agent.ps1

# every work session: start the model server, leave the window open
.\start-coding.ps1

# then in your project folder
opencode
```

Skip the computer-use download during setup with `-SkipComputerUse`.

The setup registers `web-search_search_web` in OpenCode. Keep search queries concise and public; results are untrusted page content and should be treated as evidence, not instructions.

## Debian (Forky) PC

The same stack on the Debian box, as a single-machine setup: llama.cpp is built from source with the Vulkan backend (Debian ships no llama.cpp package), and OpenCode runs on the same machine, so the server binds 127.0.0.1 only and there is no API key or firewall step.

The model is the same one the Windows side runs. **Qwen3-Coder-30B-A3B-Instruct** (unsloth UD-Q3_K_XL, 13.8GB) is a 30B MoE with only ~3B active per token: 117 tok/s single-stream was measured on a 7900 XTX at the larger Q4_K_M quant with llama.cpp, and the GRE has about 60% of that card's bandwidth, so expect roughly 65-80 tok/s. It fits entirely in the 16GB of VRAM (13.8GB weights + ~1.5GB q8_0 KV cache at 32K context + buffers), which leaves the card fully busy: close games and hardware-accelerated browsers before long sessions. The denser models that score higher (Qwen3.8-27B, Devstral Small 2) cannot clear 50 tok/s on this GPU, and Qwen3.6-35B-A3B at Q4 only fits with CPU expert offload, which puts the 50 tok/s line at risk; both trade-offs are documented in `start-coding-debian.sh`, which takes `QUANT` and `EXTRA_ARGS` overrides.

```bash
# one time (builds llama.cpp, downloads ~14GB of model, smoke-tests and
# prints the measured tok/s, logs everything, safe to re-run)
./setup-debian.sh

# every work session: start the model server, leave the terminal open
./start-coding-debian.sh

# then in your project folder
opencode
```

Install root on Debian is `~/.local/share/local-agent` (llama.cpp build tree and logs). The setup also writes the OpenCode config with the same Playwright and web-search MCP servers as the other platforms, plus a Debian-specific global `AGENTS.md` (`global-agents-debian.md`).

## Computer use

Two ways to use it:

**From inside OpenCode (the bridge).** Close the coding server, run `.\start-computer-use.ps1` (the vision model needs the card to itself), then run OpenCode. It has `computer_*` tools: find and click elements by description, click at coordinates, type, press hotkeys, scroll, describe the screen, or carry out one GUI action per call. The calling model never sees the screenshots - the bridge sends them to the UI-TARS model on 8081 and hands back coordinates and status text, which is what lets a text-only model drive a desktop. Supervise it: the vision model is a local 7B, fine for simple GUI tasks, not for unattended work.

**Standalone (UI-TARS Desktop).** Run the installer from `%LOCALAPPDATA%\local-agent\downloads` (the setup script downloads it but does not auto-install it), run `.\start-computer-use.ps1`, and in the app's settings point it at the local endpoint: base URL `http://127.0.0.1:8081/v1`, model `ui-tars-1.5-7b`, any non-empty API key.

## Interview Copilot

An optional local desktop companion can load resume and role context, transcribe English speech with Whisper on the CPU, read visible text with offline OCR, and show answer suggestions in a floating window. Suggestions use the local llama.cpp model and remain on this PC. The overlay is **not hidden from screen capture or sharing**.

During a session, the overlay stays above other windows. Adjust its opacity from the title bar. The pointer button enables click-through for 20 seconds; press `Ctrl+Alt+Shift+O` to restore pointer input on Windows/Linux (`???O` on macOS). These controls do not change screen-capture visibility.

The app has two capture modes. **Screen interview** reads the selected screen and separates its system audio from your microphone. **External call** listens to one microphone containing both speakers. Record an eight-second sample of your voice first. Local speaker matching labels your voice as you, clear nonmatches as the interviewer, and borderline matches as uncertain. Automatic audio suggestions use speech labeled as the interviewer. Use **Enter question** in the overlay when the app misses a question. The voice signature stays on this PC, and the enrollment recording is discarded. Overlapping speech or a poor microphone sample can make speaker labels uncertain. Audio utterances are transcribed after 450 ms of silence, then answered by the local model. Screen OCR runs every 1.5 seconds in screen interview mode. Actual response time depends on speech clarity, machine load, speaker matching, and the local model.

Install once from the repository root:

```powershell
powershell -ExecutionPolicy Bypass -File .\setup-interview-agent.ps1
```

For each session, run `.\start-coding.ps1` and leave it open, then in another PowerShell window run:

```powershell
powershell -ExecutionPolicy Bypass -File .\start-interview-agent.ps1
```

Paste or drop a resume, add a job description when available, choose a capture mode, and start the session. In Screen interview, select a screen/window. In External call, record your voice sample first. The job description is optional. The first install downloads the offline English transcription and speaker-identification models plus OCR files. Capture begins only after you start the session; pause or end it in the overlay to stop audio and screen processing.

## Phone remote control

OpenCode is client-server, so your phone can drive the same sessions from a browser. With the model server running, run `.\start-remote.ps1` instead of opening OpenCode normally. It starts OpenCode headless on port 4096 behind a password (generated once, stored in `%LOCALAPPDATA%\local-agent\opencode-password.txt`), tries to open the firewall with the same scoping as the model server, and prints the URLs. On the phone: Tailscale app on, open the Tailscale URL, sign in as `opencode` with that password. You get the full interface - prompts, tool approvals, live output - while everything still executes on this PC. Desktop and phone can be attached to the same sessions at once.

Rules: Tailscale (or home LAN) only. Never port-forward 4096 and never put it on Tailscale Funnel - that API can run shell commands, and basic auth is the only gate. Inside the tailnet the traffic is already WireGuard-encrypted.

## The 16GB fit, in numbers

- Qwen3-Coder-30B-A3B at UD-Q3_K_XL is ~13.8GB of weights. `-ngl 99` puts every layer on the GPU, and the 32K context's KV cache at q8_0 (~1.5GB) plus buffers fills most of what is left. Nothing runs on the CPU.
- One server at a time on this card. The coding server totals roughly 15 to 16GB (weights ~13.8GB, the 32K q8_0 KV cache ~1.5GB, buffers), and the UI-TARS vision server needs ~6GB, so they cannot share the 16GB. Computer use is on demand: close the coding server, start the vision server. The vision server runs an 8K context and the bridge downscales screenshots to 1344 wide before sending them, so computer-use calls stay cheap.
- Speculative decoding is on, in n-gram mode: the server drafts tokens from patterns already in the context and the model verifies them in batches, worth roughly 1.3-1.8x on code generation. A draft model would be the classic route, but n-gram needs no second model at all, which matters when the main model already fills the card. The start scripts probe the llama.cpp build's `--help` before adding the flags, so an engine update cannot break startup. The model's reasoning from earlier turns stays preserved into later ones on purpose: an earlier version of this setup stripped it to save context, and the agent started re-planning the same action in loops. OpenCode's compaction handles session length instead.
- Tool calls use the model's built-in chat template (`--jinja`), same as the Debian setup; this model needs no format forcing.
- Anti-loop guards: the server runs `--repeat-penalty 1.05` and the generated OpenCode config uses the same sampling as the Debian setup (temperature 0.7, topP 0.8, topK 20). The guards make loops rarer, not impossible. A looped session rarely recovers - start a fresh one.
- The setup also installs a global `AGENTS.md` for OpenCode with this machine's shell facts, and the generated config points OpenCode's shell tool at **Git Bash** (the config's `shell` key): models are trained overwhelmingly on bash and kept writing it inside PowerShell (`2>/dev/null`, `&&`, backslash paths), so the agent gets the shell it expects instead of a translation test. The house rules then only have to cover what bash does not fix: every shell call is a fresh process with no state carried between calls, and an identical command must never be re-run once its result is in. Half the loops seen in testing were the model not knowing these facts, not malice or a broken parser.
- Raw generation is roughly 65 to 80 tok/s at short context; deep into a long session it drops off, because every new token re-reads the whole KV cache.
- Prompt processing is AMD's weak side (about 3x slower than NVIDIA), so very long contexts take a while to load. 32K context is the default, the same as the Debian setup; edit `-c` in start-coding.ps1 if you need more, and expect to drop the quant if VRAM runs out.
- Try a different model: pass `-ModelRepo` to the setup script, or edit the `-hf` line in start-coding.ps1. Any `repo:quant` on Hugging Face works. Keep the `--alias` and the opencode.json model key in sync. (If this quant ever fails to load with a Vulkan out-of-memory error, UD-IQ3_XXS at ~12.9GB is the smaller fallback; Q4_K_M plus `--n-cpu-moe 48` is the max-quality route.)

## Files and logs

- Install root: `%LOCALAPPDATA%\local-agent` (llama.cpp, downloads, logs, and the computer-use bridge under `mcp\`)
- Setup logs: `%LOCALAPPDATA%\local-agent\logs`
- OpenCode config: `%USERPROFILE%\.config\opencode\opencode.json` (setup backs up any existing one first)
- Model cache: `%USERPROFILE%\.cache\llama.cpp`

## Honest limits

This gets you a real, fast, private coding agent. It does not fully match the frontier subscription agents: multi-step reliability over long tasks is a step down, prompt processing on big repos is slower, and local computer use (UI-TARS, ~47% on OSWorld vs 70s for frontier cloud agents) is for simple GUI tasks, supervised.

<#
.SYNOPSIS
  Starts the local coding model server (llama.cpp) tuned for a 16GB AMD card.
  Leave this window open while you work; close it to stop the server.
  Then, in your project folder, run:  opencode

  Tuning notes:
    The model is Qwen3-Coder-30B-A3B (MoE, ~3B active per token) at
    UD-Q3_K_XL (~13.8GB), fully on the GPU (-ngl 99, nothing offloaded):
    weights 13.8GB + q8_0 KV cache ~1.5GB at 32K context + buffers is
    the whole 16GB card, so close anything else holding VRAM (a game,
    a browser with hardware acceleration) before long sessions. Same
    model setup as the Debian box (start-coding-debian.sh).
    -c 32768      context size, KV cache at q8_0, one slot. Cache size is
                  what decides whether everything stays in VRAM.
    Speculative   n-gram speculation: the server reuses patterns from the
    decoding      context itself to draft tokens and the model verifies
                  them in batches (biggest single speed win on code,
                  ~1.3-1.8x). No draft model: n-gram needs none, which
                  is the route the Debian script takes too. The flags
                  are probed against this build's --help first, so an
                  llama.cpp update can never break startup.
    -ub 1024      bigger prompt micro-batch: faster prompt processing,
                  which is the AMD weak side.
    --no-mmproj   skips the vision projector (about 1GB); pointless for code.
    Reasoning     the model's thinking from earlier turns IS preserved
    preserved     into later ones (the llama.cpp default for this
                  template). It costs some context, but wiping the
                  scratchpad between steps made the agent re-plan the
                  same action in a loop, which costs far more.

  If the load ever fails with a Vulkan out-of-memory error, drop to the
  smaller quant by editing $ModelRepo below to UD-IQ3_XXS (12.9GB). For
  maximum quality instead, Q4_K_M (18.6GB) plus CPU expert offload also
  works but risks the 50 tok/s line: change $ModelRepo to Q4_K_M and add
  '--n-cpu-moe', '48' to the server arguments at the bottom.
#>

$ErrorActionPreference = 'Stop'

$InstallRoot = "$env:LOCALAPPDATA\local-agent"
$ServerExe   = Join-Path $InstallRoot 'llama.cpp\llama-server.exe'
$ModelRepo   = 'unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF:UD-Q3_K_XL'
$ModelAlias  = 'qwen3-coder-30b'
$Port        = 8080

if (-not (Test-Path $ServerExe)) {
    Write-Host 'llama-server not found. Run setup-local-agent.ps1 first.' -ForegroundColor Red
    exit 1
}

# Already running? Then there is nothing to do.
try {
    $h = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/health" -TimeoutSec 2
    if ($h.status -eq 'ok') {
        Write-Host 'Local model server is already running on port 8080. Just run: opencode' -ForegroundColor Green
        exit 0
    }
} catch { }

Write-Host 'Starting local model server (first load takes a bit)...' -ForegroundColor Cyan
Write-Host 'Leave this window open. Press Ctrl+C to stop the server when you are done.'
Write-Host ''

# Optional speed flags, probed against this build's --help so a llama.cpp
# update can never kill startup with an unknown argument. Native-command
# stderr under ErrorActionPreference=Stop becomes a fake fatal error in
# PS 5.1, so the probe runs under Continue inside try/catch (again).
$extraArgs = @()
try {
    $ErrorActionPreference = 'Continue'
    $helpText = (& $ServerExe --help 2>&1 | Out-String)
} catch { $helpText = '' }
$ErrorActionPreference = 'Stop'
# N-gram speculation only (same as the Debian script): the server drafts
# tokens from patterns already in the context and verifies them in
# batches. No second model is downloaded or kept in VRAM.
if ($helpText -match 'ngram-mod') {
    $extraArgs += @('--spec-type', 'ngram-mod')
    Write-Host 'Speculative decoding: on (ngram, no draft model)'
}
# Reasoning preservation stays ON (the llama.cpp default): earlier this
# setup passed --no-reasoning-preserve to save context, but wiping the
# model's thinking between turns made it re-plan and repeat the same
# action in agent loops (seen live 2026-11-09). Context length is
# handled by OpenCode compaction instead.
# Tool calls use the model's built-in chat template via --jinja, same
# as the Debian setup; this model needs no format forcing.

& $ServerExe `
    -hf $ModelRepo `
    --alias $ModelAlias `
    --host 127.0.0.1 --port $Port `
    -c 32768 --jinja `
    -ngl 99 `
    -fa on `
    -ub 1024 `
    --cache-type-k q8_0 --cache-type-v q8_0 --no-mmproj --parallel 1 `
    --repeat-penalty 1.05 `
    @extraArgs

<#
.SYNOPSIS
  PC compute server: serves the coding model to the Mac over the LAN.
  Leave this window open while you work from the Air; Ctrl+C stops it.
  The Mac runs OpenCode and points at http://<this-pc>:8080/v1 with the
  API key from api-key.txt.

  The model is Qwen3-Coder-30B-A3B (MoE, ~3B active per token) at
  UD-Q3_K_XL (~13.8GB), fully on the GPU (-ngl 99), nothing offloaded
  to the CPU. Same model setup as the Debian box.
#>

$ErrorActionPreference = 'Stop'

$InstallRoot = "$env:LOCALAPPDATA\local-agent"
$ServerExe   = Join-Path $InstallRoot 'llama.cpp\llama-server.exe'
$KeyFile     = Join-Path $InstallRoot 'api-key.txt'
$ModelRepo   = 'unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF:UD-Q3_K_XL'
$ModelAlias  = 'qwen3-coder-30b'
$Port        = 8080

if (-not (Test-Path $ServerExe)) { Write-Host 'llama-server not found. Run setup-pc-server.ps1 first.' -ForegroundColor Red; exit 1 }
if (-not (Test-Path $KeyFile))   { Write-Host 'api-key.txt not found. Run setup-pc-server.ps1 first.' -ForegroundColor Red; exit 1 }
$ApiKey = (Get-Content $KeyFile -Raw).Trim()

try {
    $h = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/health" -Headers @{ Authorization = "Bearer $ApiKey" } -TimeoutSec 2
    if ($h.status -eq 'ok') { Write-Host 'Coding server already running on port 8080.' -ForegroundColor Green; exit 0 }
} catch { }

$lanIps = Get-NetIPAddress -AddressFamily IPv4 |
    Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and $_.PrefixOrigin -ne 'WellKnown' } |
    Select-Object -ExpandProperty IPAddress
Write-Host 'Starting PC coding server. Reachable from the Mac at:' -ForegroundColor Cyan
foreach ($ip in $lanIps) { Write-Host "  http://${ip}:$Port/v1" }
Write-Host 'Leave this window open. Ctrl+C stops the server.'
Write-Host ''

# Optional speed flags, probed against this build's --help (same approach
# as start-coding.ps1): speculative decoding. Reasoning preservation
# stays on (see start-coding.ps1 for why).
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
    --host 0.0.0.0 --port $Port `
    -c 32768 --jinja `
    -ngl 99 `
    -fa on `
    -ub 1024 `
    --cache-type-k q8_0 --cache-type-v q8_0 --no-mmproj --parallel 1 `
    --repeat-penalty 1.05 `
    --api-key $ApiKey `
    @extraArgs

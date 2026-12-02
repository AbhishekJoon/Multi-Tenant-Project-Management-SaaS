param([switch]$ReuseRunning, [string]$EnvFile = '.env.supabase.local')
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$runtimePath = Join-Path $projectRoot '.tools/native'
$statePath = Join-Path $runtimePath 'processes.json'
$nodeExe = (Get-Command node.exe).Source
$vite = Join-Path $projectRoot 'frontend/node_modules/vite/bin/vite.js'
if (!(Test-Path -LiteralPath $vite)) { throw 'Run npm.cmd ci in frontend first.' }
$environmentPath = if ([IO.Path]::IsPathRooted($EnvFile)) { $EnvFile } else { Join-Path $projectRoot $EnvFile }
$projectUrl = ''
foreach ($line in Get-Content -LiteralPath $environmentPath) {
  if ($line -match '^SUPABASE_URL=(.*)$') { $projectUrl = $Matches[1].Trim().TrimEnd('/') }
}
$uri = $null
if (![Uri]::TryCreate($projectUrl, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -ne 'https' -or $uri.AbsolutePath -ne '/' -or $uri.Query -or $uri.Fragment -or $uri.UserInfo) {
  throw 'Set SUPABASE_URL to the HTTPS project origin in .env.supabase.local.'
}
$target = "$projectUrl/functions/v1/teamflow-api"
try {
  $health = Invoke-RestMethod -Uri "$target/health" -TimeoutSec 20
  if ($health.status -ne 'UP' -or $health.backend -ne 'supabase') { throw 'Unexpected API health response.' }
} catch { throw 'The Supabase API is unavailable. Deploy teamflow-api and check the project status before starting.' }
if (Test-Path -LiteralPath $statePath) {
  $saved = Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json
  $records = @($saved)
  if ($ReuseRunning -and $records.Count -eq 1 -and $records[0].name -eq 'frontend' -and $records[0].apiTarget -eq $target) {
    $record = $records[0]; $existing = Get-Process -Id $record.id -ErrorAction SilentlyContinue
    if ($existing -and $existing.Path -eq $record.executable -and $existing.StartTime.ToUniversalTime().Ticks -eq $record.ticks) {
      if ((Invoke-WebRequest -UseBasicParsing -Uri 'http://127.0.0.1:5173/api/v1/health' -TimeoutSec 10).StatusCode -eq 200) {
        Write-Output 'TeamFlow is already running: http://localhost:5173 (Supabase backend)'; return
      }
    }
  }
  # Safely replace only recorded project processes. Preserve the old local database.
  & (Join-Path $PSScriptRoot 'stop-local.ps1') -KeepDatabase
}
$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 5173)
try { $listener.Start() } catch { throw 'Port 5173 is occupied by another process.' } finally { $listener.Stop() }
New-Item -ItemType Directory -Path $runtimePath -Force | Out-Null
$previousTarget = $env:TEAMFLOW_API_TARGET
try {
  $env:TEAMFLOW_API_TARGET = $target
  $frontend = Start-Process -FilePath $nodeExe -ArgumentList "`"$vite`" --host 127.0.0.1 --port 5173 --strictPort" -WorkingDirectory (Join-Path $projectRoot 'frontend') -WindowStyle Hidden -RedirectStandardOutput (Join-Path $runtimePath 'frontend.stdout.log') -RedirectStandardError (Join-Path $runtimePath 'frontend.stderr.log') -PassThru
  @{ name='frontend'; id=$frontend.Id; ticks=$frontend.StartTime.ToUniversalTime().Ticks; executable=$nodeExe; database='Supabase'; apiTarget=$target } | ConvertTo-Json | Set-Content -LiteralPath $statePath
  $ready = $false
  for ($attempt=0; $attempt -lt 40; $attempt++) {
    if ($frontend.HasExited) { throw 'Frontend exited. Check .tools/native/frontend.stderr.log.' }
    try { if ((Invoke-WebRequest -UseBasicParsing -Uri 'http://127.0.0.1:5173/api/v1/health' -TimeoutSec 3).StatusCode -eq 200) { $ready=$true; break } } catch {}
    Start-Sleep -Milliseconds 250
  }
  if (!$ready) { throw 'Frontend did not become ready.' }
  Write-Output 'TeamFlow is running: http://localhost:5173'
  Write-Output 'Backend: Supabase Edge Functions + Database + Auth. Java and Docker are not required.'
} catch {
  & (Join-Path $PSScriptRoot 'stop-local.ps1') -KeepDatabase
  throw
} finally { $env:TEAMFLOW_API_TARGET = $previousTarget }

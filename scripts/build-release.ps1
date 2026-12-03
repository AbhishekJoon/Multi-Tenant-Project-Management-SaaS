param([switch]$SkipFrontendBuild)
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$releaseRoot = Join-Path $projectRoot '.tools/release'
$stagingRoot = Join-Path $releaseRoot ('stage-' + [Guid]::NewGuid().ToString('N'))
if (!$SkipFrontendBuild) {
  Push-Location (Join-Path $projectRoot 'frontend')
  try {
    & npm.cmd run build
    if ($LASTEXITCODE -ne 0) { throw 'Frontend release build failed.' }
  } finally { Pop-Location }
}
$frontendOutput = Join-Path $projectRoot 'frontend/dist'
if (!(Test-Path -LiteralPath (Join-Path $frontendOutput 'index.html'))) { throw 'Build the frontend before packaging the release.' }
New-Item -ItemType Directory -Path $stagingRoot -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $projectRoot 'backend/pom.xml') -Destination (Join-Path $stagingRoot 'pom.xml')
Copy-Item -LiteralPath (Join-Path $projectRoot 'backend/src') -Destination (Join-Path $stagingRoot 'src') -Recurse
$staticRoot = Join-Path $stagingRoot 'src/main/resources/static'
New-Item -ItemType Directory -Path $staticRoot -Force | Out-Null
Get-ChildItem -LiteralPath $frontendOutput | Copy-Item -Destination $staticRoot -Recurse
Push-Location (Join-Path $projectRoot 'backend')
try {
  & ./mvnw.cmd -B -ntp -f (Join-Path $stagingRoot 'pom.xml') package -DskipTests
  if ($LASTEXITCODE -ne 0) { throw 'Backend release build failed.' }
} finally { Pop-Location }
$artifact = Join-Path $releaseRoot 'teamflow.jar'
Copy-Item -LiteralPath (Join-Path $stagingRoot 'target/teamflow-0.1.0-SNAPSHOT.jar') -Destination $artifact -Force
Write-Output "Standalone release: $artifact"

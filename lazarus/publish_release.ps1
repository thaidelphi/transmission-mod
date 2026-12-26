<#
.SYNOPSIS
  Build (optional) and upload transmission_laz.exe to GitHub Releases (thaidelphi/transmission-mod).
.DESCRIPTION
  Uses Git Credential Manager (`git credential fill`) for authentication so no token is stored in the repo.
  -Bump increments the patch version in lazarus/uUpdater.pas (e.g. 1.0.0 -> 1.0.1) and recompiles transmission_laz.exe.
  -Notes allows specifying custom release notes.
#>
param(
  [switch]$Bump,
  [string]$Version = "",
  [string]$Notes = "Build update for transmission_laz.exe",
  [switch]$SkipCompile
)

$ErrorActionPreference = "Stop"
$LazDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoDir = Split-Path -Parent $LazDir
$UpdaterPas = Join-Path $LazDir "uUpdater.pas"
$ExePath = Join-Path $LazDir "transmission_laz.exe"
$OwnerRepo = "thaidelphi/transmission-mod"

# 1. Determine version from uUpdater.pas
$UpdaterText = [System.IO.File]::ReadAllText($UpdaterPas, [System.Text.Encoding]::UTF8)
if ($UpdaterText -notmatch "APP_UPDATE_VERSION\s*=\s*'(\d+)\.(\d+)\.(\d+)'") {
  throw "Could not find APP_UPDATE_VERSION in $UpdaterPas"
}
$Maj = [int]$Matches[1]
$Min = [int]$Matches[2]
$Pat = [int]$Matches[3]

if ($Version -ne "") {
  $TargetVer = $Version.TrimStart('v')
} elseif ($Bump) {
  $Pat++
  $TargetVer = "$Maj.$Min.$Pat"
} else {
  $TargetVer = "$Maj.$Min.$Pat"
}

$CurrentVer = "$Maj.$Min.$Pat"
if ($TargetVer -ne $CurrentVer) {
  $NewText = $UpdaterText -replace "APP_UPDATE_VERSION\s*=\s*'\d+\.\d+\.\d+'", "APP_UPDATE_VERSION        = '$TargetVer'"
  [System.IO.File]::WriteAllText($UpdaterPas, $NewText, [System.Text.UTF8Encoding]::new($false))
  Write-Host "Updated APP_UPDATE_VERSION: $CurrentVer -> $TargetVer"
}

# 2. Compile transmission_laz.exe unless -SkipCompile
if (-not $SkipCompile) {
  $env:PATH = "C:\msys64\ucrt64\bin;C:\msys64\usr\bin;C:\lazarus\fpc\3.2.2\bin\x86_64-win64;" + $env:PATH
  Push-Location $LazDir
  try {
    Remove-Item (Join-Path $LazDir "lib\x86_64-win64\transmission_laz*") -Force -EA SilentlyContinue
    & "C:\lazarus\fpc\3.2.2\bin\x86_64-win64\fpc.exe" "-MObjFPC" "-Scghi" "-O2" "-Xs" "-l" "-vewnhibq" "-Filib\x86_64-win64" "-FuC:\lazarus\lcl\units\x86_64-win64\win32" "-FuC:\lazarus\lcl\units\x86_64-win64" "-FuC:\lazarus\components\lazutils\lib\x86_64-win64" "-FuC:\lazarus\packager\units\x86_64-win64" "-Fu." "-FUlib\x86_64-win64" "-FE." "-otransmission_laz.exe" "-dLCL" "-dLCLwin32" "transmission_laz.lpr"
    if ($LASTEXITCODE -ne 0) { throw "FPC compilation failed with exit code $LASTEXITCODE" }
  } finally {
    Pop-Location
  }
}

if (-not (Test-Path $ExePath)) {
  throw "Executable not found: $ExePath"
}

# 3. Get GitHub token from git credential helper
$CredInput = "protocol=https`nhost=github.com`n`n"
$CredOut = $CredInput | git credential fill
$TokenLine = ($CredOut | Where-Object { $_ -match '^password=' }) | Select-Object -First 1
if (-not $TokenLine) {
  throw "No GitHub token found in git credential helper."
}
$Token = $TokenLine -replace '^password=', ''

$Headers = @{
  Authorization = "Bearer $Token"
  Accept        = "application/vnd.github+json"
  "User-Agent"  = "transmission-laz-release"
}

$Tag = "v$TargetVer"
$Rel = $null
try {
  $Rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$OwnerRepo/releases/tags/$Tag" -Method Get -Headers $Headers
} catch {
  $Rel = $null
}

if ($null -eq $Rel) {
  $CreateBody = @{
    tag_name         = $Tag
    target_commitish = "main"
    name             = "Transmission Lazarus $Tag"
    body             = $Notes
    draft            = $false
    prerelease       = $false
  } | ConvertTo-Json
  $Rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$OwnerRepo/releases" -Method Post -Headers $Headers -Body $CreateBody -ContentType "application/json"
  Write-Host "Created GitHub Release $Tag (ID=$($Rel.id))"
} else {
  # Delete existing transmission_laz.exe asset if re-uploading to same tag
  foreach ($Existing in $Rel.assets) {
    if ($Existing.name -eq "transmission_laz.exe") {
      Invoke-RestMethod -Uri "https://api.github.com/repos/$OwnerRepo/releases/assets/$($Existing.id)" -Method Delete -Headers $Headers | Out-Null
      Write-Host "Removed previous asset $($Existing.name) from $Tag"
    }
  }
}

$UploadUrl = ($Rel.upload_url -replace '\{\?name,label\}$', '') + "?name=transmission_laz.exe"
$Bytes = [System.IO.File]::ReadAllBytes($ExePath)
$Asset = Invoke-RestMethod -Uri $UploadUrl -Method Post -Headers $Headers -Body $Bytes -ContentType "application/octet-stream"
Write-Host "Uploaded $($Asset.name) ($($Asset.size) bytes) -> $($Asset.browser_download_url)"

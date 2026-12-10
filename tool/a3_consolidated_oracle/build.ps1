param(
  [Parameter(Mandatory=$true)][string]$OutputDirectory,
  [Parameter(Mandatory=$true)][string]$JavaHome,
  [Parameter(Mandatory=$true)][string]$FrozenSource,
  [string]$AndroidSdk = "$env:LOCALAPPDATA/Android/Sdk",
  [string]$DebugKeystore = "$env:USERPROFILE/.android/debug.keystore",
  [string]$Python = 'python'
)
$ErrorActionPreference = 'Stop'
& $Python -B "$PSScriptRoot/prepare_build.py" `
  --output-directory $OutputDirectory --java-home $JavaHome --frozen-source $FrozenSource `
  --android-sdk $AndroidSdk --debug-keystore $DebugKeystore
if ($LASTEXITCODE -ne 0) { throw "A3 build failed ($LASTEXITCODE)" }

param(
  [Parameter(Mandatory=$true)][string]$OutputDirectory,
  [string]$TempRoot = "$env:SystemDrive/Temp",
  [string]$AndroidSdk = "$env:LOCALAPPDATA/Android/Sdk",
  [string]$JavaHome,
  [string]$RustToolchain = 'stable',
  [string]$Flutter = 'flutter.bat',
  [string]$Python = 'python',
  [switch]$PrepareOnly
)
$ErrorActionPreference = 'Stop'
if (!$JavaHome) {
  $jbr = "$env:LOCALAPPDATA/Programs/Android Studio/jbr"
  $JavaHome = if (Test-Path "$jbr/bin/java.exe") { $jbr } else { $env:JAVA_HOME }
}
if ([string]::IsNullOrWhiteSpace($JavaHome)) { throw 'Pass -JavaHome for the Android build JDK.' }
$options = @('--output-directory', $OutputDirectory, '--temp-root', $TempRoot,
  '--android-sdk', $AndroidSdk, '--java-home', $JavaHome.Trim(),
  '--rust-toolchain', $RustToolchain, '--flutter', $Flutter)
if ($PrepareOnly) { $options += '--prepare-only' }
& $Python -B "$PSScriptRoot/build.py" @options
if ($LASTEXITCODE -ne 0) { throw "Spec 133 companion build failed ($LASTEXITCODE)" }

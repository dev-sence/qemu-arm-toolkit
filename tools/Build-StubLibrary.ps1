<#
.SYNOPSIS
Compile an ARM32 LD_PRELOAD stub library using QEMU + armhf Alpine chroot.

.DESCRIPTION
Boots a temporary QEMU instance with an armhf Alpine chroot, compiles the
specified C source into an ARM32 shared library (.so), and extracts the
result via base64-encoded serial output.

.PARAMETER SourceFile
Path to the C source file to compile.

.PARAMETER OutputFile
Path to write the compiled .so file.

.PARAMETER TargetLibc
Path to the target system's libc.so.6 (for linking). If not provided,
links against musl libc from the armhf chroot.

.PARAMETER ExtraFlags
Extra gcc flags (e.g., "-DSOME_DEFINE").

.PARAMETER Config
Path to project config JSON (optional).

.EXAMPLE
.\tools\Build-StubLibrary.ps1 -SourceFile .\src\stubs\mystub.c -OutputFile .\build\libstub.so
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SourceFile,
    [Parameter(Mandatory)][string]$OutputFile,
    [string]$TargetLibc,
    [string]$ExtraFlags = "",
    [string]$Config
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$bootDir = "$root\boot"

Import-Module "$root\src\core\QemuManager.psm1" -Force
Import-Module "$root\src\core\CpioBuilder.psm1" -Force
Import-Module "$root\src\core\InitScriptBuilder.psm1" -Force
Import-Module "$root\src\core\AlpineBootstrap.psm1" -Force

# Ensure boot files exist
$kernel = "$bootDir\vmlinuz-virt"
$baseInitrd = "$bootDir\initramfs-virt"
$armhfRootfs = "$bootDir\armhf-rootfs.tar.gz"

if (-not (Test-Path $kernel) -or -not (Test-Path $baseInitrd)) {
    Write-Host "Boot files not found. Running Setup-Environment..." -ForegroundColor Yellow
    & "$root\tools\Setup-Environment.ps1"
}

# Read source file
$sourceContent = [System.IO.File]::ReadAllBytes((Resolve-Path $SourceFile))
$sourceName = Split-Path -Leaf $SourceFile
$outputName = Split-Path -Leaf $OutputFile

Write-Host "`n=== Building ARM32 stub library ===" -ForegroundColor Cyan
Write-Host "Source: $SourceFile ($($sourceContent.Length) bytes)"
Write-Host "Output: $OutputFile"

# Build compile commands
$linkCmd = if ($TargetLibc) {
    "ld -shared -o $outputName stub.o /target-libc/libc.so.6"
}
else {
    "CC1DIR=`$(dirname `$(find /usr -name cc1)); gcc -B`"`$CC1DIR`" -shared -fPIC -o $outputName stub.c"
}

$compileCommands = @(
    "CC1DIR=`$(dirname `$(find /usr -name cc1 2>/dev/null))",
    "echo `"CC1 dir: `$CC1DIR`"",
    "ls -la /build/",
    "gcc -B`"`$CC1DIR`" -fPIC -c -o stub.o $sourceName $ExtraFlags 2>&1",
    "if [ `$? -ne 0 ]; then echo 'COMPILE FAILED'; exit 1; fi",
    $linkCmd + " 2>&1",
    "if [ `$? -ne 0 ]; then echo 'LINK FAILED'; exit 1; fi",
    "ls -la $outputName",
    "file $outputName"
)

# Generate init script
$buildConfig = @{
    ArmhfRootfs = "/armhf-rootfs.tar.gz"
    SourceFiles = @(
        @{ Name = $sourceName; InitrdPath = "/src/$sourceName" }
    )
    CompileCommands = $compileCommands
    OutputFile = $outputName
    Packages = "build-base linux-headers"
}
$initScript = New-BuildInitScript -Config $buildConfig
$initBytes = [System.Text.Encoding]::UTF8.GetBytes($initScript.Replace("`r`n", "`n"))

# Build initrd with source file and armhf rootfs embedded
$serialFile = "$root\boot\_build_serial.txt"
if (Test-Path $serialFile) { Remove-Item $serialFile -Force }

$entries = @(
    @{ Path = "init"; Content = $initBytes; Mode = 0x81ED }
    @{ Path = "src/$sourceName"; Content = $sourceContent; Mode = 0x81A4 }
    @{ Path = "armhf-rootfs.tar.gz"; SourceFile = $armhfRootfs; Mode = 0x81A4 }
)

$initrdPath = "$root\boot\_build_initrd"
New-Initrd -Entries $entries -OutputPath $initrdPath -BaseInitrd $baseInitrd

# Build QEMU launcher script (needs admin for raw disk access or not)
$launcherScript = @"
`$qemu = "$((Find-Qemu))"
& `$qemu ``
    -machine virt -cpu cortex-a57 -m 1024 ``
    -kernel "$kernel" ``
    -initrd "$initrdPath" ``
    -append "console=ttyAMA0 quiet" ``
    -netdev user,id=net0 -device virtio-net-pci,netdev=net0 ``
    -nographic ``
    -serial "file:$serialFile" ``
    2>&1
"@

$launcherPath = "$root\boot\_build_launcher.ps1"
$launcherScript | Set-Content -Path $launcherPath -Encoding UTF8

Write-Host "`nLaunching build QEMU..."
Start-Process powershell -ArgumentList "-ExecutionPolicy Bypass -File `"$launcherPath`"" -Wait

# Extract base64 output
if (-not (Test-Path $serialFile)) {
    Write-Error "Build failed: no serial output"
    exit 1
}

$serial = Get-Content $serialFile -Raw
if ($serial -match '===BASE64_OUTPUT_START===\s*([\s\S]*?)\s*===BASE64_OUTPUT_END===') {
    $b64 = $Matches[1].Trim() -replace '\s+', ''

    if ($b64 -match '^ERROR:') {
        Write-Error "Build failed: $b64"
        exit 1
    }

    $bytes = [System.Convert]::FromBase64String($b64)
    $outDir = Split-Path -Parent $OutputFile
    if ($outDir -and -not (Test-Path $outDir)) {
        New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    }
    [System.IO.File]::WriteAllBytes((Join-Path (Get-Location) $OutputFile), $bytes)

    Write-Host "`n=== Build successful ===" -ForegroundColor Green
    Write-Host "Output: $OutputFile ($($bytes.Length) bytes)"
}
else {
    Write-Host "`nSerial output (last 30 lines):" -ForegroundColor Yellow
    Get-Content $serialFile | Select-Object -Last 30
    Write-Error "Build failed: could not find base64 output in serial"
    exit 1
}

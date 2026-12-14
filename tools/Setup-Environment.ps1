<#
.SYNOPSIS
Download and setup Alpine Linux boot files for QEMU ARM emulation.

.DESCRIPTION
Downloads Alpine Linux kernel, initramfs, modloop, and armhf rootfs
to the boot/ directory. These are cached and reused across sessions.

.EXAMPLE
.\tools\Setup-Environment.ps1
.\tools\Setup-Environment.ps1 -Force   # re-download everything
#>
[CmdletBinding()]
param(
    [switch]$Force,
    [string]$Branch = "v3.21"
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$bootDir = "$root\boot"

Import-Module "$root\src\core\AlpineBootstrap.psm1" -Force

Write-Host "`n=== qemu-arm-toolkit: Environment Setup ===" -ForegroundColor Cyan

# Check QEMU
try {
    Import-Module "$root\src\core\QemuManager.psm1" -Force
    $qemu = Find-Qemu
    Write-Host "[OK] QEMU found: $qemu" -ForegroundColor Green
}
catch {
    Write-Host "[!!] QEMU not found. Install from https://www.qemu.org/download/#windows" -ForegroundColor Red
    exit 1
}

# Check 7-Zip (useful for initrd manipulation)
if (Test-Path "C:\Program Files\7-Zip\7z.exe") {
    Write-Host "[OK] 7-Zip found" -ForegroundColor Green
}
else {
    Write-Host "[--] 7-Zip not found (optional, for initrd inspection)" -ForegroundColor Yellow
}

# Download boot files
Write-Host "`n--- Downloading Alpine Linux boot files ---"
$bootFiles = Get-AlpineBootFiles -BootDir $bootDir -Branch $Branch -Force:$Force

foreach ($key in $bootFiles.Keys) {
    $size = [math]::Round((Get-Item $bootFiles[$key]).Length / 1MB, 1)
    Write-Host "[OK] $key : $($bootFiles[$key]) (${size} MB)" -ForegroundColor Green
}

# Download armhf rootfs for cross-compilation
Write-Host "`n--- Downloading armhf rootfs for cross-compilation ---"
$armhf = Get-ArmhfRootfs -BootDir $bootDir -Branch $Branch -Force:$Force
if ($armhf) {
    $size = [math]::Round((Get-Item $armhf).Length / 1MB, 1)
    Write-Host "[OK] armhf rootfs: $armhf (${size} MB)" -ForegroundColor Green
}

Write-Host "`n=== Setup complete ===" -ForegroundColor Cyan
Write-Host "Boot files are in: $bootDir"
Write-Host "Next: Create a project config and use the toolkit tools."

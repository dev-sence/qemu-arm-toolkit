<#
.SYNOPSIS
Boot an ARM binary with LD_PRELOAD in QEMU.

.DESCRIPTION
Creates a boot initrd with the specified kernel modules, stub library,
and configuration, then launches QEMU to run the ARM binary.

.PARAMETER ConfigFile
Path to a JSON config file describing the boot setup.

.PARAMETER Display
Display mode: sdl (graphical window) or serial (text only). Default: serial.

.PARAMETER Timeout
Seconds before automatic poweroff. Default: 120.

.EXAMPLE
.\tools\Start-ArmBoot.ps1 -ConfigFile .\examples\tj-k2\config.json -Display sdl
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ConfigFile,
    [ValidateSet("sdl", "serial")][string]$Display = "serial",
    [int]$Timeout = 120
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$bootDir = "$root\boot"

Import-Module "$root\src\core\QemuManager.psm1" -Force
Import-Module "$root\src\core\CpioBuilder.psm1" -Force
Import-Module "$root\src\core\InitScriptBuilder.psm1" -Force

# Load config
$config = Get-Content $ConfigFile -Raw | ConvertFrom-Json

Write-Host "`n=== qemu-arm-toolkit: ARM Boot ===" -ForegroundColor Cyan
Write-Host "Config: $ConfigFile"
Write-Host "Display: $Display"

# Resolve paths relative to config file
$configDir = Split-Path -Parent (Resolve-Path $ConfigFile)
function Resolve-ConfigPath($p) {
    if ([System.IO.Path]::IsPathRooted($p)) { return $p }
    return Join-Path $configDir $p
}

$kernel = if ($config.kernel) { Resolve-ConfigPath $config.kernel } else { "$bootDir\vmlinuz-virt" }
$baseInitrd = if ($config.baseInitrd) { Resolve-ConfigPath $config.baseInitrd } else { "$bootDir\initramfs-virt" }

# Build initrd entries
$entries = @()
$inode = 100

# Init script
$bootConfig = @{
    Modules = @($config.modules)
    Timeout = $Timeout
    BinaryPath = $config.binaryPath
    StubLibrary = if ($config.stubLibrary) { $config.stubLibrary.targetPath } else { "" }
}

if ($config.partitions) {
    $bootConfig.Partitions = @($config.partitions | ForEach-Object {
        @{ MountPoint = $_.mountPoint; Device = $_.device; FsType = $_.fsType; ReadOnly = $_.readOnly }
    })
}

if ($config.kernelModule) {
    $bootConfig.KernelModule = $config.kernelModule.targetPath
}

if ($config.deviceNodes) {
    $bootConfig.DeviceNodes = @($config.deviceNodes | ForEach-Object {
        @{ Path = $_.path; Major = $_.major; Minor = $_.minor }
    })
}

if ($config.binaryPatches) {
    $bootConfig.BinaryPatches = @($config.binaryPatches | ForEach-Object {
        @{ Offset = [convert]::ToInt64($_.offset, 16); Bytes = @($_.bytes) }
    })
}

if ($config.preRunCommands) {
    $bootConfig.PreRunCommands = @($config.preRunCommands)
}

$initScript = New-BootInitScript -Config $bootConfig
$initBytes = [System.Text.Encoding]::UTF8.GetBytes($initScript.Replace("`r`n", "`n"))
$entries += @{ Path = "init"; Content = $initBytes; Mode = 0x81ED }

# Add stub library
if ($config.stubLibrary -and $config.stubLibrary.sourcePath) {
    $soPath = Resolve-ConfigPath $config.stubLibrary.sourcePath
    if (Test-Path $soPath) {
        $targetPath = $config.stubLibrary.targetPath.TrimStart('/')
        $entries += @{ Path = $targetPath; SourceFile = $soPath; Mode = 0x81ED }
        Write-Host "Including stub library: $soPath -> /$targetPath"
    }
}

# Add kernel module
if ($config.kernelModule -and $config.kernelModule.sourcePath) {
    $koPath = Resolve-ConfigPath $config.kernelModule.sourcePath
    if (Test-Path $koPath) {
        $targetPath = $config.kernelModule.targetPath.TrimStart('/')
        $entries += @{ Path = $targetPath; SourceFile = $koPath; Mode = 0x81A4 }
        Write-Host "Including kernel module: $koPath -> /$targetPath"
    }
}

# Add extra files
if ($config.extraFiles) {
    foreach ($ef in $config.extraFiles) {
        $efPath = Resolve-ConfigPath $ef.sourcePath
        if (Test-Path $efPath) {
            $targetPath = $ef.targetPath.TrimStart('/')
            $entries += @{ Path = $targetPath; SourceFile = $efPath; Mode = 0x81A4 }
        }
    }
}

# Build initrd
$initrdPath = "$bootDir\_boot_initrd"
New-Initrd -Entries $entries -OutputPath $initrdPath -BaseInitrd $baseInitrd

# Serial output
$serialFile = "$root\boot\_boot_serial.txt"
if (Test-Path $serialFile) { Remove-Item $serialFile -Force }

# Build QEMU command
$qemuPath = Find-Qemu
$qemuConfig = @{
    QemuPath = $qemuPath
    Kernel = $kernel
    Initrd = $initrdPath
    Append = "console=ttyAMA0 quiet"
    Memory = if ($config.memory) { $config.memory } else { "1024" }
    SerialFile = $serialFile
    RequireAdmin = [bool]$config.requireAdmin
    Drives = @()
}

if ($config.drives) {
    foreach ($d in $config.drives) {
        $drive = @{
            File = Resolve-ConfigPath $d.file
            Format = if ($d.format) { $d.format } else { "raw" }
            Interface = if ($d.interface) { $d.interface } else { "virtio" }
        }
        if ($d.snapshot) { $drive.Snapshot = $true }
        if ($d.readOnly) { $drive.ReadOnly = $true }
        $qemuConfig.Drives += $drive
    }
}

if ($Display -eq "sdl") {
    $qemuConfig.Display = "sdl"
    $qemuConfig.GpuDevice = if ($config.gpuDevice) { $config.gpuDevice } else { "virtio-gpu-pci" }
}

if ($config.network -eq $false) {
    $qemuConfig.Network = $false
}

Write-Host "`nLaunching QEMU..."
$launcherContent = @"
`$qemu = "$qemuPath"
`$args = @(
$(($qemuConfig | ForEach-Object { (New-QemuArgs -Config $qemuConfig) | ForEach-Object { "    `"$_`"" } }) -join ",`n")
)
# Direct launch for simplicity
"@

# Generate launcher script
$argString = (New-QemuArgs -Config $qemuConfig) -join " "
$launcherScript = "& `"$qemuPath`" $argString 2>&1"
$launcherPath = "$bootDir\_boot_launcher.ps1"
$launcherScript | Set-Content -Path $launcherPath -Encoding UTF8

if ($config.requireAdmin) {
    Start-Process powershell -Verb RunAs -ArgumentList "-ExecutionPolicy Bypass -File `"$launcherPath`"" -Wait
}
else {
    powershell -ExecutionPolicy Bypass -File $launcherPath
}

Write-Host "`n=== Boot session ended ===" -ForegroundColor Cyan
if (Test-Path $serialFile) {
    $size = (Get-Item $serialFile).Length
    Write-Host "Serial output: $serialFile ($size bytes)"
    Write-Host "`nLast 20 lines:"
    Get-Content $serialFile | Select-Object -Last 20
}

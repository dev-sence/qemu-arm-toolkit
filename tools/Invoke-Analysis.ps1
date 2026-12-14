<#
.SYNOPSIS
Analyze an ARM binary using QEMU + armhf binutils.

.DESCRIPTION
Boots a temporary QEMU instance with armhf Alpine + binutils to analyze
ARM32 binaries. Supports disassembly, symbol listing, string search, and
custom analysis commands.

.PARAMETER BinaryPath
Path to the ARM binary to analyze (on the target filesystem).

.PARAMETER ConfigFile
Path to project config JSON (for disk/partition setup).

.PARAMETER Commands
Array of analysis commands to run. Each is a hashtable with Label and Command.

.PARAMETER DisassembleRange
Quick disassembly: "startVA-endVA" (hex), e.g. "0x5dc600-0x5dca00".

.PARAMETER ListSymbols
List dynamic symbols from the binary.

.PARAMETER SearchStrings
Search for specific strings in the binary.

.EXAMPLE
.\tools\Invoke-Analysis.ps1 -ConfigFile .\examples\tj-k2\config.json -DisassembleRange "0x5dc600-0x5dca00"
#>
[CmdletBinding()]
param(
    [string]$ConfigFile,
    [string]$BinaryPath,
    [hashtable[]]$Commands,
    [string]$DisassembleRange,
    [switch]$ListSymbols,
    [string[]]$SearchStrings
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$bootDir = "$root\boot"

Import-Module "$root\src\core\QemuManager.psm1" -Force
Import-Module "$root\src\core\CpioBuilder.psm1" -Force
Import-Module "$root\src\core\InitScriptBuilder.psm1" -Force

# Load config
$config = $null
if ($ConfigFile) {
    $config = Get-Content $ConfigFile -Raw | ConvertFrom-Json
    if (-not $BinaryPath -and $config.binaryPath) {
        $BinaryPath = $config.binaryPath
    }
}

$configDir = if ($ConfigFile) { Split-Path -Parent (Resolve-Path $ConfigFile) } else { Get-Location }
function Resolve-ConfigPath($p) {
    if ([System.IO.Path]::IsPathRooted($p)) { return $p }
    return Join-Path $configDir $p
}

Write-Host "`n=== qemu-arm-toolkit: Binary Analysis ===" -ForegroundColor Cyan

# Build analysis commands
$analysisCommands = [System.Collections.Generic.List[hashtable]]::new()

if ($ListSymbols) {
    $analysisCommands.Add(@{
        Label = "Dynamic symbols"
        Command = "readelf -Ws `$BIN | head -100"
    })
    $analysisCommands.Add(@{
        Label = "ELF headers"
        Command = "readelf -h `$BIN"
    })
}

if ($DisassembleRange) {
    $parts = $DisassembleRange -split '-'
    $startAddr = $parts[0]
    $endAddr = $parts[1]
    $analysisCommands.Add(@{
        Label = "Disassembly $startAddr - $endAddr"
        Command = "objdump -D -M force-thumb -j .text --start-address=$startAddr --stop-address=$endAddr `$BIN 2>&1"
    })
}

if ($SearchStrings) {
    foreach ($s in $SearchStrings) {
        $analysisCommands.Add(@{
            Label = "Search: $s"
            Command = "strings -t x `$BIN | grep -i '$s' | head -20"
        })
    }
}

if ($Commands) {
    $analysisCommands.AddRange($Commands)
}

if ($analysisCommands.Count -eq 0) {
    $analysisCommands.Add(@{ Label = "ELF info"; Command = "readelf -h `$BIN" })
    $analysisCommands.Add(@{ Label = "Sections"; Command = "readelf -S `$BIN | head -40" })
    $analysisCommands.Add(@{ Label = "Dynamic symbols (first 50)"; Command = "readelf -Ws `$BIN | head -50" })
}

# Build analysis config
$analysisConfig = @{
    ArmhfRootfs = "/armhf-rootfs.tar.gz"
    BinaryPath = $BinaryPath
    Commands = $analysisCommands.ToArray()
}

if ($config -and $config.partitions) {
    $analysisConfig.Partitions = @($config.partitions | ForEach-Object {
        @{ MountPoint = $_.mountPoint; Device = $_.device; FsType = $_.fsType }
    })
}

$initScript = New-AnalysisInitScript -Config $analysisConfig
$initBytes = [System.Text.Encoding]::UTF8.GetBytes($initScript.Replace("`r`n", "`n"))

# Build initrd
$kernel = if ($config -and $config.kernel) { Resolve-ConfigPath $config.kernel } else { "$bootDir\vmlinuz-virt" }
$baseInitrd = "$bootDir\initramfs-virt"
$armhfRootfs = "$bootDir\armhf-rootfs.tar.gz"

$entries = @(
    @{ Path = "init"; Content = $initBytes; Mode = 0x81ED }
    @{ Path = "armhf-rootfs.tar.gz"; SourceFile = $armhfRootfs; Mode = 0x81A4 }
)

$initrdPath = "$bootDir\_analysis_initrd"
New-Initrd -Entries $entries -OutputPath $initrdPath -BaseInitrd $baseInitrd

# Serial output
$serialFile = "$root\boot\_analysis_serial.txt"
if (Test-Path $serialFile) { Remove-Item $serialFile -Force }

# Launch
$qemuPath = Find-Qemu
$launcherArgs = @(
    "-machine virt -cpu cortex-a57 -m 1024",
    "-kernel `"$kernel`"",
    "-initrd `"$initrdPath`"",
    "-append `"console=ttyAMA0 quiet`"",
    "-netdev user,id=net0 -device virtio-net-pci,netdev=net0",
    "-nographic",
    "-serial `"file:$serialFile`""
)

# Add drives
if ($config -and $config.drives) {
    foreach ($d in $config.drives) {
        $file = Resolve-ConfigPath $d.file
        $driveStr = "file=$file,format=$($d.format)"
        if ($d.interface) { $driveStr += ",if=$($d.interface)" }
        if ($d.snapshot) { $driveStr += ",snapshot=on" }
        $launcherArgs += "-drive `"$driveStr`""
    }
}

$launcherScript = "& `"$qemuPath`" $($launcherArgs -join ' ') 2>&1"
$launcherPath = "$bootDir\_analysis_launcher.ps1"
$launcherScript | Set-Content -Path $launcherPath -Encoding UTF8

Write-Host "Launching analysis QEMU..."
$requireAdmin = $config -and $config.requireAdmin
if ($requireAdmin) {
    Start-Process powershell -Verb RunAs -ArgumentList "-ExecutionPolicy Bypass -File `"$launcherPath`"" -Wait
}
else {
    powershell -ExecutionPolicy Bypass -File $launcherPath
}

Write-Host "`n=== Analysis complete ===" -ForegroundColor Cyan
if (Test-Path $serialFile) {
    $content = Get-Content $serialFile -Raw
    $size = $content.Length
    Write-Host "Serial output: $serialFile ($size chars)"
    Write-Host ""
    Write-Output $content
}

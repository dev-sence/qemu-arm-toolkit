# QemuManager.psm1 — Manage QEMU aarch64 instances for ARM emulation on Windows

$script:QemuInstances = @{}

function Find-Qemu {
    <#
    .SYNOPSIS
    Locate qemu-system-aarch64.exe on the system.
    #>
    [CmdletBinding()]
    param([string]$PreferredPath)

    if ($PreferredPath -and (Test-Path $PreferredPath)) { return $PreferredPath }

    $candidates = @(
        "C:\Program Files\qemu\qemu-system-aarch64.exe",
        "C:\Program Files (x86)\qemu\qemu-system-aarch64.exe",
        "$env:LOCALAPPDATA\Programs\qemu\qemu-system-aarch64.exe"
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) { return $c }
    }

    $inPath = Get-Command qemu-system-aarch64.exe -ErrorAction SilentlyContinue
    if ($inPath) { return $inPath.Source }

    throw "qemu-system-aarch64.exe not found. Install QEMU or set QemuPath in config."
}

function New-QemuArgs {
    <#
    .SYNOPSIS
    Build QEMU command-line arguments from a configuration hashtable.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config
    )

    $args = [System.Collections.Generic.List[string]]::new()

    # Machine
    $machine = if ($Config.Machine) { $Config.Machine } else { "virt" }
    $cpu = if ($Config.Cpu) { $Config.Cpu } else { "cortex-a57" }
    $memory = if ($Config.Memory) { $Config.Memory } else { "1024" }
    $args.AddRange([string[]]@("-machine", $machine, "-cpu", $cpu, "-m", $memory))

    # Kernel + initrd
    if ($Config.Kernel) {
        $args.AddRange([string[]]@("-kernel", $Config.Kernel))
    }
    if ($Config.Initrd) {
        $args.AddRange([string[]]@("-initrd", $Config.Initrd))
    }
    if ($Config.Append) {
        $args.AddRange([string[]]@("-append", $Config.Append))
    }

    # Drives
    if ($Config.Drives) {
        foreach ($drive in $Config.Drives) {
            $driveStr = "file=$($drive.File),format=$($drive.Format)"
            if ($drive.Interface) { $driveStr += ",if=$($drive.Interface)" }
            if ($drive.Snapshot) { $driveStr += ",snapshot=on" }
            if ($drive.ReadOnly) { $driveStr += ",readonly=on" }
            $args.AddRange([string[]]@("-drive", $driveStr))
        }
    }

    # Display
    $display = if ($Config.Display) { $Config.Display } else { "none" }
    if ($display -eq "sdl") {
        # SDL window for graphical output
        if ($Config.GpuDevice) {
            $args.AddRange([string[]]@("-device", $Config.GpuDevice))
        }
    }
    elseif ($display -eq "none") {
        $args.Add("-nographic")
    }

    # Network
    if ($Config.Network -ne $false) {
        $netModel = if ($Config.NetModel) { $Config.NetModel } else { "virtio-net-pci" }
        $args.AddRange([string[]]@("-netdev", "user,id=net0", "-device", "$netModel,netdev=net0"))
    }
    else {
        $args.Add("-nic none")
    }

    # Serial
    if ($Config.SerialFile) {
        $args.AddRange([string[]]@("-serial", "file:$($Config.SerialFile)"))
    }

    # Extra args
    if ($Config.ExtraArgs) {
        $args.AddRange([string[]]$Config.ExtraArgs)
    }

    return $args.ToArray()
}

function Start-QemuInstance {
    <#
    .SYNOPSIS
    Launch a QEMU instance. Returns a session object for monitoring.

    .PARAMETER Config
    Hashtable with QEMU configuration. Keys:
      Kernel, Initrd, Append, Machine, Cpu, Memory,
      Drives (array of @{File; Format; Interface; Snapshot; ReadOnly}),
      Display (sdl|none), GpuDevice, Network ($true/$false), NetModel,
      SerialFile, ExtraArgs, QemuPath, RequireAdmin

    .PARAMETER Name
    Friendly name for this instance.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [string]$Name = "qemu-$(Get-Date -Format 'HHmmss')"
    )

    $qemu = Find-Qemu -PreferredPath $Config.QemuPath
    $qemuArgs = New-QemuArgs -Config $Config

    $session = @{
        Name = $Name
        QemuPath = $qemu
        Args = $qemuArgs
        Config = $Config
        StartTime = Get-Date
        Process = $null
        SerialFile = $Config.SerialFile
    }

    if ($Config.RequireAdmin) {
        # Build a temporary launcher script
        $launcherPath = [System.IO.Path]::GetTempFileName() + ".ps1"
        $argString = ($qemuArgs | ForEach-Object {
            if ($_ -match '\s') { "`"$_`"" } else { $_ }
        }) -join ' '

        $launcherContent = @"
& "$qemu" $argString 2>&1
"@
        $launcherContent | Set-Content -Path $launcherPath -Encoding UTF8
        $session.LauncherScript = $launcherPath

        Start-Process powershell -Verb RunAs -ArgumentList "-ExecutionPolicy Bypass -File `"$launcherPath`""
        Write-Host "[QemuManager] Started '$Name' as admin"
    }
    else {
        $psi = [System.Diagnostics.ProcessStartInfo]::new($qemu)
        $psi.Arguments = $qemuArgs -join ' '
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $session.Process = [System.Diagnostics.Process]::Start($psi)
        Write-Host "[QemuManager] Started '$Name' (PID: $($session.Process.Id))"
    }

    $script:QemuInstances[$Name] = $session
    return $session
}

function Stop-QemuInstance {
    <#
    .SYNOPSIS
    Stop a running QEMU instance.
    #>
    [CmdletBinding()]
    param(
        [string]$Name,
        [switch]$Force
    )

    if ($Name -and $script:QemuInstances.ContainsKey($Name)) {
        $session = $script:QemuInstances[$Name]
        if ($session.Process -and -not $session.Process.HasExited) {
            if ($Force) { $session.Process.Kill() }
            else { $session.Process.CloseMainWindow() | Out-Null }
            Write-Host "[QemuManager] Stopped '$Name'"
        }
        $script:QemuInstances.Remove($Name)
    }

    # Also kill by process name if admin-launched
    $qemuProcs = Get-Process qemu-system-aarch64 -ErrorAction SilentlyContinue
    if ($qemuProcs -and $Force) {
        foreach ($p in $qemuProcs) {
            try {
                Stop-Process -Id $p.Id -Force -Confirm:$false -ErrorAction Stop
                Write-Host "[QemuManager] Killed QEMU PID $($p.Id)"
            }
            catch {
                Start-Process powershell -Verb RunAs -ArgumentList "-Command Stop-Process -Id $($p.Id) -Force" -Wait
                Write-Host "[QemuManager] Killed QEMU PID $($p.Id) (admin)"
            }
        }
    }
}

function Get-QemuInstances {
    return $script:QemuInstances
}

function Wait-QemuSerial {
    <#
    .SYNOPSIS
    Wait for a pattern to appear in the serial output file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SerialFile,
        [string]$Pattern = "DONE",
        [int]$TimeoutSeconds = 300,
        [int]$PollIntervalMs = 2000
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path $SerialFile) {
            $content = Get-Content $SerialFile -Raw -ErrorAction SilentlyContinue
            if ($content -and $content -match $Pattern) {
                return @{ Found = $true; Content = $content }
            }
        }
        Start-Sleep -Milliseconds $PollIntervalMs
    }
    return @{ Found = $false; Content = $null }
}

function Read-QemuSerial {
    <#
    .SYNOPSIS
    Read the serial output file, optionally filtering lines.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SerialFile,
        [int]$TailLines = 0,
        [string]$FilterPattern
    )

    if (-not (Test-Path $SerialFile)) {
        Write-Warning "Serial file not found: $SerialFile"
        return @()
    }

    $lines = Get-Content $SerialFile
    if ($FilterPattern) { $lines = $lines | Where-Object { $_ -match $FilterPattern } }
    if ($TailLines -gt 0) { $lines = $lines | Select-Object -Last $TailLines }
    return $lines
}

Export-ModuleMember -Function Find-Qemu, New-QemuArgs, Start-QemuInstance,
    Stop-QemuInstance, Get-QemuInstances, Wait-QemuSerial, Read-QemuSerial

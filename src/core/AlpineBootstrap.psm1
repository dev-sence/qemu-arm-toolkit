# AlpineBootstrap.psm1 — Download and cache Alpine Linux kernel/initramfs for QEMU

$script:DefaultMirror = "https://dl-cdn.alpinelinux.org/alpine"
$script:DefaultBranch = "v3.21"
$script:DefaultArch = "aarch64"

function Get-AlpineBootFiles {
    <#
    .SYNOPSIS
    Download Alpine Linux kernel and initramfs for QEMU virt machine.

    .PARAMETER BootDir
    Directory to store boot files.

    .PARAMETER Branch
    Alpine branch (e.g., v3.21).

    .PARAMETER Flavor
    Kernel flavor: virt (recommended for QEMU), lts.

    .PARAMETER Arch
    Architecture: aarch64 (default).

    .PARAMETER Force
    Re-download even if files exist.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BootDir,
        [string]$Branch = $script:DefaultBranch,
        [string]$Flavor = "virt",
        [string]$Arch = $script:DefaultArch,
        [switch]$Force
    )

    if (-not (Test-Path $BootDir)) {
        New-Item -ItemType Directory -Path $BootDir -Force | Out-Null
    }

    $baseUrl = "$script:DefaultMirror/$Branch/releases/$Arch/netboot"
    $files = @{
        Kernel   = @{ Url = "$baseUrl/vmlinuz-$Flavor"; Local = "$BootDir\vmlinuz-$Flavor" }
        Initrd   = @{ Url = "$baseUrl/initramfs-$Flavor"; Local = "$BootDir\initramfs-$Flavor" }
        Modloop  = @{ Url = "$baseUrl/modloop-$Flavor"; Local = "$BootDir\modloop-$Flavor" }
    }

    $result = @{}
    foreach ($key in $files.Keys) {
        $f = $files[$key]
        if ((Test-Path $f.Local) -and -not $Force) {
            Write-Host "[Alpine] Using cached: $($f.Local)"
            $result[$key] = $f.Local
            continue
        }

        Write-Host "[Alpine] Downloading: $($f.Url)..."
        try {
            Invoke-WebRequest -Uri $f.Url -OutFile $f.Local -UseBasicParsing
            $size = (Get-Item $f.Local).Length
            Write-Host "[Alpine] Downloaded: $key ($size bytes)"
            $result[$key] = $f.Local
        }
        catch {
            Write-Warning "[Alpine] Failed to download $key : $_"
        }
    }

    return $result
}

function Get-ArmhfRootfs {
    <#
    .SYNOPSIS
    Download Alpine armhf mini root filesystem for cross-compilation chroot.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BootDir,
        [string]$Branch = $script:DefaultBranch,
        [switch]$Force
    )

    $outputPath = "$BootDir\armhf-rootfs.tar.gz"
    if ((Test-Path $outputPath) -and -not $Force) {
        Write-Host "[Alpine] Using cached armhf rootfs: $outputPath"
        return $outputPath
    }

    $indexUrl = "$script:DefaultMirror/$Branch/releases/armhf/"
    Write-Host "[Alpine] Finding latest armhf minirootfs..."

    try {
        $page = Invoke-WebRequest -Uri $indexUrl -UseBasicParsing
        $tarName = ($page.Links | Where-Object { $_.href -match "alpine-minirootfs-.*-armhf\.tar\.gz$" } |
            Select-Object -Last 1).href

        if (-not $tarName) { throw "Could not find armhf minirootfs link" }

        $url = "$indexUrl$tarName"
        Write-Host "[Alpine] Downloading: $url"
        Invoke-WebRequest -Uri $url -OutFile $outputPath -UseBasicParsing
        Write-Host "[Alpine] Downloaded armhf rootfs: $((Get-Item $outputPath).Length) bytes"
    }
    catch {
        Write-Warning "[Alpine] Failed to download armhf rootfs: $_"
        return $null
    }

    return $outputPath
}

Export-ModuleMember -Function Get-AlpineBootFiles, Get-ArmhfRootfs

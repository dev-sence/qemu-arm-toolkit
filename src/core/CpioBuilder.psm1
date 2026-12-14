# CpioBuilder.psm1 — Build CPIO newc archives in pure PowerShell (no WSL/cpio required)

function New-CpioEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [byte[]]$Data = @(),
        [uint32]$Mode = 0x81A4,   # regular file, 0644
        [uint32]$Ino = 1,
        [uint32]$Nlink = 1
    )

    $nameBytes = [System.Text.Encoding]::ASCII.GetBytes($Name) + [byte]0
    $header = "070701" +
        ("{0:X8}" -f $Ino) +
        ("{0:X8}" -f $Mode) +
        "00000000" +  # uid
        "00000000" +  # gid
        ("{0:X8}" -f $Nlink) +
        "00000000" +  # mtime
        ("{0:X8}" -f $Data.Length) +
        "00000000" +  # devmajor
        "00000001" +  # devminor
        "00000000" +  # rdevmajor
        "00000000" +  # rdevminor
        ("{0:X8}" -f $nameBytes.Length) +
        "00000000"    # check

    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($header)
    $headerNameLen = $headerBytes.Length + $nameBytes.Length
    $headerPad = (4 - ($headerNameLen % 4)) % 4
    $dataPad = if ($Data.Length -gt 0) { (4 - ($Data.Length % 4)) % 4 } else { 0 }

    $result = [System.Collections.Generic.List[byte]]::new($headerBytes.Length + $nameBytes.Length + $headerPad + $Data.Length + $dataPad)
    $result.AddRange($headerBytes)
    $result.AddRange($nameBytes)
    for ($i = 0; $i -lt $headerPad; $i++) { $result.Add(0) }
    if ($Data.Length -gt 0) { $result.AddRange($Data) }
    for ($i = 0; $i -lt $dataPad; $i++) { $result.Add(0) }

    return [byte[]]$result.ToArray()
}

function New-CpioDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [uint32]$Mode = 0x41ED,   # directory, 0755
        [uint32]$Ino = 2
    )
    return New-CpioEntry -Name $Name -Data @() -Mode $Mode -Ino $Ino -Nlink 2
}

function New-CpioSymlink {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Target,
        [uint32]$Ino = 3
    )
    $targetBytes = [System.Text.Encoding]::ASCII.GetBytes($Target)
    return New-CpioEntry -Name $Name -Data $targetBytes -Mode 0xA1FF -Ino $Ino -Nlink 1
}

function New-CpioTrailer {
    $name = "TRAILER!!!"
    $nameBytes = [System.Text.Encoding]::ASCII.GetBytes($name) + [byte]0
    $header = "070701" +
        ("00000000" * 13).Substring(0, 8 * 13)

    $headerStr = "070701" +
        "00000000" + "00000000" + "00000000" + "00000000" +
        "00000001" + "00000000" + "00000000" + "00000000" +
        "00000001" + "00000000" + "00000000" +
        ("{0:X8}" -f $nameBytes.Length) + "00000000"

    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($headerStr)
    $headerNameLen = $headerBytes.Length + $nameBytes.Length
    $headerPad = (4 - ($headerNameLen % 4)) % 4

    $result = [System.Collections.Generic.List[byte]]::new(512)
    $result.AddRange($headerBytes)
    $result.AddRange($nameBytes)
    for ($i = 0; $i -lt $headerPad; $i++) { $result.Add(0) }
    # pad to 512-byte block
    $blockPad = (512 - ($result.Count % 512)) % 512
    for ($i = 0; $i -lt $blockPad; $i++) { $result.Add(0) }

    return [byte[]]$result.ToArray()
}

function Compress-GZip {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][byte[]]$Data
    )
    $ms = [System.IO.MemoryStream]::new()
    $gz = [System.IO.Compression.GZipStream]::new($ms, [System.IO.Compression.CompressionMode]::Compress)
    $gz.Write($Data, 0, $Data.Length)
    $gz.Close()
    $result = $ms.ToArray()
    $ms.Close()
    return $result
}

function Expand-GZip {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][byte[]]$Data
    )
    $inMs = [System.IO.MemoryStream]::new($Data)
    $gz = [System.IO.Compression.GZipStream]::new($inMs, [System.IO.Compression.CompressionMode]::Decompress)
    $outMs = [System.IO.MemoryStream]::new()
    $gz.CopyTo($outMs)
    $gz.Close()
    $inMs.Close()
    $result = $outMs.ToArray()
    $outMs.Close()
    return $result
}

function New-Initrd {
    <#
    .SYNOPSIS
    Build a gzipped CPIO initrd from a list of file entries.

    .DESCRIPTION
    Creates a Linux initrd (initial ramdisk) in CPIO newc format, compressed with gzip.
    No external tools (WSL, cpio, gzip) required.

    .PARAMETER Entries
    Array of hashtables: @{ Path="init"; Content=[byte[]]; Mode=0x81ED }
    Mode defaults: file=0x81A4(644), dir=0x41ED(755), symlink=0xA1FF

    .PARAMETER OutputPath
    Path to write the gzipped initrd.

    .PARAMETER BaseInitrd
    Optional path to an existing gzipped initrd to use as base. New entries override existing ones.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable[]]$Entries,
        [Parameter(Mandatory)][string]$OutputPath,
        [string]$BaseInitrd
    )

    $archive = [System.Collections.Generic.List[byte]]::new(1024 * 1024)
    $inode = 100

    foreach ($entry in $Entries) {
        $inode++
        $path = $entry.Path -replace '\\', '/'
        $path = $path.TrimStart('/')

        if ($entry.ContainsKey('SymlinkTarget')) {
            $archive.AddRange((New-CpioSymlink -Name $path -Target $entry.SymlinkTarget -Ino $inode))
        }
        elseif ($entry.ContainsKey('IsDirectory') -and $entry.IsDirectory) {
            $archive.AddRange((New-CpioDirectory -Name $path -Ino $inode))
        }
        else {
            $data = if ($entry.ContainsKey('Content')) {
                $entry.Content
            }
            elseif ($entry.ContainsKey('SourceFile')) {
                [System.IO.File]::ReadAllBytes($entry.SourceFile)
            }
            else { @() }

            $mode = if ($entry.ContainsKey('Mode')) { $entry.Mode } else { 0x81A4 }
            $archive.AddRange((New-CpioEntry -Name $path -Data $data -Mode $mode -Ino $inode))
        }
    }

    $archive.AddRange((New-CpioTrailer))
    $gzipped = Compress-GZip -Data ([byte[]]$archive.ToArray())

    if ($BaseInitrd -and (Test-Path $BaseInitrd)) {
        $baseBytes = [System.IO.File]::ReadAllBytes($BaseInitrd)
        $combined = New-Object byte[] ($baseBytes.Length + $gzipped.Length)
        [System.Buffer]::BlockCopy($baseBytes, 0, $combined, 0, $baseBytes.Length)
        [System.Buffer]::BlockCopy($gzipped, 0, $combined, $baseBytes.Length, $gzipped.Length)
        [System.IO.File]::WriteAllBytes($OutputPath, $combined)
        Write-Host "[CpioBuilder] Appended $($gzipped.Length) bytes to base ($($baseBytes.Length) bytes) => $OutputPath"
    }
    else {
        [System.IO.File]::WriteAllBytes($OutputPath, $gzipped)
        Write-Host "[CpioBuilder] Wrote $($gzipped.Length) bytes => $OutputPath"
    }

    return $OutputPath
}

function Add-FileToInitrd {
    <#
    .SYNOPSIS
    Quick helper: add a single file to an existing initrd by appending a CPIO stream.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InitrdPath,
        [Parameter(Mandatory)][string]$TargetPath,
        [Parameter(Mandatory)][string]$SourceFile,
        [uint32]$Mode = 0x81A4
    )

    New-Initrd -Entries @(
        @{ Path = $TargetPath; SourceFile = $SourceFile; Mode = $Mode }
    ) -OutputPath $InitrdPath -BaseInitrd $InitrdPath
}

Export-ModuleMember -Function New-CpioEntry, New-CpioDirectory, New-CpioSymlink, New-CpioTrailer,
    Compress-GZip, Expand-GZip, New-Initrd, Add-FileToInitrd

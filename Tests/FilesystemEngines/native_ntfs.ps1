# Only the fixed disposable VHD from this job. Never online, repair or assign a drive.
param([switch]$Cleanup, [switch]$CreateBlank, [switch]$Baseline)
$ErrorActionPreference = 'Stop'
if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $env:RUNNER_OS -ne 'Windows' -or
    $env:GITHUB_ACTIONS -ne 'true' -or $args.Count -ne 0) { throw 'Hosted guest required' }
$file = Get-Item -LiteralPath '.\fixture.vhd'
if ($file.Directory.Parent.FullName -ne [IO.Path]::GetFullPath($env:RUNNER_TEMP).TrimEnd('\') -or
    $file.Length -ne (68MB + 512) -or $file.LinkTarget) { throw 'Unexpected container' }
$path = $file.FullName
if ($Cleanup) {
    if ((Get-DiskImage -ImagePath $path).Attached) { Dismount-DiskImage -ImagePath $path }
    if ((Get-DiskImage -ImagePath $path).Attached) { throw 'Virtual disk remains attached' }
    exit 0
}
$access = 'ReadOnly'
if ($CreateBlank) {
    if ($Baseline -or $env:FIXTURE_MODE -ne 'generate') { throw 'Producer job required' }
    $bytes = [IO.File]::ReadAllBytes($path)
    if ([BitConverter]::ToUInt32($bytes, 440) -ne [uint32]$env:SIGNATURE -or
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([IO.MemoryStream]::new($bytes, 512, 68MB - 512, $false))) -ne
        'fbf6a618333cabbdfaf93d2e0f5ed80f509f198cb1121dba940382353dd50ccb') { throw 'Expected a new blank disk' }
    $access = 'ReadWrite'
}
$attached = Mount-DiskImage -ImagePath $path -StorageType VHD -Access $access -NoDriveLetter -PassThru
try {
    $disk = @($attached | Get-Disk)
    if ($disk.Count -ne 1 -or ($disk[0].IsReadOnly -ne (!$CreateBlank)) -or $disk[0].Signature -ne [uint32]$env:SIGNATURE -or $disk[0].IsBoot -ne $false -or $disk[0].IsSystem -ne $false -or
        $disk[0].Size -ne 68MB -or $disk[0].PartitionStyle -ne 'MBR') { throw 'Unexpected virtual disk' }
    if ($disk[0].IsOffline -ne $false) { throw 'Read-only fixture is offline under guest storage policy' }
    $parts = @($disk[0] | Get-Partition)
    if ($parts.Count -ne 1 -or $parts[0].Offset -ne 1MB -or $parts[0].Size -ne 64MB) {
        throw 'Unexpected partition geometry'
    }
    if ($CreateBlank) {
        if ($parts[0].DiskNumber -ne $disk[0].Number -or $parts[0].IsBoot -ne $false -or $parts[0].IsSystem -ne $false -or
            $parts[0].PartitionNumber -ne 1 -or $disk[0].BusType -ne 'File Backed Virtual') {
            throw 'Not the blank virtual partition'
        }
        Format-Volume -Partition $parts[0] -FileSystem NTFS -NewFileSystemLabel 'Fixture' -Confirm:$false | Out-Null
        Write-Output 'Created empty Windows NTFS fixture'
        return
    }
    Write-Output 'Read-only disk and single partition geometry verified'
    # Storage service volume associations may lag partition discovery.
    # Restrict every lookup to the object returned for this VHD.
    $pattern = '^\\\\\?\\Volume\{[a-f0-9-]{36}\}\\$'
    $root = $null
    for ($i = 0; $i -lt 30; $i++) {
        $root = $null
        $parts = @($attached | Get-Disk | Get-Partition)
        if ($parts.Count -ne 1 -or $parts[0].DiskNumber -ne $disk[0].Number -or
            $parts[0].Offset -ne 1MB -or $parts[0].Size -ne 64MB) { throw 'Partition identity changed' }
        $volumes = @($parts[0] | Get-Volume -ErrorAction SilentlyContinue)
        if ($volumes.Count -gt 1) { throw 'Multiple volumes on fixture partition' }
        $paths = @(@($parts[0].AccessPaths) + @($volumes.Path) |
            Where-Object { $_ -match $pattern } | Sort-Object -Unique)
        if ($paths.Count -gt 1) { throw 'Ambiguous fixture volume' }
        if ($paths.Count -eq 1) {
            $root = $paths[0]
            if ([IO.Directory]::Exists($root)) { break }
        }
        Start-Sleep -Milliseconds 500
    }
    if (!$root) { throw "No GUID for fixture partition after wait. Volume count $($volumes.Count)" }
    Write-Output 'Guest partition has a unique volume GUID'
    python -I -c @'
import ctypes, sys
name = ctypes.create_unicode_buffer(64)
api = ctypes.WinDLL("kernel32", use_last_error=True)
if not api.GetVolumeInformationW(ctypes.c_wchar_p(sys.argv[1] + chr(92)), None, 0, None, None, None, name, len(name)):
    raise SystemExit("Volume identification failed with Win32 code %d" % ctypes.get_last_error())
if name.value != "NTFS":
    raise SystemExit("Volume is not recognized as NTFS")
'@ $root.TrimEnd('\')
    if ($LASTEXITCODE -ne 0) { throw 'Native volume recognition failed' }
    Write-Output 'Windows recognizes NTFS'
    if ($Baseline) {
        $entries = [IO.DirectoryInfo]::new($root).GetFileSystemInfos()
        foreach ($entry in $entries) {
            if ($entry.Name -cne 'System Volume Information' -or !($entry -is [IO.DirectoryInfo]) -or
                ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unexpected seed entry' }
        }
        Write-Output 'Native read of blank NTFS baseline passed'
    } else {
        $folder = [IO.DirectoryInfo]::new($root + 'folder')
        if (!$folder.Exists -or ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Bad folder' }
        $items = $folder.GetFileSystemInfos()
        if ($items.Count -ne 1 -or $items[0].Name.Normalize() -cne 'renamed-ä.txt' -or
            ($items[0].Attributes -band [IO.FileAttributes]::ReparsePoint) -or $items[0].Length -ne 8193) {
            throw 'Unexpected NTFS contents'
        }
        $bytes = [IO.File]::ReadAllBytes($items[0].FullName)
        if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ne $env:PAYLOAD_DIGEST) {
            throw 'Windows read different bytes'
        }
        Write-Output 'Native read of ejected NTFS payload passed'
    }
    & "$env:SystemRoot\System32\chkdsk.exe" $root.TrimEnd('\') | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Read-only CHKDSK exit $LASTEXITCODE" }
} finally {
    Dismount-DiskImage -ImagePath $path
}
if ((Get-DiskImage -ImagePath $path).Attached) { throw 'Virtual disk remains attached' }

# Only the fixed disposable VHD from this job. Never online, repair or assign a drive.
param([switch]$Cleanup)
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
$attached = Mount-DiskImage -ImagePath $path -StorageType VHD -Access ReadOnly -NoDriveLetter -PassThru
try {
    $disk = @($attached | Get-Disk)
    if ($disk.Count -ne 1 -or !$disk[0].IsReadOnly -or $disk[0].IsBoot -or $disk[0].IsSystem -or
        $disk[0].Size -ne 68MB -or $disk[0].PartitionStyle -ne 'MBR') { throw 'Unexpected virtual disk' }
    if ($disk[0].IsOffline) { throw 'Read-only fixture is offline under guest storage policy' }
    $parts = @($disk[0] | Get-Partition)
    if ($parts.Count -ne 1 -or $parts[0].Offset -ne 1MB -or $parts[0].Size -ne 64MB) {
        throw 'Unexpected partition geometry'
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
    & "$env:SystemRoot\System32\chkdsk.exe" $root.TrimEnd('\') | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Read-only CHKDSK exit $LASTEXITCODE" }
} finally {
    Dismount-DiskImage -ImagePath $path
}
if ((Get-DiskImage -ImagePath $path).Attached) { throw 'Virtual disk remains attached' }

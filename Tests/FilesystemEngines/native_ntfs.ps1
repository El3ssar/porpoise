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
    $parts = @($disk[0] | Get-Partition)
    if ($parts.Count -ne 1 -or $parts[0].Offset -ne 1MB -or $parts[0].Size -ne 64MB) {
        throw 'Unexpected partition geometry'
    }
    $volumes = @($parts[0] | Get-Volume)
    if ($volumes.Count -ne 1 -or $volumes[0].FileSystem -ne 'NTFS' -or
        $volumes[0].Path -notmatch '^\\\\\?\\Volume\{[a-f0-9-]{36}\}\\$') { throw 'Expected one NTFS volume' }
    $root = $volumes[0].Path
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

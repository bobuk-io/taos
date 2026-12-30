# Puts livekit_ffi.dll and its licence into Native, from LiveKit's own release (docs/windows-calls.md
# "Packaging"). build.ps1 runs it on the build host. The ZIP is taken only with the hash written here: LiveKit can replace a
# release's files, so the version alone pins nothing. A new version means a new hash and a new look at the protocol's numbers
# in TaoLiveKitWire.cs.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$version = '0.20.0'
$sha256 = 'e204a03170d5697ccf76b16a69db035ed83295af11be5c56c47f83501953d3dc'
$url = "https://github.com/livekit/rust-sdks/releases/download/livekit-ffi/v$version/ffi-windows-x86_64.zip"

$native = Join-Path $PSScriptRoot 'Native'
$cache = Join-Path $env:USERPROFILE "taos-toolchains\livekit-ffi\$version"
$zip = Join-Path $cache 'ffi-windows-x86_64.zip'
New-Item -ItemType Directory -Force $native, $cache | Out-Null

function Test-Zip { (Test-Path $zip) -and (Get-FileHash $zip -Algorithm SHA256).Hash -eq $sha256 }

if (-not (Test-Zip)) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $partial = "$zip.partial"
    Invoke-WebRequest $url -UseBasicParsing -OutFile $partial
    Move-Item $partial $zip -Force
    if (-not (Test-Zip)) {
        $found = (Get-FileHash $zip -Algorithm SHA256).Hash
        Remove-Item $zip
        throw "livekit-ffi $version is not the file that was pinned: $found"
    }
}

# Two files by name and nothing else of the archive.
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [IO.Compression.ZipFile]::OpenRead($zip)
try {
    foreach ($file in @(@('livekit_ffi.dll', 'livekit_ffi.dll'), @('LICENSE.md', 'livekit_ffi.LICENSE.md'))) {
        $entry = @($archive.Entries | Where-Object { $_.Name -eq $file[0] })
        if ($entry.Count -ne 1) { throw "livekit-ffi's archive should have one $($file[0]), and has $($entry.Count)." }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entry[0], (Join-Path $native $file[1]), $true)
    }
}
finally { $archive.Dispose() }
Write-Host "livekit-ffi $version is in place."

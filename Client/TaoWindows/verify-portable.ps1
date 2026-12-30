param([string]$Destination = (Join-Path $env:USERPROFILE 'TaoS-builds'))
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$root = [IO.Path]::GetFullPath($Destination)
$zip = Join-Path $root 'TaoS-Windows-x64-latest.zip'
$hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant()
$expected = ((Get-Content "$zip.sha256" -Raw).Trim() -split '\s+')[0]
if ($hash -ne $expected) { throw 'ZIP checksum mismatch.' }
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [IO.Compression.ZipFile]::OpenRead($zip)
try {
    $unsafeEntries = @($archive.Entries | Where-Object { $_.FullName -match '(^|/)(settings\.json|tao\.db|encrypted-files|account-profiles|\.git|\.pi)(/|$)' })
    if ($unsafeEntries.Count -gt 0) { throw 'Unexpected user-data/source paths in ZIP.' }
    $entryCount = $archive.Entries.Count
}
finally { $archive.Dispose() }
$temporary = Join-Path $env:TEMP ('TaoS portable verify ' + [guid]::NewGuid().ToString('N'))
$previousRoot = $env:DOTNET_ROOT
$previousX64Root = $env:DOTNET_ROOT_X64
$previousLookup = $env:DOTNET_MULTILEVEL_LOOKUP
try {
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $temporary)
    $folder = Get-ChildItem $temporary -Directory | Select-Object -First 1
    $exe = Join-Path $folder.FullName 'TaoWindows.exe'
    $proof = Join-Path $temporary 'extracted-check.json'
    $env:DOTNET_ROOT = Join-Path $temporary 'no-global-dotnet'
    $env:DOTNET_ROOT_X64 = $env:DOTNET_ROOT
    $env:DOTNET_MULTILEVEL_LOOKUP = '0'
    $process = Start-Process $exe -ArgumentList @('--portable-check', "`"$proof`"") -WorkingDirectory $env:WINDIR -PassThru
    $null = $process.Handle
    if (-not $process.WaitForExit(60000)) { $process.Kill(); throw 'Extracted check timed out.' }
    if ($process.ExitCode -ne 0) { throw "Extracted check failed: $($process.ExitCode)" }
    $result = Get-Content $proof -Raw | ConvertFrom-Json
    if (-not $result.passed -or $result.has_package_identity) { throw 'Not a working unpackaged app.' }
    if ($result.local_data -ne (Join-Path $env:LOCALAPPDATA 'TaoSilence\LocalState')) { throw 'Data path is not stable across folders.' }
    $version = (Get-Item $exe).VersionInfo
    if ($version.FileDescription -ne 'TaoS' -or $version.ProductName -ne 'Tao Silence') { throw 'Explorer branding missing.' }
    [ordered]@{
        zip = $zip; size_bytes = (Get-Item $zip).Length; sha256 = $hash
        zip_entries = $entryCount; extracted_check = $result
        file_description = $version.FileDescription; product = $version.ProductName
        product_version = $version.ProductVersion
        exe_signature = [string](Get-AuthenticodeSignature $exe).Status
        window_icon_sha256 = (Get-FileHash (Join-Path $folder.FullName 'Assets\AppIcon.ico')).Hash.ToLowerInvariant()
        latest_exe_exists = Test-Path (Join-Path $root 'latest\TaoWindows.exe')
    } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $root 'portable-delivery-verification.json') -Encoding UTF8
    Write-Output (Get-Content (Join-Path $root 'portable-delivery-verification.json') -Raw)
}
finally {
    $env:DOTNET_ROOT = $previousRoot
    $env:DOTNET_ROOT_X64 = $previousX64Root
    $env:DOTNET_MULTILEVEL_LOOKUP = $previousLookup
    if (Test-Path $temporary) { Remove-Item $temporary -Recurse -Force }
}

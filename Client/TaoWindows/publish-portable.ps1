param(
    [string]$Destination = (Join-Path $env:USERPROFILE 'TaoS-builds'),
    [string]$BuildNumber = (Get-Date -Format 'yyyyMMdd-HHmmss'),
    [string]$SourceRevision = 'unknown',
    [string]$WebView2RuntimePath = $env:TAO_WEBVIEW2_RUNTIME,
    # The licences of the native libraries, for a build handed out to others (collect-licences.ps1).
    [string]$ThirdPartyLicences = '',
    # Leaves the browser out: the app then uses the WebView2 Runtime installed in Windows. For a build handed out to others:
    # the fixed runtime carries Widevine and tracking lists, which may not be passed on under Microsoft's terms alone.
    [switch]$WithoutWebView2,
    # Leaves livekit_ffi.dll out, and calls with it (docs/windows-calls.md "Packaging").
    [switch]$WithoutCalls,
    [switch]$SkipBuild
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($BuildNumber -notmatch '^[a-zA-Z0-9][a-zA-Z0-9._-]{0,79}$') { throw 'Invalid build number.' }
if (-not $SkipBuild) {
    & (Join-Path $PSScriptRoot 'build.ps1') -BuildOnly
}
$destinationPath = [IO.Path]::GetFullPath($Destination)
New-Item -ItemType Directory -Force $destinationPath | Out-Null
$name = "TaoS-Windows-x64-$BuildNumber"
$release = Join-Path $destinationPath $name
if (Test-Path $release) { throw "Release already exists: $release" }
$staging = Join-Path $destinationPath ".staging-$name-$([guid]::NewGuid().ToString('N'))"

function Get-FixedWebView2 {
    if (-not [string]::IsNullOrWhiteSpace($WebView2RuntimePath)) { return [IO.Path]::GetFullPath($WebView2RuntimePath) }
    # Official fixed-version redistributable; do not copy an installed Evergreen browser.
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $page = (Invoke-WebRequest 'https://developer.microsoft.com/en-us/microsoft-edge/webview2/' -UseBasicParsing).Content.Replace('\u002F', '/')
    $pattern = 'https://msedge\.sf\.dl\.delivery\.mp\.microsoft\.com/filestreamingservice/files/[a-f0-9-]+/Microsoft\.WebView2\.FixedVersionRuntime\.(?<version>\d+\.\d+\.\d+\.\d+)\.x64\.cab'
    $download = [regex]::Matches($page, $pattern) | Sort-Object { [version]$_.Groups['version'].Value } -Descending | Select-Object -First 1
    if ($null -eq $download) { throw 'No official x64 fixed WebView2 runtime URL found. Pass -WebView2RuntimePath explicitly.' }
    $version = $download.Groups['version'].Value
    $cache = Join-Path $env:USERPROFILE "taos-toolchains\webview2-fixed-x64\$version"
    $existing = Get-ChildItem $cache -Filter msedgewebview2.exe -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $existing) {
        New-Item -ItemType Directory -Force $cache | Out-Null
        $cab = Join-Path $cache 'runtime.cab'
        if (-not (Test-Path $cab)) { Invoke-WebRequest $download.Value -UseBasicParsing -OutFile $cab }
        & (Join-Path $env:WINDIR 'System32\expand.exe') $cab '-F:*' $cache | Out-Null
        if ($LASTEXITCODE -ne 0) { Remove-Item $cab; throw 'Expanding fixed WebView2 failed.' }
        $existing = Get-ChildItem $cache -Filter msedgewebview2.exe -Recurse | Select-Object -First 1
        if ($null -ne $existing) { Remove-Item $cab }
    }
    if ($null -eq $existing) { throw 'Fixed WebView2 executable missing.' }
    return $existing.Directory.FullName
}

$browserVersion = ''
if (-not $WithoutWebView2) {
    $browser = Get-FixedWebView2
    $browserExe = Join-Path $browser 'msedgewebview2.exe'
    $signature = Get-AuthenticodeSignature $browserExe
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation(,|$)') {
        throw "WebView2 must have a valid Microsoft signature: $browserExe ($($signature.Status))"
    }
    $browserVersion = (Get-Item $browserExe).VersionInfo.ProductVersion
}
$dotnet = (Get-Command dotnet.exe -ErrorAction Stop).Source
# The framework-dependent build before this one leaves PRI inputs (pri.resfiles and the rest) that list none of
# the Windows App SDK's own PRIs. Its inputs are older, so publish would keep them and make a TaoWindows.pri without
# WinUI's theme resources: the EXE then dies at start (0xC000027B, themeresources.xaml not found). Publish makes them anew.
$project = [xml](Get-Content (Join-Path $PSScriptRoot 'TaoWindows.csproj') -Raw)
$framework = @($project.Project.PropertyGroup.TargetFramework | Where-Object { $_ })[0]
$intermediate = Join-Path $PSScriptRoot "obj\Release\$framework\win-x64"
Remove-Item (Join-Path $intermediate 'priconfig.xml'), (Join-Path $intermediate '*.resfiles') -ErrorAction SilentlyContinue
Push-Location $PSScriptRoot
try {
    & $dotnet publish TaoWindows.csproj -c Release -r win-x64 --self-contained true -p:WindowsPackageType=None -p:WindowsAppSDKSelfContained=true -p:PublishProfile=portable-win-x64 -p:TaoEmbedUpdate=true "-p:InformationalVersion=1.0.1+$BuildNumber.$SourceRevision" -o $staging
    if ($LASTEXITCODE -ne 0) { throw 'Publishing portable app failed.' }
}
finally {
    Pop-Location
    # The update token (TAO_UPDATE_TOKEN) belongs in the delivered client and nowhere else on this host.
    if (-not [string]::IsNullOrEmpty($env:TAO_UPDATE_TOKEN)) {
        $latin = [Text.Encoding]::GetEncoding(28591)
        Get-ChildItem (Join-Path $PSScriptRoot 'obj'), (Join-Path $PSScriptRoot 'bin') -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Length -lt 32MB -and $latin.GetString([IO.File]::ReadAllBytes($_.FullName)).Contains($env:TAO_UPDATE_TOKEN) } |
            Remove-Item -Force
    }
    $env:TAO_UPDATE_TOKEN = $null
}
# WinUI's unpackaged publish can omit the application's PRI/XBF even though compilation succeeds.
# Without them the EXE passes an ABI probe but cannot load MainWindow/MainPage at runtime.
$compiled = Join-Path $PSScriptRoot "bin\Release\$framework\win-x64"
foreach ($resource in @('TaoWindows.pri', 'App.xbf', 'MainWindow.xbf', 'MainPage.xbf', 'TaoThreadView.xbf')) {
    $path = Join-Path $compiled $resource
    if (-not (Test-Path $path)) { throw "Compiled WinUI resource missing: $resource" }
    Copy-Item $path (Join-Path $staging $resource) -Force
}
# Self-contained App SDK 2.x omits this satellite from publish output, but unpackaged
# AppNotificationManager.Register loads it even when the native runtime DLL is app-local.
$assets = Get-Content (Join-Path $PSScriptRoot 'obj\project.assets.json') -Raw | ConvertFrom-Json
$runtimeLibrary = @($assets.libraries.PSObject.Properties | Where-Object { $_.Name.StartsWith('Microsoft.WindowsAppSDK.Runtime/', [StringComparison]::OrdinalIgnoreCase) })[0]
if ($null -eq $runtimeLibrary) { throw 'The restored Windows App SDK runtime is missing.' }
$frameworkMsix = $null
foreach ($folder in $assets.packageFolders.PSObject.Properties.Name) {
    $msixDirectory = Join-Path (Join-Path $folder $runtimeLibrary.Value.path) 'tools\MSIX\win10-x64'
    if (Test-Path $msixDirectory) {
        $frameworkMsix = Get-ChildItem $msixDirectory -Filter '*.msix' | Where-Object { $_.Name -match '^Microsoft\.WindowsAppRuntime\.\d+\.msix$' } | Select-Object -First 1
        if ($null -ne $frameworkMsix) { break }
    }
}
if ($null -eq $frameworkMsix) { throw 'Cannot locate the locked SDK runtime framework MSIX.' }
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [IO.Compression.ZipFile]::OpenRead($frameworkMsix.FullName)
$resource = Join-Path $staging 'Microsoft.WindowsAppRuntime.Insights.Resource.dll'
try {
    $entry = $archive.GetEntry('Microsoft.WindowsAppRuntime.Insights.Resource.dll')
    if ($null -eq $entry) { throw 'Windows App SDK notification resource is missing from its official runtime package.' }
    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $resource, $true)
}
finally { $archive.Dispose() }
$resourceSignature = Get-AuthenticodeSignature $resource
if ($resourceSignature.Status -ne 'Valid' -or $resourceSignature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
    throw 'Windows App SDK notification resource must have a valid Microsoft signature.'
}
if (-not $WithoutWebView2) { Copy-Item $browser (Join-Path $staging 'WebView2Runtime') -Recurse }
# App-local Visual C++ runtime if it is not already supplied by the SDK publish.
if (-not (Test-Path (Join-Path $staging 'vcruntime140.dll'))) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path $vswhere) {
        $vs = & $vswhere -latest -products '*' -property installationPath
        $crt = Get-ChildItem (Join-Path $vs 'VC\Redist\MSVC\*\x64\Microsoft.VC*.CRT') -Directory -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
        if ($null -ne $crt) { Copy-Item (Join-Path $crt.FullName '*.dll') $staging }
    }
}
if (-not (Test-Path (Join-Path $staging 'vcruntime140.dll'))) {
    $crtNames = @('vcruntime140.dll', 'vcruntime140_1.dll', 'vcruntime140_threads.dll', 'msvcp140.dll', 'msvcp140_1.dll', 'msvcp140_2.dll', 'msvcp140_atomic_wait.dll', 'msvcp140_codecvt_ids.dll', 'concrt140.dll', 'vccorlib140.dll')
    foreach ($sourceDir in @((Join-Path $env:WINDIR 'System32'), (Join-Path $staging 'WebView2Runtime'))) {
        if (-not (Test-Path (Join-Path $sourceDir 'vcruntime140.dll'))) { continue }
        foreach ($dll in $crtNames) {
            $src = Join-Path $sourceDir $dll
            if (-not (Test-Path $src) -or (Test-Path (Join-Path $staging $dll))) { continue }
            $sig = Get-AuthenticodeSignature $src
            if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
                throw "VC runtime DLL must have a valid Microsoft signature: $src"
            }
            Copy-Item $src (Join-Path $staging $dll) -Force
        }
        if (Test-Path (Join-Path $staging 'vcruntime140.dll')) { break }
    }
}
if ($WithoutCalls) { Remove-Item (Join-Path $staging 'livekit_ffi.dll'), (Join-Path $staging 'livekit_ffi.LICENSE.md') }
$requiredFiles = @('TaoWindows.exe', 'TaoWindows.pri', 'App.xbf', 'MainWindow.xbf', 'MainPage.xbf', 'TaoThreadView.xbf', 'Microsoft.WindowsAppRuntime.Insights.Resource.dll', 'tao_core.dll', 'hostfxr.dll', 'hostpolicy.dll', 'coreclr.dll', 'vcruntime140.dll', 'vcruntime140_1.dll', 'msvcp140.dll', 'Microsoft.UI.Xaml.dll', 'Assets\AppIcon.ico')
if (-not $WithoutCalls) { $requiredFiles += 'livekit_ffi.dll', 'livekit_ffi.LICENSE.md' }
if (-not $WithoutWebView2) { $requiredFiles += 'WebView2Runtime\msedgewebview2.exe' }
foreach ($required in $requiredFiles) {
    if (-not (Test-Path (Join-Path $staging $required))) { throw "Portable dependency missing: $required" }
}
if (-not [string]::IsNullOrEmpty($ThirdPartyLicences)) {
    & (Join-Path $PSScriptRoot 'collect-licences.ps1') -Staging $staging -NativeLicences $ThirdPartyLicences -WebView2Version $browserVersion
}
$config = Get-Content (Join-Path $staging 'TaoWindows.runtimeconfig.json') -Raw | ConvertFrom-Json
if ($null -ne $config.runtimeOptions.framework -or $null -ne $config.runtimeOptions.frameworks) { throw 'Publish is framework-dependent, not portable.' }
if ($WithoutWebView2) {
    $included = '.NET, Windows App SDK/WinUI and the Rust core are included.'
    $browserNote = "Mini Apps and the players inside TaoS use Microsoft Edge WebView2, which Windows 11 has and most Windows 10 PCs too.`r`nIf Mini Apps say it is missing: https://developer.microsoft.com/microsoft-edge/webview2/consumer/"
} else {
    $included = '.NET, Windows App SDK/WinUI, Rust core and fixed WebView2 are included.'
    $browserNote = "Fixed WebView2 is updated by replacing the portable bundle; it does not auto-update.`r`nOn Windows 10, if Mini Apps report a sandbox access error, run Prepare-WebView2.cmd once."
}
$callsNote = if ($WithoutCalls) { 'This build has no calls.' } else { "Calls use LiveKit's livekit-ffi with WebRTC inside: see livekit_ffi.LICENSE.md." }
@"
TaoS for Windows x64 - portable build $BuildNumber

Extract the WHOLE archive, then run TaoWindows.exe. Do not run it from inside ZIP.
$included
No MSIX registration, admin installer or separate .NET installation is needed.
Your account stays in Windows Credential Vault and per-user app data, not this folder.
Copying this folder does NOT transfer an account. Import it explicitly in TaoS.

The application is currently unsigned: SmartScreen can show an unknown-publisher warning.
$callsNote
Microsoft runtime components remain copyright Microsoft under their redistribution terms.
$browserNote
Keep files together when updating. Do not delete/replace an app folder while it is running.
Source: https://github.com/bobuk-io/taos ($SourceRevision)
"@ | Set-Content (Join-Path $staging 'README.txt') -Encoding UTF8
@'
@echo off
cd /d "%~dp0"
start "TaoS" "%~dp0TaoWindows.exe"
'@ | Set-Content (Join-Path $staging 'Start TaoS.cmd') -Encoding ASCII
if (-not $WithoutWebView2) {
@'
@echo off
icacls "%~dp0WebView2Runtime" /grant "*S-1-15-2-1:(OI)(CI)(RX)" "*S-1-15-2-2:(OI)(CI)(RX)" /T
pause
'@ | Set-Content (Join-Path $staging 'Prepare-WebView2.cmd') -Encoding ASCII
}
[ordered]@{
    build = $BuildNumber; source_revision = $SourceRevision; architecture = 'x64'
    created_at_utc = (Get-Date).ToUniversalTime().ToString('o')
    dotnet_self_contained = $true; windows_app_sdk_self_contained = $true
    webview2_version = $(if ($WithoutWebView2) { $null } else { $browserVersion })
    livekit_ffi_sha256 = $(if ($WithoutCalls) { $null } else { (Get-FileHash (Join-Path $staging 'livekit_ffi.dll') -Algorithm SHA256).Hash.ToLowerInvariant() })
} | ConvertTo-Json | Set-Content (Join-Path $staging 'portable-build.json') -Encoding UTF8
# Check the actual unpackaged EXE from a foreign CWD with no installed-.NET fallback.
$proof = Join-Path $staging 'portable-check.json'
$previousRoot = $env:DOTNET_ROOT
$previousLookup = $env:DOTNET_MULTILEVEL_LOOKUP
try {
    $env:DOTNET_ROOT = Join-Path $staging 'no-global-dotnet'
    $env:DOTNET_MULTILEVEL_LOOKUP = '0'
    $process = Start-Process (Join-Path $staging 'TaoWindows.exe') -ArgumentList @('--portable-check', "`"$proof`"") -WorkingDirectory $env:TEMP -PassThru
    $null = $process.Handle
    if (-not $process.WaitForExit(60000)) { $process.Kill(); throw 'Isolated portable check timed out.' }
    if ($process.ExitCode -ne 0 -or -not (Test-Path $proof)) { throw "Portable check failed: exit $($process.ExitCode); $proof" }
    $checked = Get-Content $proof -Raw | ConvertFrom-Json
    if (-not $checked.passed) { throw "Portable check failed: $proof" }
    if ($checked.webview2_bundled -eq [bool]$WithoutWebView2) { throw "The bundled WebView2 is not as asked for: $proof" }
    if ($checked.livekit_ffi -eq [bool]$WithoutCalls) { throw "livekit_ffi.dll is not as asked for: $proof" }
}
finally { $env:DOTNET_ROOT = $previousRoot; $env:DOTNET_MULTILEVEL_LOOKUP = $previousLookup }
Move-Item $staging $release
$zip = "$release.zip"
Compress-Archive -Path $release -DestinationPath $zip -CompressionLevel Optimal
$hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant()
"$hash  $name.zip" | Set-Content "$zip.sha256" -Encoding ASCII
Copy-Item $zip (Join-Path $destinationPath 'TaoS-Windows-x64-latest.zip') -Force
"$hash  TaoS-Windows-x64-latest.zip" | Set-Content (Join-Path $destinationPath 'TaoS-Windows-x64-latest.zip.sha256') -Encoding ASCII
# Never stop a user's running client. A busy latest folder can stay at its previous version.
$latest = Join-Path $destinationPath 'latest'
$running = Get-Process TaoWindows -ErrorAction SilentlyContinue
if (@($running).Count -eq 0) {
    if (Test-Path $latest) { Remove-Item $latest -Recurse -Force }
    Copy-Item $release $latest -Recurse
} else { Write-Warning 'TaoWindows is running; latest folder left untouched. The new versioned folder and latest ZIP are ready.' }
& (Join-Path $PSScriptRoot 'verify-portable.ps1') -Destination $destinationPath
Write-Host "Portable folder: $release"
Write-Host "Latest ZIP: $(Join-Path $destinationPath 'TaoS-Windows-x64-latest.zip')"
Write-Host "SHA256: $hash"

# Writes THIRD-PARTY-LICENCES.txt into a published client: the text it is given, which names the native libraries
# (tao-core's crates, LiveKit, WebRTC), and after it what this PC built in: the NuGet packages with their dependencies, the
# .NET runtime, the C runtime of the MinGW compiler, the Visual C++ runtime and the fixed WebView2. publish-portable.ps1 calls it
# for a build handed out to others (-ThirdPartyLicences). A package whose licence is not found stops it.
param(
    [Parameter(Mandatory)][string]$Staging,
    [Parameter(Mandatory)][string]$NativeLicences,
    # Empty for a client without the fixed WebView2 runtime.
    [string]$WebView2Version = ''
)
$ErrorActionPreference = 'Stop'
$rule = '=' * 100
$list = [Collections.Generic.List[string]]::new()
$texts = [ordered]@{}

$mit = @'
Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation
files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy,
modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the
Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
'@

function Add-Component([string]$Name, [string]$Licence, [string]$Address, [string[]]$Bodies) {
    $list.Add($Name)
    $list.Add("    Licence: $Licence")
    if ($Address) { $list.Add("    $Address") }
    foreach ($body in $Bodies) {
        $key = ($body -replace '\s+', ' ').Trim()
        if (-not $texts.Contains($key)) { $texts[$key] = @{ Text = $body.Trim(); Names = [Collections.Generic.List[string]]::new() } }
        if (-not $texts[$key].Names.Contains($Name)) { $texts[$key].Names.Add($Name) }
    }
}

function Get-Texts([string]$Folder) {
    @(Get-ChildItem -LiteralPath $Folder -File | Where-Object { $_.Name -match 'licen[cs]e|notice|copying' } | Sort-Object Name |
        ForEach-Object { [IO.File]::ReadAllText($_.FullName) })
}

# ---- NuGet and .NET: what this build restored, and the runtime packs of a self-contained publish.
$assets = Get-Content (Join-Path $PSScriptRoot 'obj\project.assets.json') -Raw | ConvertFrom-Json
$published = Get-Content (Join-Path $Staging 'TaoWindows.deps.json') -Raw | ConvertFrom-Json
$folders = @($assets.packageFolders.PSObject.Properties.Name)
$folders += Join-Path (Split-Path (Get-Command dotnet.exe).Source) 'packs'
$packages = @($assets.libraries.PSObject.Properties | Where-Object { $_.Value.type -eq 'package' } | ForEach-Object { $_.Name })
$packages += @($published.libraries.PSObject.Properties | Where-Object { $_.Value.type -eq 'runtimepack' } | ForEach-Object { $_.Name -replace '^runtimepack\.', '' })
if (@($packages | Where-Object { $_ -like 'Microsoft.NETCore.App.Runtime.*' }).Count -eq 0) { throw 'The published client names no .NET runtime pack.' }
# Tools of the build itself, nothing of which is in the client.
$packages = @($packages | Where-Object { $_ -notlike 'Microsoft.Windows.SDK.BuildTools*' } | Sort-Object -Unique)
foreach ($package in $packages) {
    $id, $version = $package -split '/'
    $folder = $null
    foreach ($root in $folders) {
        $candidate = Join-Path $root (Join-Path $id $version)
        if (Test-Path -LiteralPath $candidate) { $folder = $candidate; break }
    }
    if ($null -eq $folder) { throw "The package $package is in none of $($folders -join ', ')." }
    $bodies = @(Get-Texts $folder)
    $licence = 'see the text'
    $address = "https://www.nuget.org/packages/$id/$version"
    $copyright = ''
    $nuspec = Get-ChildItem -LiteralPath $folder -Filter '*.nuspec' -File | Select-Object -First 1
    if ($null -ne $nuspec) {
        $metadata = ([xml](Get-Content -LiteralPath $nuspec.FullName -Raw)).package.metadata
        $copyright = [string]$metadata.copyright
        if ($metadata.license.type -eq 'expression') { $licence = $metadata.license.'#text' }
        elseif ([string]$metadata.licenseUrl -and [string]$metadata.licenseUrl -notmatch 'deprecateLicenseUrl') { $licence = [string]$metadata.licenseUrl }
    }
    if ($bodies.Count -eq 0) {
        # A package can name a known licence instead of carrying it.
        if ($licence -eq 'MIT') { $bodies = @("$copyright`n`n$mit") }
        elseif ($licence -eq 'Apache-2.0') { $bodies = @("$copyright`nLicensed under the Apache License, Version 2.0; its text is in this file, above.") }
        elseif ($licence -match '^https://aka\.ms/WinSDKLicenseURL$') { $bodies = @("$copyright`nUnder the licence terms of the Microsoft Windows SDK: $licence") }
        else { throw "The package $package has neither a licence text nor a licence this script knows ($licence)." }
    }
    Add-Component ($package -replace '/', ' ') $licence $address $bodies
}
Add-Component 'SQLite (in SQLitePCLRaw.lib.e_sqlite3)' 'public domain' 'https://www.sqlite.org/copyright.html' @()

# ---- The compiler's own runtime inside tao_core.dll.
$compiler = $env:CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER
if (-not $compiler) { throw 'The MinGW compiler that built tao_core.dll is not known: run build.ps1.' }
$licences = Join-Path (Split-Path (Split-Path $compiler)) 'share\licenses'
$gcc = (& $compiler -dumpfullversion | Out-String).Trim()
foreach ($part in @(
        @{ Name = "libgcc of GCC $gcc (in tao_core.dll)"; Licence = 'GPL-3.0-or-later WITH GCC-exception-3.1'; Address = 'https://gcc.gnu.org'; Folders = @('libgcc', 'gcc-libs', 'gcc') },
        @{ Name = 'MinGW-w64 C runtime (in tao_core.dll)'; Licence = 'see the text'; Address = 'https://www.mingw-w64.org'; Folders = @('crt', 'headers') },
        @{ Name = 'winpthreads of MinGW-w64 (in tao_core.dll)'; Licence = 'MIT and BSD-3-Clause'; Address = 'https://www.mingw-w64.org'; Folders = @('libwinpthread', 'winpthreads') })) {
    $bodies = @()
    foreach ($name in $part.Folders) {
        $folder = Join-Path $licences $name
        if ($bodies.Count -eq 0 -and (Test-Path -LiteralPath $folder)) {
            $bodies = @(Get-ChildItem -LiteralPath $folder -File -Recurse | Sort-Object Name | ForEach-Object { [IO.File]::ReadAllText($_.FullName) })
        }
    }
    if ($bodies.Count -eq 0) { throw "No licence text for $($part.Name) below $licences." }
    Add-Component $part.Name $part.Licence $part.Address $bodies
}

# ---- Microsoft's runtimes, copied as files.
$crt = @(Get-ChildItem -LiteralPath $Staging -File | Where-Object { $_.Name -match '^(vcruntime|msvcp|concrt|vccorlib)140.*\.dll$' })
Add-Component "Microsoft Visual C++ runtime $($crt[0].VersionInfo.ProductVersion): $(@($crt | ForEach-Object { $_.Name }) -join ', ')" `
    'Microsoft''s terms for the Visual C++ runtime' 'https://visualstudio.microsoft.com/license-terms/vs2022-cruntime/' @()
if ($WebView2Version) {
    $webView = Join-Path $Staging 'WebView2Runtime'
    Add-Component "Microsoft Edge WebView2 Runtime, fixed version $WebView2Version" `
        'Microsoft''s terms for WebView2; WebView2Runtime\show_third_party_software_licenses.bat shows its open-source parts' `
        'https://developer.microsoft.com/en-us/microsoft-edge/webview2/' @()
    # Parts of that runtime with a licence file of their own, each under its folder's name.
    foreach ($notice in Get-ChildItem -LiteralPath $webView -File -Recurse | Where-Object { $_.Name -match '^(licen[cs]e|notice|copying)' }) {
        $part = $notice.DirectoryName.Substring($Staging.TrimEnd('\').Length + 1)
        Write-Host "A licence of its own in the WebView2 runtime: $part"
        Add-Component $part 'see the text' '' @([IO.File]::ReadAllText($notice.FullName))
    }
}

# ---- The file.
$lines = [Collections.Generic.List[string]]::new()
$lines.Add([IO.File]::ReadAllText($NativeLicences).TrimEnd())
$lines.Add("`n$rule`n`n.NET, NuGet packages and the runtimes of Microsoft and MinGW-w64`n")
$lines.AddRange($list)
foreach ($entry in $texts.Values) {
    $lines.Add("`n$rule`n$($entry.Names -join "`n")`n$('-' * 100)`n`n$($entry.Text)")
}
$text = (($lines -join "`n") -replace "`r`n", "`n") -replace "`n", "`r`n"
[IO.File]::WriteAllText((Join-Path $Staging 'THIRD-PARTY-LICENCES.txt'), $text + "`r`n", [Text.UTF8Encoding]::new($true))
Write-Host "THIRD-PARTY-LICENCES.txt: $($packages.Count) packages, $($texts.Count) texts added to the native libraries'."

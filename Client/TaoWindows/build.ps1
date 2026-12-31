param(
    [string]$GccPath = $env:TAO_WINDOWS_GCC,
    [switch]$BuildOnly,
    [string]$PortableOutput = (Join-Path $env:USERPROFILE 'TaoS-builds'),
    [string]$BuildNumber = (Get-Date -Format 'yyyyMMdd-HHmmss'),
    [string]$SourceRevision = 'unknown',
    [string]$ThirdPartyLicences = '',
    [switch]$WithoutWebView2,
    [switch]$WithoutCalls
)

$ErrorActionPreference = 'Stop'

$target = 'x86_64-pc-windows-gnu'
$coreManifest = Join-Path $PSScriptRoot '..\tao-core\Cargo.toml'

function Test-MingwCompiler([string]$Path) {
    $machine = & $Path -dumpmachine 2>$null
    if ($LASTEXITCODE -ne 0 -or $machine -notmatch '^x86_64-.*(mingw32|windows-gnu)$') {
        throw "Not an x64 MinGW compiler: $Path"
    }
    foreach ($library in @('libgcc.a', 'libgcc_eh.a')) {
        $resolved = & $Path "-print-file-name=$library" 2>$null
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($resolved) -or -not (Test-Path -LiteralPath $resolved)) {
            throw "$Path cannot resolve $library. Use a complete MinGW-w64 GCC toolchain, not LLVM-MinGW's gcc alias."
        }
    }
}

# SSH sessions can retain an old environment after a user variable is updated.
if ([string]::IsNullOrWhiteSpace($GccPath)) {
    $GccPath = [Environment]::GetEnvironmentVariable('TAO_WINDOWS_GCC', 'User')
}
if (-not [string]::IsNullOrWhiteSpace($GccPath)) {
    $compiler = (Get-Command $GccPath -CommandType Application -ErrorAction Stop).Source
    Test-MingwCompiler $compiler
}
else {
    $compiler = $null
    foreach ($candidate in @(Get-Command gcc.exe, x86_64-w64-mingw32-gcc.exe -CommandType Application -All -ErrorAction SilentlyContinue)) {
        try {
            Test-MingwCompiler $candidate.Source
            $compiler = $candidate.Source
            break
        }
        catch {
            Write-Warning $_.Exception.Message
        }
    }
    if ($null -eq $compiler) {
        throw 'Install MinGW-w64 GCC with libgcc.a and libgcc_eh.a, then add its bin directory to PATH or pass -GccPath C:\path\to\gcc.exe.'
    }
}

Write-Host "Using MinGW compiler: $compiler"
$env:PATH = "$(Split-Path $compiler);$env:PATH"
$env:CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER = $compiler
$env:CC_x86_64_pc_windows_gnu = $compiler
$dotnetPath = Join-Path $env:USERPROFILE 'scoop\apps\dotnet-sdk\current\dotnet.exe'
if (-not (Test-Path $dotnetPath)) {
    $dotnetCommand = Get-Command dotnet.exe -ErrorAction SilentlyContinue
    $dotnetPath = if ($null -ne $dotnetCommand) { $dotnetCommand.Source } else { $null }
}
if ($null -eq $dotnetPath -or -not (Test-Path $dotnetPath)) {
    throw 'Install the .NET 10 SDK and make dotnet.exe available on PATH.'
}

Push-Location $PSScriptRoot
try {
    cargo build --locked --release --target $target --manifest-path $coreManifest
    if ($LASTEXITCODE -ne 0) {
        throw 'Building tao-core failed.'
    }

    $nativeLibrary = Join-Path $PSScriptRoot "..\tao-core\target\$target\release\tao_core.dll"
    Copy-Item $nativeLibrary (Join-Path $PSScriptRoot 'Native\tao_core.dll') -Force

    & (Join-Path $PSScriptRoot 'fetch-livekit.ps1')

    & $dotnetPath build TaoWindows.csproj --configuration Release --runtime win-x64
    if ($LASTEXITCODE -ne 0) {
        throw 'Building TaoWindows failed.'
    }

    & $dotnetPath run --project (Join-Path $PSScriptRoot 'interop-smoke\InteropSmoke.csproj') --configuration Release
    if ($LASTEXITCODE -ne 0) {
        throw 'The .NET/Rust interop smoke test failed.'
    }
}
finally {
    Pop-Location
}

if (-not $BuildOnly) {
    & (Join-Path $PSScriptRoot 'publish-portable.ps1') -SkipBuild -Destination $PortableOutput -BuildNumber $BuildNumber -SourceRevision $SourceRevision -ThirdPartyLicences $ThirdPartyLicences -WithoutWebView2:$WithoutWebView2 -WithoutCalls:$WithoutCalls
}

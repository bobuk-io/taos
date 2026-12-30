param(
    [Parameter(Mandatory)][string]$ExePath,
    [string]$ReportPath = (Join-Path $env:TEMP 'taos-ui-check.json'),
    [string]$ScreenshotPath
)
# Run in an INTERACTIVE user session, e.g. a scheduled task with LogonType Interactive.
# This launches and politely closes only its own process. Never replace/stop a user's running client.
$ErrorActionPreference = 'Stop'
if ((Get-Process -Id $PID).SessionId -eq 0) { throw 'UI check needs an interactive desktop, not an SSH/service session.' }
if (Get-Process TaoWindows -ErrorAction SilentlyContinue) { throw 'TaoS is already running. Ask its owner to quit; never stop it for this check.' }
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$process = Start-Process -FilePath ([IO.Path]::GetFullPath($ExePath)) -ArgumentList '--ui-check' -PassThru
try {
    $deadline = (Get-Date).AddSeconds(30)
    $names = @()
    do {
        Start-Sleep -Milliseconds 500
        $process.Refresh()
        if ($process.HasExited) { throw "TaoS exited before opening its window (exit $($process.ExitCode)); inspect LocalState\crash.log." }
        if ($process.MainWindowHandle -ne 0) {
            $window = [Windows.Automation.AutomationElement]::FromHandle($process.MainWindowHandle)
            $elements = $window.FindAll([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.Condition]::TrueCondition)
            $names = @($elements | ForEach-Object { $_.Current.Name })
        }
    } until (($names -contains 'I Have an Invitation' -or $names -contains 'Settings') -or (Get-Date) -ge $deadline)
    if (-not ($names -contains 'I Have an Invitation' -or $names -contains 'Settings')) { throw 'The window opened, but its main page did not load (missing PRI/XBF or failed navigation).' }
    if ($ScreenshotPath) {
        Add-Type -AssemblyName System.Windows.Forms,System.Drawing
        $bounds = [Windows.Forms.Screen]::PrimaryScreen.Bounds
        $bitmap = New-Object Drawing.Bitmap($bounds.Width,$bounds.Height)
        $graphics = [Drawing.Graphics]::FromImage($bitmap)
        try { $graphics.CopyFromScreen($bounds.Location,[Drawing.Point]::Empty,$bounds.Size); $bitmap.Save($ScreenshotPath,[Drawing.Imaging.ImageFormat]::Png) }
        finally { $graphics.Dispose(); $bitmap.Dispose() }
    }
    @{ passed=$true; exe=$process.Path; pid=$process.Id; interactive_session=$process.SessionId; onboarding=($names -contains 'I Have an Invitation'); workspace=($names -contains 'Settings') } |
        ConvertTo-Json | Set-Content -Encoding UTF8 $ReportPath
}
finally {
    if (-not $process.HasExited) {
        $null = $process.CloseMainWindow()
        if (-not $process.WaitForExit(10000)) { Write-Warning 'The check client did not quit politely. It was NOT killed; ask the owner.' }
    }
}

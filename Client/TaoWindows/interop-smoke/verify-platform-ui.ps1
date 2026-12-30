param(
    [Parameter(Mandatory)][string]$ExePath,
    [string]$ArtifactDirectory = (Join-Path $env:TEMP ('TaoS-platform-' + [guid]::NewGuid().ToString('N'))),
    [switch]$ExpectNoCamera
)
# Isolated INTERACTIVE test user only: this registers the executable as the taos:// handler.
# No real account, running client, forced termination, real server or production credentials are allowed.
$ErrorActionPreference = 'Stop'
if ((Get-Process -Id $PID).SessionId -eq 0) { throw 'Use an interactive scheduled task/user session.' }
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run this platform test without elevation; enable UAC and use RunLevel Limited.' }
if (Get-Process TaoWindows -ErrorAction SilentlyContinue) { throw 'A client is running; ask its owner to quit. Do not stop it for this test.' }
New-Item -ItemType Directory -Force $ArtifactDirectory | Out-Null
Start-Transcript -Path (Join-Path $ArtifactDirectory 'platform.log') -Force
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Windows.Forms
Add-Type @'
using System;using System.Runtime.InteropServices;public static class TaoPlatformNative{
[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr w);
[DllImport("user32.dll",EntryPoint="PostMessageW",SetLastError=true)] public static extern bool PostMessage(IntPtr w,uint m,IntPtr a,IntPtr b);
[DllImport("user32.dll",CharSet=CharSet.Unicode)] public static extern IntPtr FindWindow(string c,string n);
[DllImport("user32.dll",EntryPoint="SendMessageW")] public static extern IntPtr SendMessage(IntPtr w,uint m,IntPtr a,IntPtr b);
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr w,out uint p);
[DllImport("user32.dll")] public static extern int GetMenuItemCount(IntPtr menu);
[DllImport("user32.dll",CharSet=CharSet.Unicode)] public static extern int GetMenuString(IntPtr menu,uint item,System.Text.StringBuilder text,int length,uint flags);
[StructLayout(LayoutKind.Sequential)] public struct Rect{public int Left,Top,Right,Bottom;}
[DllImport("user32.dll")] public static extern bool GetMenuItemRect(IntPtr owner,IntPtr menu,uint item,out Rect rect);
[DllImport("user32.dll")] public static extern bool SetCursorPos(int x,int y);
[DllImport("user32.dll")] public static extern void mouse_event(uint flags,uint x,uint y,uint data,UIntPtr extra);
}
'@
$root = Join-Path $env:LOCALAPPDATA 'TaoSilence\LocalState'
New-Item -ItemType Directory -Force $root | Out-Null
$settings = Join-Path $root 'settings.json'
$backup = if (Test-Path $settings) { [IO.File]::ReadAllBytes($settings) } else { $null }
$values = if ($backup) { [Text.Encoding]::UTF8.GetString($backup) | ConvertFrom-Json } else { [pscustomobject]@{} }
if ($values.'account-id') { throw 'A real account is configured; refusing the fixture.' }
$vault = [Windows.Security.Credentials.PasswordVault,Windows.Security.Credentials,ContentType=WindowsRuntime]::new()
try { $credentials = @($vault.FindAllByResource('TaoSilence')) } catch { $credentials = @() }
if ($credentials.Count) { throw 'Existing TaoS credentials found; use an isolated test user.' }
foreach ($name in @('keep-in-tray','start-with-windows','handle-taos-links')) { $values | Add-Member -NotePropertyName $name -NotePropertyValue $true -Force }
$values | ConvertTo-Json -Depth 8 | Set-Content $settings -Encoding UTF8
$run = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Software\Microsoft\Windows\CurrentVersion\Run')
$oldRun = $run.GetValue('TaoSilence')
$process = $null; $window = [IntPtr]::Zero
function Window {
    $process.Refresh(); if ($process.HasExited) { throw 'Client exited unexpectedly.' }
    if ($process.MainWindowHandle -eq [IntPtr]::Zero) { return $null }
    [Windows.Automation.AutomationElement]::FromHandle($process.MainWindowHandle)
}
function Find([string]$name) {
    $w = Window; if (-not $w) { return $null }
    $w.FindFirst([Windows.Automation.TreeScope]::Descendants,(New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::NameProperty,$name)))
}
function ById([string]$id) {
    $w = Window; if (-not $w) { return $null }
    $w.FindFirst([Windows.Automation.TreeScope]::Descendants,(New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::AutomationIdProperty,$id)))
}
function WaitFor([string]$name) {
    $deadline = (Get-Date).AddSeconds(30)
    do { Start-Sleep -Milliseconds 150; $e = Find $name } until ($e -or (Get-Date) -gt $deadline)
    if (-not $e) { throw "Timed out waiting for $name" }; return $e
}
function Invoke([string]$name) {
    $e = Find $name; if (-not $e) { throw "Missing control: $name" }
    $e.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
try {
    $process = Start-Process ([IO.Path]::GetFullPath($ExePath)) -PassThru
    $null = WaitFor 'I Have an Invitation'; $process.Refresh(); $window = $process.MainWindowHandle
    $startup = $run.GetValue('TaoSilence')
    if (-not $startup -or -not $startup.EndsWith(' --background')) { throw 'Per-user startup registration missing.' }
    $null = $process.CloseMainWindow(); Start-Sleep -Milliseconds 500; $process.Refresh()
    if ($process.HasExited -or [TaoPlatformNative]::IsWindowVisible($window)) { throw 'Close did not keep the client in the tray.' }
    $background = Start-Process $ExePath -ArgumentList '--background' -PassThru
    if (-not $background.WaitForExit(15000) -or $background.ExitCode -ne 0) { throw 'Warm background activation did not redirect.' }
    if ([TaoPlatformNative]::IsWindowVisible($window)) { throw 'Background activation opened the window.' }
    $link = 'taos://transfer-account?payload=diagnostic-no-real-keys'
    $warm = Start-Process $ExePath -ArgumentList $link -PassThru
    if (-not $warm.WaitForExit(15000) -or $warm.ExitCode -ne 0) { throw 'Warm link activation did not redirect.' }
    $null = WaitFor 'Connect account'
    if ((ById 'TransferPayloadBox').GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value -ne $link) { throw 'Transfer was not staged for confirmation.' }
    if (@(Get-Process TaoWindows).Count -ne 1) { throw 'More than one client owns the local account store.' }
    Start-Process 'taos://invite?server=http%3A%2F%2F127.0.0.1%3A9&code=0123456789abcdefghij'
    $null = WaitFor 'Invitation'; Invoke 'Cancel' # No keys, registration or external network.
    if ($ExpectNoCamera) { Invoke 'Scan Baukode'; $null = WaitFor 'Camera unavailable'; $null = WaitFor 'Camera settings'; Invoke 'Cancel' }
    Start-Sleep -Milliseconds 500
    if (-not [TaoPlatformNative]::PostMessage($window,0x8051,[IntPtr]::Zero,[IntPtr]0x0205)) { throw 'Could not open the test client tray menu.' }
    Start-Sleep -Milliseconds 500
    $popup = [TaoPlatformNative]::FindWindow('#32768',$null)
    $owner = [uint32]0; $null = [TaoPlatformNative]::GetWindowThreadProcessId($popup,[ref]$owner)
    if ($owner -ne $process.Id) { throw 'The native menu does not belong to this test process.' }
    $menu = [TaoPlatformNative]::SendMessage($popup,0x01E1,[IntPtr]::Zero,[IntPtr]::Zero)
    $label = New-Object Text.StringBuilder 256
    $null = [TaoPlatformNative]::GetMenuString($menu,1,$label,256,0x400)
    if ([TaoPlatformNative]::GetMenuItemCount($menu) -ne 2 -or $label.ToString() -ne 'Quit TaoS') { throw 'Native Quit target could not be verified.' }
    $rect = New-Object TaoPlatformNative+Rect
    if (-not [TaoPlatformNative]::GetMenuItemRect($window,$menu,1,[ref]$rect)) { throw 'No native Quit menu rectangle.' }
    $null = [TaoPlatformNative]::SetCursorPos([int](($rect.Left+$rect.Right)/2),[int](($rect.Top+$rect.Bottom)/2))
    [TaoPlatformNative]::mouse_event(2,0,0,0,[UIntPtr]::Zero); [TaoPlatformNative]::mouse_event(4,0,0,0,[UIntPtr]::Zero)
    if (-not $process.WaitForExit(10000)) { throw 'Quit did not terminate the client politely.' }
    @{ passed=$true; tray_close=$true; tray_quit=$true; single_instance=$true; os_protocol=$true; staged_transfer=$true; invitation_confirmation=$true; no_camera_fallback=[bool]$ExpectNoCamera; startup=$true; external_network=$false } |
        ConvertTo-Json | Set-Content (Join-Path $ArtifactDirectory 'platform-check.json') -Encoding UTF8
}
finally {
    if ($process -and -not $process.HasExited) {
        (New-Object -ComObject WScript.Shell).SendKeys('{ESC}')
        @{ 'keep-in-tray'=$false } | ConvertTo-Json | Set-Content $settings -Encoding UTF8
        if ($window -ne [IntPtr]::Zero) { $null = [TaoPlatformNative]::PostMessage($window,0x0010,[IntPtr]::Zero,[IntPtr]::Zero) }
        else { $null = $process.CloseMainWindow() }
        if (-not $process.WaitForExit(10000)) { Write-Warning 'Diagnostic did not quit; it was NOT killed. Ask the owner.' }
    }
    if ($backup) { [IO.File]::WriteAllBytes($settings,$backup) } else { Remove-Item $settings -ErrorAction SilentlyContinue }
    if ($null -ne $oldRun) { $run.SetValue('TaoSilence',$oldRun) } else { $run.DeleteValue('TaoSilence',$false) }
    $run.Dispose()
    Stop-Transcript
}

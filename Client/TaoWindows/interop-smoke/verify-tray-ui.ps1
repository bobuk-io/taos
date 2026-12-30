param(
 [Parameter(Mandatory)][string]$ExePath,
 [Parameter(Mandatory)][string]$FixtureDirectory,
 [string]$ArtifactDirectory=(Join-Path $env:TEMP ('TaoS-tray-'+[guid]::NewGuid().ToString('N'))),
 [switch]$AllowInspectedCenterLayout
)
# Isolated interactive test user only. An elevated UIA controller launches the actual
# client through a Limited task and verifies its native token is NOT elevated.
# Never use a real account. The loopback fixture must be created by --ui-broker.
$ErrorActionPreference='Stop'
$ExePath=(Resolve-Path -LiteralPath $ExePath).Path
if((Get-Process -Id $PID).SessionId-eq 0){throw 'An interactive desktop is required'}
New-Item -ItemType Directory -Force $ArtifactDirectory|Out-Null
Start-Transcript -Path (Join-Path $ArtifactDirectory 'tray.log') -Force
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Windows.Forms,System.Drawing
Add-Type @'
using System;using System.Runtime.InteropServices;public static class TrayDeliveryNative{
[DllImport("user32.dll")] public static extern bool SetCursorPos(int x,int y);
[DllImport("user32.dll")] public static extern void mouse_event(uint f,uint x,uint y,uint d,UIntPtr e);
[DllImport("user32.dll")] public static extern void keybd_event(byte key,byte scan,uint f,UIntPtr e);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
[DllImport("advapi32.dll",SetLastError=true)] static extern bool OpenProcessToken(IntPtr process,uint access,out IntPtr token);
[DllImport("advapi32.dll",SetLastError=true)] static extern bool GetTokenInformation(IntPtr token,int kind,out int value,int length,out int returned);
[DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr token);
public static bool IsElevated(IntPtr process){IntPtr token;if(!OpenProcessToken(process,8,out token))throw new System.ComponentModel.Win32Exception();try{int value,returned;if(!GetTokenInformation(token,20,out value,4,out returned))throw new System.ComponentModel.Win32Exception();return value!=0;}finally{CloseHandle(token);}}
}
'@
$principal=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if(-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'The shell UIA controller requires elevation; the client will be launched separately with a verified non-elevated token.'}
if(Get-Process TaoWindows -ErrorAction SilentlyContinue){throw 'A client is running; refusing to replace it'}
$fixture=Get-Content (Join-Path $FixtureDirectory 'fixture.json') -Raw|ConvertFrom-Json
$server=[Uri]$fixture.server
if(-not $server.IsLoopback -or $server.Scheme-ne 'http'){throw 'Only the local hermetic HTTP fixture is allowed'}
$root=Join-Path $env:LOCALAPPDATA 'TaoSilence\LocalState';$settings=Join-Path $root 'settings.json'
$backup=if(Test-Path $settings){[IO.File]::ReadAllBytes($settings)}else{$null}
if($backup -and ([Text.Encoding]::UTF8.GetString($backup)|ConvertFrom-Json).'account-id'){throw 'A real account is configured; refusing to replace it'}
$vault=[Windows.Security.Credentials.PasswordVault,Windows.Security.Credentials,ContentType=WindowsRuntime]::new()
try{$existing=@($vault.FindAllByResource('TaoSilence'))}catch{$existing=@()}
if($existing.Count){throw 'Existing credentials found; refusing the fixture'}
# The registry of several accounts: a PC without accounts has none, and the fixture's must not outlive its keys.
$registry=@('accounts.tsl','accounts.key')|ForEach-Object{Join-Path $root $_}
if($registry|Where-Object{Test-Path $_}){throw 'This PC already keeps accounts; refusing the fixture'}
$clientTask='TaoS-tray-fixture-'+[guid]::NewGuid().ToString('N')
$p=$null
function Window {$p.Refresh();if($p.HasExited){throw 'Client exited'};if($p.MainWindowHandle -eq [IntPtr]::Zero){return $null};[Windows.Automation.AutomationElement]::FromHandle($p.MainWindowHandle)}
function Find([string]$name){$w=Window;if(-not $w){return $null};$w.FindFirst([Windows.Automation.TreeScope]::Descendants,(New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::NameProperty,$name)))}
function ById([string]$id){$w=Window;if(-not $w){return $null};$w.FindFirst([Windows.Automation.TreeScope]::Descendants,(New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::AutomationIdProperty,$id)))}
function WaitFor([string]$name){$deadline=(Get-Date).AddSeconds(30);do{Start-Sleep -Milliseconds 150;$e=Find $name}until($e -or (Get-Date)-gt $deadline);if(-not $e){throw "Timed out waiting for $name"};return $e}
function Invoke([string]$name){$e=Find $name;if(-not $e){throw "Missing control $name"};$e.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()}
function ClickElement($e){if(-not $e){throw 'Click target missing'};$r=$e.Current.BoundingRectangle;if($r.IsEmpty -or $e.Current.IsOffscreen){throw 'Click target is off screen'};$null=[TrayDeliveryNative]::SetCursorPos([int]($r.X+$r.Width/2),[int]($r.Y+$r.Height/2));[TrayDeliveryNative]::mouse_event(2,0,0,0,[UIntPtr]::Zero);[TrayDeliveryNative]::mouse_event(4,0,0,0,[UIntPtr]::Zero)}
function NotificationText {
 $root=[Windows.Automation.AutomationElement]::RootElement
 $exact=$root.FindFirst([Windows.Automation.TreeScope]::Descendants,(New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::NameProperty,'New message')))
 if($exact){return $exact}
 $root.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition)|Where-Object{$_.Current.Name -like '*New message*'}|Select-Object -First 1
}
function WaitNotification {
 $deadline=(Get-Date).AddSeconds(10);do{Start-Sleep -Milliseconds 100;$e=NotificationText}until($e -or (Get-Date)-gt $deadline)
 if(-not $e){
  [TrayDeliveryNative]::keybd_event(0x1B,0,0,[UIntPtr]::Zero);[TrayDeliveryNative]::keybd_event(0x1B,0,2,[UIntPtr]::Zero)
  [TrayDeliveryNative]::keybd_event(0x5B,0,0,[UIntPtr]::Zero);[TrayDeliveryNative]::keybd_event(0x4E,0,0,[UIntPtr]::Zero);[TrayDeliveryNative]::keybd_event(0x4E,0,2,[UIntPtr]::Zero);[TrayDeliveryNative]::keybd_event(0x5B,0,2,[UIntPtr]::Zero)
  Start-Sleep 4;$e=NotificationText # The cards move while the center opens.
 }
 if(-not $e){
  [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition)|ForEach-Object{$_.Current.Name}|Set-Content (Join-Path $ArtifactDirectory 'notification-center-elements.txt') -Encoding UTF8
  $bounds=[Windows.Forms.Screen]::PrimaryScreen.Bounds;$bmp=New-Object Drawing.Bitmap($bounds.Width,$bounds.Height);$g=[Drawing.Graphics]::FromImage($bmp);$g.CopyFromScreen($bounds.Location,[Drawing.Point]::Empty,$bounds.Size);$bmp.Save((Join-Path $ArtifactDirectory 'notification-center.png'),[Drawing.Imaging.ImageFormat]::Png);$g.Dispose();$bmp.Dispose()
  # This Windows image exposes no notification-center descendants to UIA (even to
  # an elevated controller). The captured 1280x800 layout was visually inspected:
  # first notification card is at this point. Clicking must restore a DIFFERENT
  # expected chat with the freshly decrypted body, or the test fails below.
  if(-not $AllowInspectedCenterLayout -or $bounds.Width-ne 1280 -or $bounds.Height-ne 800){throw 'Toast center is not exposed to UIA. Inspect notification-center.png; explicitly allow the known 1280x800 layout only if it matches.'}
  $script:usedCenterLayout=$true
  return [PSCustomObject]@{Current=[PSCustomObject]@{BoundingRectangle=[Windows.Rect]::new(1100,150,1,1);IsOffscreen=$false}}
 }
 return $e
}
try{
 $action=New-ScheduledTaskAction -Execute $ExePath
 $clientPrincipal=New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
 $null=Register-ScheduledTask -TaskName $clientTask -Action $action -Principal $clientPrincipal -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero)) -Force
 Start-ScheduledTask -TaskName $clientTask
 $deadline=(Get-Date).AddSeconds(20);do{Start-Sleep -Milliseconds 100;$p=Get-Process TaoWindows -ErrorAction SilentlyContinue}until($p -or (Get-Date)-gt $deadline)
 if(-not $p){throw 'Fixture client did not start'}
 if([TrayDeliveryNative]::IsElevated($p.Handle)){throw 'The actual app token is elevated. Enable UAC and use RunLevel Limited.'}
 # No server field (docs/client-ui.md §4.22.1): the fixture's transfer link names its loopback server.
 $null=WaitFor 'Transfer from Another Device';Invoke 'Transfer from Another Device';$null=WaitFor 'Connect account'
 (ById 'TransferPayloadBox').GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($fixture.transfer)
 Invoke 'Connect account';$null=WaitFor 'Continue';Invoke 'Continue';$null=WaitFor 'Alice';$null=[TrayDeliveryNative]::SetForegroundWindow($p.MainWindowHandle)
 ClickElement (WaitFor 'We');Start-Sleep 1
 if((ById 'ChatTitle').Current.Name-ne 'We'){throw 'Starting We chat did not open'}
 $deadline=(Get-Date).AddSeconds(20);do{$state=Invoke-RestMethod ($fixture.server+'/test/state');Start-Sleep -Milliseconds 100}until($state.sockets -gt 0 -or (Get-Date)-gt $deadline)
 if($state.sockets-lt 1){throw 'Live WebSocket did not connect'}
 Write-Host 'STEP direct message while window closed'
 $null=$p.CloseMainWindow();Start-Sleep -Milliseconds 500
 $null=Invoke-RestMethod ($fixture.server+'/test/publish') -Method Post
 $notification=WaitNotification;ClickElement $notification
 $null=WaitFor 'Hermetic tray delivery';if((ById 'ChatTitle').Current.Name-ne 'Alice'){throw 'Notification did not reopen its direct chat'}
 # The center stays open after a card in it was pressed, and Win+N below would then close it: closed here, by the same keys.
 if($script:usedCenterLayout){[TrayDeliveryNative]::keybd_event(0x5B,0,0,[UIntPtr]::Zero);[TrayDeliveryNative]::keybd_event(0x4E,0,0,[UIntPtr]::Zero);[TrayDeliveryNative]::keybd_event(0x4E,0,2,[UIntPtr]::Zero);[TrayDeliveryNative]::keybd_event(0x5B,0,2,[UIntPtr]::Zero);Start-Sleep 2}
 Write-Host 'STEP We message while window closed'
 $null=$p.CloseMainWindow();Start-Sleep -Milliseconds 500
 $null=Invoke-RestMethod ($fixture.server+'/test/publish?chat=we') -Method Post
 $notification=WaitNotification;ClickElement $notification
 $null=WaitFor 'Alice: Hermetic We delivery';if((ById 'ChatTitle').Current.Name-ne 'We'){throw 'Notification did not reopen We'}
 $state=Invoke-RestMethod ($fixture.server+'/test/state');if($state.history-ne 2){throw 'Fixture did not retain both encrypted messages'}
 $deadline=(Get-Date).AddSeconds(10);do{$state=Invoke-RestMethod ($fixture.server+'/test/state');Start-Sleep -Milliseconds 100}until($state.pending-eq 0 -or (Get-Date)-gt $deadline)
 if($state.pending-ne 0){throw 'Client did not acknowledge the delivered envelopes'}
 @{passed=$true;real_windows_notifications=$true;client_elevated=$false;live_socket=$true;direct_tray_delivery=$true;we_tray_delivery=$true;notification_chat_navigation=$true;center_layout_fallback=[bool]$script:usedCenterLayout;encryption=$true;ack=$true;fixture_only=$true;external_network=$false}|ConvertTo-Json|Set-Content (Join-Path $ArtifactDirectory 'result.json') -Encoding UTF8
}catch{
 $_|Out-String|Set-Content (Join-Path $ArtifactDirectory 'error.txt') -Encoding UTF8
 try{
  if(-not $p -or $p.HasExited){throw 'No live fixture client to inspect'}
  $warm=Start-Process $ExePath -ArgumentList '--ui-check' -PassThru;$null=$warm.WaitForExit(10000)
  $null=WaitFor 'Settings';Invoke 'Settings';Start-Sleep 1
  (Window).FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition)|ForEach-Object{$_.Current.Name}|Where-Object{$_ -match 'notification|unavailable|error|register'}|Set-Content (Join-Path $ArtifactDirectory 'notification-debug.txt') -Encoding UTF8
  if(Find 'Cancel'){Invoke 'Cancel'}
 }catch{}
 throw
}
finally{
 if($p -and -not $p.HasExited){
  (New-Object -ComObject WScript.Shell).SendKeys('{ESC}')
  New-Item -ItemType Directory -Force $root|Out-Null
  $current=if(Test-Path $settings){Get-Content $settings -Raw|ConvertFrom-Json}else{[PSCustomObject]@{}};$current|Add-Member -NotePropertyName 'keep-in-tray' -NotePropertyValue $false -Force;$current|ConvertTo-Json -Depth 8|Set-Content $settings -Encoding UTF8
  $null=$p.CloseMainWindow();if(-not $p.WaitForExit(10000)){throw 'Fixture client did not quit politely; cleanup was not forced'}
 }
 try{$credential=$vault.Retrieve('TaoSilence',$fixture.account_id);$vault.Remove($credential)}catch{}
 $registry|Remove-Item -Force -ErrorAction SilentlyContinue
 if($backup){[IO.File]::WriteAllBytes($settings,$backup)}else{Remove-Item $settings -ErrorAction SilentlyContinue}
 Unregister-ScheduledTask -TaskName $clientTask -Confirm:$false -ErrorAction SilentlyContinue
 $hash=[Security.Cryptography.SHA256]::Create();$scope=([BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($fixture.server+"`n"+$fixture.account_id)))).Replace('-','').ToLower();$hash.Dispose()
 foreach($path in @("tao-$scope.db","tao-$scope.db-wal","tao-$scope.db-shm","account-profiles\$scope.json","avatar-videos\$scope","encrypted-files\$scope","file-vault\$scope")){$full=Join-Path $root $path;if(Test-Path $full){Remove-Item $full -Recurse -Force}}
}

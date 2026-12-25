param([ValidateSet('Calibrate','AutoPrepare','DryRun','Schedule','Unschedule','Run','TestSubmit','Validate','Status','WakeTest')][string]$Mode='DryRun',[switch]$AfterWake)
$ErrorActionPreference='Stop'
Set-Location -LiteralPath $PSScriptRoot
$ConfigPath=Join-Path $PSScriptRoot 'poll-config.json'
$MacroPath=Join-Path $PSScriptRoot 'macro.json'
$LogPath=Join-Path $PSScriptRoot 'execution.log'
$ApprovalPath=Join-Path $PSScriptRoot 'schedule-approved.txt'
$ProofPath=Join-Path $PSScriptRoot 'dry-run-ok.txt'
$TestRecordPath=Join-Path $PSScriptRoot 'test-confirmed.json'
$RunLock=$null
$sha=[Security.Cryptography.SHA256]::Create()
try {
  $folderHash=[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($PSScriptRoot.ToLowerInvariant()))).Replace('-','').Substring(0,12)
} finally { $sha.Dispose() }
$TaskName="ClubKakaoPoll-v2-$folderHash"
function Log([string]$Message) {
  $line="{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),$Message
  Write-Host $line
  Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
}
function File-Hash([string]$path) {
  $stream=[IO.File]::OpenRead($path)
  $hasher=[Security.Cryptography.SHA256]::Create()
  try { return [BitConverter]::ToString($hasher.ComputeHash($stream)).Replace('-','') }
  finally { $hasher.Dispose(); $stream.Dispose() }
}
function Proof-Key {
  return ((File-Hash $MacroPath) + ':' + (File-Hash $ConfigPath) + ':' + (File-Hash $PSCommandPath))
}
function Read-Config {
  if (!(Test-Path -LiteralPath $ConfigPath)) { throw 'poll-config.json 파일이 없습니다. 웹앱에서 내보내고 이 폴더에 넣으세요.' }
  $c=Get-Content -Raw -LiteralPath $ConfigPath -Encoding UTF8 | ConvertFrom-Json
  if ([string]::IsNullOrWhiteSpace([string]$c.room) -or [string]::IsNullOrWhiteSpace([string]$c.title) -or @($c.options).Count -lt 2) { throw '단톡방 창 제목, 투표 제목, 선택지 2개 이상이 필요합니다.' }
  if ($c.room -isnot [string] -or $c.title -isnot [string] -or $c.options -isnot [array] -or $c.days -isnot [array]) { throw '설정 JSON 형식이 올바르지 않습니다.' }
  if (@($c.options | Where-Object { $_ -isnot [string] -or !([string]$_).Trim() }).Count -gt 0) { throw '빈 선택지는 허용되지 않습니다.' }
  if (@($c.options | ForEach-Object { ([string]$_).Trim().Normalize() } | Sort-Object -Unique).Count -ne @($c.options).Count) { throw '중복 선택지는 허용되지 않습니다.' }
  if ($c.time -notmatch '^([01]\d|2[0-3]):[0-5]\d$') { throw '시간 형식이 올바르지 않습니다.' }
  if (@($c.days).Count -lt 1 -or @($c.days | Where-Object { $_ -notin @('Monday','Tuesday','Wednesday','Thursday','Friday','Saturday','Sunday') }).Count -gt 0) { throw '실행 요일이 올바르지 않습니다.' }
  if (@($c.days | Sort-Object -Unique).Count -ne @($c.days).Count) { throw '중복 실행 요일입니다.' }
  if ($null -ne $c.timeZone -and $c.timeZone -cne 'Korea Standard Time') { throw '지원하지 않는 예약 시간대입니다.' }
  if ($null -ne $c.closeTime) {
    if ($c.closeTime -isnot [string] -or $c.closeTime -notmatch '^([01]\d|2[0-3]):([0-5]\d)$') { throw '마감 시간 형식이 올바르지 않습니다.' }
    $closeHour=[int]$Matches[1]; $closeMinute=[int]$Matches[2]
    if (($closeHour % 12) -notin 1..10 -or ($closeMinute % 5) -ne 0 -or $closeMinute -gt 45) { throw '마감 시간은 1~10시, 5분 단위(00~45분)만 지원합니다.' }
  }
  return $c
}
function Read-Macro($config) {
  if (!(Test-Path -LiteralPath $MacroPath)) { throw '먼저 02-calibrate.cmd로 보정하세요.' }
  $m=Get-Content -Raw -LiteralPath $MacroPath -Encoding UTF8 | ConvertFrom-Json
  if ($m.room -cne $config.room -or $m.optionCount -ne @($config.options).Count) { throw '보정 정보와 설정이 일치하지 않습니다.' }
  if ($m.version -eq 2) {
    if ($m.profile -cne 'KakaoTalk-26.11-three-options' -or @($config.options).Count -ne 3) { throw '현재 자동 UI 프로필과 설정이 일치하지 않습니다.' }
    return $m
  }
  if ($m.version -ne 1) { throw '지원하지 않는 보정 버전입니다.' }
  $ss=@($m.steps)
  if ($ss.Count -lt (3+@($config.options).Count) -or $ss[0].kind -ne 'click' -or $ss[0].window -cne $config.room -or $ss[-1].kind -ne 'submit') { throw '보정 순서가 올바르지 않습니다.' }
  if (@($ss | Where-Object kind -eq 'submit').Count -ne 1 -or @($ss | Where-Object kind -eq 'title').Count -ne 1) { throw '제목과 등록 버튼은 각각 한 번만 기록하세요.' }
  foreach ($step in $ss) {
    if ($step.kind -notin @('click','title','option','submit') -or $step.window -isnot [string]) { throw '잘못된 보정 동작입니다.' }
    if ($step.width -le 0 -or $step.height -le 0 -or $step.x -lt 0 -or $step.y -lt 0 -or $step.x -ge $step.width -or $step.y -ge $step.height) { throw '보정 좌표가 창 범위를 벗어납니다.' }
    if (@($step.sig).Count -ne 75 -or @($step.sig | Where-Object { $_ -isnot [int] -or $_ -lt 0 -or $_ -gt 255 }).Count -gt 0) { throw '보정 색상 데이터가 유효하지 않습니다.' }
    if ($step.kind -eq 'option' -and ($step.index -lt 0 -or $step.index -ge @($config.options).Count)) { throw '잘못된 선택지 번호입니다.' }
  }
  foreach ($n in 0..(@($config.options).Count-1)) {
    if (@($ss | Where-Object { $_.kind -eq 'option' -and $_.index -eq $n }).Count -ne 1) { throw '모든 선택지를 정확히 한 번씩 기록하세요.' }
  }
  return $m
}
function Has-Proof([string]$path) {
  return ((Test-Path -LiteralPath $path) -and ((Get-Content -LiteralPath $path -Raw).Trim() -ceq (Proof-Key)))
}
function Save-Proof([string]$path) {
  $temp="$path.tmp"
  (Proof-Key) | Set-Content -LiteralPath $temp -Encoding ASCII
  Move-Item -LiteralPath $temp -Destination $path -Force
}
function Clear-Proof([string]$path) {
  if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
}
function Resolve-PollTitle([string]$pattern,[datetime]$date) {
  if (!$pattern.Contains('{date}')) { return $pattern }
  $daysUntilThursday=(4-[int]$date.DayOfWeek+7)%7
  $meetingDate=$date.Date.AddDays($daysUntilThursday)
  return $pattern.Replace('{date}',$meetingDate.ToString('M/d',[Globalization.CultureInfo]::InvariantCulture))
}
function Next-RunDate($config,[datetime]$now=(Get-Date)) {
  $time=[TimeSpan]::Parse([string]$config.time)
  foreach ($offset in 0..7) {
    $candidate=$now.Date.AddDays($offset).Add($time)
    if ($candidate -ge $now -and $candidate.DayOfWeek.ToString() -in @($config.days)) { return $candidate }
  }
  throw '다음 예약 날짜를 계산할 수 없습니다.'
}
function Has-TestRecord($config) {
  if (!(Test-Path -LiteralPath $TestRecordPath)) { return $false }
  try {
    $record=Get-Content -LiteralPath $TestRecordPath -Raw -Encoding UTF8 | ConvertFrom-Json
    return ($record.confirmed -eq $true -and $record.room -is [string] -and ![string]::IsNullOrWhiteSpace($record.room) -and $record.room -cne $config.room -and $record.optionCount -eq @($config.options).Count -and $record.scriptHash -ceq (File-Hash $PSCommandPath))
  } catch { return $false }
}
function Show-Config($config) {
  Write-Host "채팅방: $($config.room)"
  if ($config.title.Contains('{date}')) {
    Write-Host "투표 제목 규칙: $($config.title)"
    $nextDate=Next-RunDate $config
    Write-Host "다음 예정 제목: $(Resolve-PollTitle $config.title $nextDate)"
  } else { Write-Host "투표 제목: $($config.title)" }
  for ($i=0; $i -lt @($config.options).Count; $i++) { Write-Host ("  {0}. {1}" -f ($i+1),$config.options[$i]) }
  Write-Host "요일: $($config.days -join ', ') / PC 현지 시간: $($config.time)"
  if ($config.closeTime) {
    $closeDate=(Next-RunDate $config).AddDays(2)
    Write-Host "마감: 등록 이틀 뒤 $($config.closeTime) (다음 예정 $($closeDate.ToString('yyyy-MM-dd')))"
  } else { Write-Host '마감: 카카오톡 기본값' }
}
try {
  # An OS file lock prevents two concurrent processes from operating on the desktop.
  if ($Mode -notin @('Validate','Status')) {
    try {
      $RunLock=[IO.File]::Open((Join-Path $PSScriptRoot 'automation.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    } catch { throw '다른 보정/예약/투표 실행이 진행 중입니다.' }
  }
  if ($Mode -eq 'Unschedule') {
    Clear-Proof $ApprovalPath
    foreach ($name in @($TaskName,"$TaskName-WakeTest")) {
      $task=Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
      if ($task) { Unregister-ScheduledTask -TaskName $name -Confirm:$false }
    }
    Write-Host '이 프로젝트의 예약을 해제했습니다.'
    exit
  }
  if ($Mode -eq 'Status') {
    $task=Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) { Write-Host "작업 스케줄러: $($task.State)" } else { Write-Host '등록된 예약 없음' }
    if (Test-Path -LiteralPath $ConfigPath) {
      $cfg=Read-Config
      Show-Config $cfg
      if (Test-Path -LiteralPath $MacroPath) {
        $null=Read-Macro $cfg
        Write-Host "보정 검증 통과 / 등록 전 테스트 기록: $(Has-Proof $ProofPath) / 예약 승인: $(Has-Proof $ApprovalPath) / 별도 테스트방 실제 등록 확인: $(Has-TestRecord $cfg)"
      } else { Write-Host '보정 없음' }
    } else { Write-Host 'poll-config.json 없음' }
    exit
  }
  $cfg=Read-Config
  if ($Mode -in @('Schedule','Run') -and $cfg.timeZone -eq 'Korea Standard Time' -and [TimeZoneInfo]::Local.Id -ne 'Korea Standard Time') { throw 'PC 시간대가 한국 표준시가 아니므로 예약을 중단합니다.' }
  $titleDate=if ($Mode -in @('Run','TestSubmit')) { Get-Date } else { Next-RunDate $cfg }
  $titleForRun=Resolve-PollTitle $cfg.title $titleDate
  if ($Mode -eq 'AutoPrepare') {
    if (@($cfg.options).Count -ne 3) { throw '현재 자동 보정은 선택지 3개를 지원합니다. 다른 개수는 수동 보정을 사용하세요.' }
    if (Test-Path -LiteralPath $MacroPath) {
      $existing=Get-Content -LiteralPath $MacroPath -Raw -Encoding UTF8 | ConvertFrom-Json
      if ($existing.version -eq 2 -and $existing.room -ceq $cfg.room -and $existing.optionCount -eq 3) {
        $null=Read-Macro $cfg
        Write-Host '이 채팅방의 자동 UI 프로필이 이미 준비되었습니다.'
        exit
      }
    }
    Clear-Proof $ProofPath
    Clear-Proof $ApprovalPath
    [pscustomobject]@{version=2;room=$cfg.room;optionCount=3;profile='KakaoTalk-26.11-three-options'} | ConvertTo-Json | Set-Content -LiteralPath $MacroPath -Encoding UTF8
    Write-Host '자동 UI 프로필 준비 완료. 등록 전 실행으로 화면을 검증하세요.'
    exit
  }
  if ($Mode -eq 'Validate') {
    $null=Read-Macro $cfg
    Show-Config $cfg
    Write-Host '설정 및 보정 파일 검증 통과 (카카오톡 실제 화면 테스트는 별도 필요)'
    exit
  }
  if ($Mode -eq 'Schedule') {
    $macro=Read-Macro $cfg
    if (!(Has-Proof $ProofPath)) { throw '현재 설정과 보정에 대한 등록 전 테스트가 필요합니다.' }
    if (!(Has-TestRecord $cfg)) { throw '다른 테스트 단톡방에서 동일한 선택지 수로 실제 등록까지 확인해야 합니다.' }
    Show-Config $cfg
    if ((Read-Host '등록 전 화면을 확인했고 위의 정확한 채팅방·내용·일정을 승인하는 경우 YES 입력') -cne 'YES') { throw '예약 취소' }
    if (!(Has-Proof $ProofPath)) { throw '테스트 이후 설정이 변경되었습니다.' }
    Clear-Proof $ApprovalPath
    $script=Join-Path $PSScriptRoot 'kakao-poll.ps1'
    $action=New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -STA -ExecutionPolicy Bypass -File "'+$script+'" -Mode Run') -WorkingDirectory $PSScriptRoot
    $trigger=New-ScheduledTaskTrigger -Weekly -DaysOfWeek @($cfg.days) -At ([DateTime]::ParseExact([string]$cfg.time,'HH:mm',[Globalization.CultureInfo]::InvariantCulture))
    $settings=New-ScheduledTaskSettingsSet -WakeToRun -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $principal=New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
    Save-Proof $ApprovalPath
    Log 'Windows 예약 작업 등록 완료'
    exit
  }
  if ($Mode -eq 'WakeTest') {
    $null=Read-Macro $cfg
    $script=Join-Path $PSScriptRoot 'kakao-poll.ps1'
    $at=(Get-Date).AddMinutes(2)
    $action=New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -STA -ExecutionPolicy Bypass -File "'+$script+'" -Mode DryRun -AfterWake') -WorkingDirectory $PSScriptRoot
    $settings=New-ScheduledTaskSettingsSet -WakeToRun -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $principal=New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName "$TaskName-WakeTest" -Action $action -Trigger (New-ScheduledTaskTrigger -Once -At $at) -Settings $settings -Principal $principal -Force | Out-Null
    Log "절전 해제 시험 예약: $($at.ToString('HH:mm:ss')) (등록 직전에서 중지)"
    Write-Host '지금 PC를 절전 모드로 바꾸세요. 투표는 등록되지 않습니다.'
    exit
  }
  Add-Type -AssemblyName System.Windows.Forms
  Add-Type -AssemblyName System.Drawing
  Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class Native {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left,Top,Right,Bottom; }
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll",CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h,StringBuilder s,int n);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h,out uint pid);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h,out RECT rect);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr h,int cmd);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x,int y);
  [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int key);
  [DllImport("user32.dll")] public static extern void mouse_event(uint f,uint dx,uint dy,uint data,UIntPtr extra);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);
  [DllImport("user32.dll")] public static extern void keybd_event(byte key,byte scan,uint flags,UIntPtr extra);
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X,Y; }
  [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT p);
  [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr hwnd,uint flags);
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hwnd,int attribute,out RECT rect,int size);
  [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr hwnd);
  [DllImport("user32.dll",CharSet=CharSet.Unicode,SetLastError=true)] private static extern IntPtr SendMessageTimeout(IntPtr h,uint message,UIntPtr wParam,string lParam,uint flags,uint milliseconds,out UIntPtr result);
  [DllImport("user32.dll",CharSet=CharSet.Unicode,SetLastError=true)] private static extern IntPtr SendMessageTimeout(IntPtr h,uint message,UIntPtr wParam,StringBuilder lParam,uint flags,uint milliseconds,out UIntPtr result);
  public static string ReadEdit(IntPtr hwnd) {
    StringBuilder value=new StringBuilder(4096);
    UIntPtr result;
    if (SendMessageTimeout(hwnd,0x000D,(UIntPtr)value.Capacity,value,2,1500,out result)==IntPtr.Zero) throw new InvalidOperationException("WM_GETTEXT failed");
    return value.ToString();
  }
  public static void WriteEdit(IntPtr hwnd,string value) {
    UIntPtr result;
    if (SendMessageTimeout(hwnd,0x000C,UIntPtr.Zero,value,2,1500,out result)==IntPtr.Zero) throw new InvalidOperationException("WM_SETTEXT failed");
  }
  private delegate bool EnumWindowsProc(IntPtr hwnd,IntPtr lParam);
  [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc callback,IntPtr lParam);
  [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hwnd);
  [DllImport("user32.dll")] private static extern bool EnumChildWindows(IntPtr parent,EnumWindowsProc callback,IntPtr lParam);
  [DllImport("user32.dll",CharSet=CharSet.Unicode)] private static extern int GetClassName(IntPtr hwnd,StringBuilder s,int n);
  [StructLayout(LayoutKind.Sequential)] private struct GUITHREADINFO { public int cbSize,flags; public IntPtr hwndActive,hwndFocus,hwndCapture,hwndMenuOwner,hwndMoveSize,hwndCaret; public RECT rcCaret; }
  [DllImport("user32.dll")] private static extern bool GetGUIThreadInfo(uint thread,ref GUITHREADINFO info);
  [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr hwnd);
  [DllImport("user32.dll",SetLastError=true)] private static extern IntPtr OpenInputDesktop(uint flags,bool inherit,uint access);
  [DllImport("user32.dll")] private static extern bool CloseDesktop(IntPtr desktop);
  [DllImport("user32.dll",CharSet=CharSet.Unicode,EntryPoint="GetUserObjectInformationW")] private static extern bool GetUserObjectInformation(IntPtr handle,int index,StringBuilder info,int length,out int needed);
  [DllImport("user32.dll")] private static extern bool AttachThreadInput(uint from,uint to,bool attach);
  [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
  [DllImport("user32.dll")] private static extern bool BringWindowToTop(IntPtr hwnd);
  [DllImport("user32.dll")] private static extern void SwitchToThisWindow(IntPtr hwnd,bool altTab);
  public static bool IsLocked() {
    // The input desktop is not readable, or is not "Default", while the lock or sign-in screen is shown.
    IntPtr desktop=OpenInputDesktop(0,false,1);
    if (desktop==IntPtr.Zero) return true;
    try {
      int needed; var name=new StringBuilder(256);
      if (!GetUserObjectInformation(desktop,2,name,name.Capacity*2,out needed)) return true;
      return !String.Equals(name.ToString(),"Default",StringComparison.OrdinalIgnoreCase);
    } finally { CloseDesktop(desktop); }
  }
  public static void ForceForeground(IntPtr hwnd) {
    uint pid; IntPtr current=GetForegroundWindow();
    uint self=GetCurrentThreadId();
    uint other=current==IntPtr.Zero ? 0 : GetWindowThreadProcessId(current,out pid);
    bool attached=other!=0 && other!=self && AttachThreadInput(self,other,true);
    try { BringWindowToTop(hwnd); SetForegroundWindow(hwnd); }
    finally { if (attached) AttachThreadInput(self,other,false); }
    if (GetForegroundWindow()!=hwnd) SwitchToThisWindow(hwnd,true);
  }
  [DllImport("user32.dll")] private static extern IntPtr SendMessage(IntPtr hwnd,uint message,IntPtr wParam,IntPtr lParam);
  public static void SelectAllText(IntPtr hwnd) { SendMessage(hwnd,0x00B1,IntPtr.Zero,new IntPtr(-1)); }
  public static string ClassOf(IntPtr hwnd) { var b=new StringBuilder(256); GetClassName(hwnd,b,b.Capacity); return b.ToString(); }
  public static IntPtr FocusOf(IntPtr hwnd) {
    uint pid; var info=new GUITHREADINFO(); info.cbSize=Marshal.SizeOf(typeof(GUITHREADINFO));
    return GetGUIThreadInfo(GetWindowThreadProcessId(hwnd,out pid),ref info) ? info.hwndFocus : IntPtr.Zero;
  }
  public static IntPtr[] VisibleEdits(IntPtr parent) {
    var matches=new System.Collections.Generic.List<IntPtr>();
    EnumChildWindows(parent,delegate(IntPtr hwnd,IntPtr state) {
      if (IsWindowVisible(hwnd) && ClassOf(hwnd).IndexOf("edit",StringComparison.OrdinalIgnoreCase)>=0) matches.Add(hwnd);
      return true;
    },IntPtr.Zero);
    return matches.ToArray();
  }
  public static IntPtr[] VisibleByTitle(string title) {
    var matches=new System.Collections.Generic.List<IntPtr>();
    EnumWindows(delegate(IntPtr hwnd,IntPtr state) {
      if (!IsWindowVisible(hwnd)) return true;
      var buffer=new StringBuilder(1024);
      GetWindowText(hwnd,buffer,buffer.Capacity);
      if (String.Equals(buffer.ToString(),title,StringComparison.Ordinal)) matches.Add(hwnd);
      return true;
    },IntPtr.Zero);
    return matches.ToArray();
  }
}
"@
  [void][Native]::SetProcessDPIAware()
  function Window-Info([IntPtr]$h) {
    if ($h -eq [IntPtr]::Zero) { throw '활성 창 없음' }
    $sb=New-Object Text.StringBuilder 1024
    [void][Native]::GetWindowText($h,$sb,$sb.Capacity)
    [uint32]$procId=0
    [void][Native]::GetWindowThreadProcessId($h,[ref]$procId)
    $p=Get-Process -Id $procId -ErrorAction Stop
    if ($p.ProcessName -notmatch '^KakaoTalk$') { throw '현재 활성 창이 PC 카카오톡이 아닙니다.' }
    $r=New-Object Native+RECT
    if (![Native]::GetWindowRect($h,[ref]$r)) { throw '창 위치 읽기 실패' }
    [pscustomobject]@{handle=$h; title=$sb.ToString(); left=$r.Left; top=$r.Top; width=$r.Right-$r.Left; height=$r.Bottom-$r.Top}
  }
  function Pixel-Signature([int]$x,[int]$y) {
    # Sample a compact area around the pointer. Cursor itself is not captured by CopyFromScreen.
    $bitmap=New-Object Drawing.Bitmap 19,19
    $g=[Drawing.Graphics]::FromImage($bitmap)
    try {
      $g.CopyFromScreen(($x-9),($y-9),0,0,$bitmap.Size)
      $result=@()
      foreach ($a in @(1,5,9,13,17)) { foreach($b in @(1,5,9,13,17)) {
        $c=$bitmap.GetPixel($a,$b); $result+=@([int]$c.R,[int]$c.G,[int]$c.B)
      }}
      return ,$result
    } finally { $g.Dispose(); $bitmap.Dispose() }
  }
  function Compare-Signature($recorded,$now) {
    if (@($recorded).Count -ne @($now).Count) { return $false }
    $diff=0
    for ($i=0; $i -lt @($now).Count; $i++) { $diff += [Math]::Abs([int]$recorded[$i]-[int]$now[$i]) }
    return (($diff / [Math]::Max(1,@($now).Count)) -le 24)
  }
  function Assert-ClickTarget($expected,[int]$x,[int]$y) {
    $foreground=Window-Info ([Native]::GetForegroundWindow())
    if ($foreground.handle -ne $expected.handle -or $foreground.title -cne $expected.title -or $foreground.left -ne $expected.left -or $foreground.top -ne $expected.top -or $foreground.width -ne $expected.width -or $foreground.height -ne $expected.height) { throw '입력 직전 활성 창이 변경되었습니다.' }
    $point=New-Object Native+POINT
    $point.X=$x; $point.Y=$y
    $under=[Native]::WindowFromPoint($point)
    if ($under -eq [IntPtr]::Zero -or [Native]::GetAncestor($under,2) -ne $foreground.handle) { throw '클릭 위치가 대상 카카오톡 창 위에 있지 않습니다.' }
  }
  function Click-At([int]$x,[int]$y,$expected) {
    [void][Native]::SetCursorPos($x,$y)
    Start-Sleep -Milliseconds 120
    Assert-ClickTarget $expected $x $y
    [Native]::mouse_event(2,0,0,0,[UIntPtr]::Zero)
    [Native]::mouse_event(4,0,0,0,[UIntPtr]::Zero)
    Start-Sleep -Milliseconds 650
  }
  function Paste-Text([string]$value) {
    # The Windows clipboard is temporarily used for Unicode text. Restore prior data where possible.
    $old=[Windows.Forms.Clipboard]::GetDataObject()
    try {
      [Windows.Forms.Clipboard]::SetText($value)
      [Windows.Forms.SendKeys]::SendWait('^v')
      Start-Sleep -Milliseconds 500
    } finally {
      if ($null -ne $old) {[Windows.Forms.Clipboard]::SetDataObject($old,$true)} else {[Windows.Forms.Clipboard]::Clear()}
    }
  }
  function Step-Value($step) {
    if ($step.kind -eq 'title') { return [string]$titleForRun }
    if ($step.kind -eq 'option') { return [string]$cfg.options[[int]$step.index] }
    return $null
  }
  function Capture-Step([string]$kind,[int]$index=-1) {
    Write-Host '카카오톡으로 전환하고 동작할 위치에 마우스를 올린 뒤 F8을 누르세요. Esc 취소.'
    $until=(Get-Date).AddMinutes(2)
    while ((Get-Date) -lt $until) {
      if (([Native]::GetAsyncKeyState(27) -band 0x8000) -ne 0) { throw '취소됨' }
      if (([Native]::GetAsyncKeyState(119) -band 0x8000) -ne 0) {
        Start-Sleep -Milliseconds 300
        $w=Window-Info ([Native]::GetForegroundWindow())
        $p=[Windows.Forms.Cursor]::Position
        if ($p.X -lt $w.left -or $p.X -ge ($w.left+$w.width) -or $p.Y -lt $w.top -or $p.Y -ge ($w.top+$w.height)) { throw '마우스가 해당 카카오톡 창 밖에 있습니다.' }
        return [pscustomobject]@{kind=$kind; index=$index; window=$w.title; width=$w.width; height=$w.height; x=$p.X-$w.left; y=$p.Y-$w.top; sig=(Pixel-Signature $p.X $p.Y)}
      }
      Start-Sleep -Milliseconds 55
    }
    throw 'F8 입력 시간 초과'
  }
  function Unique-Chat([string]$title) {
    $matches=@()
    foreach ($candidate in [Native]::VisibleByTitle($title)) {
      try {
        $info=Window-Info $candidate
        if ($info.title -ceq $title) { $matches+=@($info.handle) }
      } catch { continue }
    }
    if ($matches.Count -ne 1) { throw '정확한 제목의 카카오톡 채팅창을 하나만 열어 주세요.' }
    return $matches[0]
  }
  function Activate-Chat([string]$title) {
    $h=Unique-Chat $title
    $w=Window-Info $h
    if ($w.title -cne $title) { throw '대상 채팅창 제목 불일치' }
    [void][Native]::ShowWindowAsync($h,9)
    [void][Native]::SetForegroundWindow($h)
    Start-Sleep -Milliseconds 700
    $fg=Window-Info ([Native]::GetForegroundWindow())
    if ($fg.title -cne $title -or $fg.handle -ne $h) { throw '대상 채팅창을 활성화하지 못했습니다. 다른 앱 또는 잠금 화면인지 확인하세요.' }
  }
  function UI-Control([IntPtr]$handle,[string]$id) {
    $root=[Windows.Automation.AutomationElement]::FromHandle($handle)
    $condition=New-Object Windows.Automation.PropertyCondition ([Windows.Automation.AutomationElement]::AutomationIdProperty,$id)
    return $root.FindFirst([Windows.Automation.TreeScope]::Descendants,$condition)
  }
  function UI-Window([string]$title,[string]$id) {
    $matches=@()
    foreach($candidate in [Native]::VisibleByTitle($title)) {
      try {
        $info=Window-Info $candidate
        if ($info.title -ceq $title -and $null -ne (UI-Control $candidate $id)) { $matches+=@($info) }
      } catch { continue }
    }
    if ($matches.Count -gt 1) { throw '같은 제목에 같은 역할의 카카오톡 창이 여러 개 있습니다.' }
    if ($matches.Count -eq 1) { return $matches[0] }
  }
  function Wait-UIWindow([string]$title,[string]$id) {
    $until=(Get-Date).AddSeconds(5)
    do {
      $result=UI-Window $title $id
      if ($null -ne $result) { return $result }
      Start-Sleep -Milliseconds 150
    } while ((Get-Date) -lt $until)
    throw "예상 카카오톡 화면을 찾지 못했습니다 (ID $id)."
  }
  function Front-Name {
    [uint32]$frontProcess=0
    [void][Native]::GetWindowThreadProcessId([Native]::GetForegroundWindow(),[ref]$frontProcess)
    return [string](Get-Process -Id $frontProcess -ErrorAction SilentlyContinue).ProcessName
  }
  function Close-ShellPanel {
    # Start, search and notification panels stay open across sleep and block window switching. Esc goes only to them.
    foreach ($try in 1..3) {
      $name=Front-Name
      if ($name -notin @('SearchHost','SearchApp','StartMenuExperienceHost','ShellExperienceHost')) { return }
      if ($try -eq 1) { Log "열려 있는 Windows 패널 닫기 ($name)" }
      [Native]::keybd_event(27,0,0,[UIntPtr]::Zero)
      [Native]::keybd_event(27,0,2,[UIntPtr]::Zero)
      Start-Sleep -Milliseconds 700
    }
  }
  function Click-TitleBar($window) {
    # A real click on the empty title strip also dismisses panels and activates the window.
    $r=New-Object Native+RECT
    if (![Native]::GetWindowRect($window.handle,[ref]$r)) { return }
    $point=New-Object Native+POINT
    $point.X=$r.Left+120; $point.Y=$r.Top+10
    if ([Native]::GetAncestor([Native]::WindowFromPoint($point),2) -ne $window.handle) { return }
    [void][Native]::SetCursorPos($point.X,$point.Y)
    Start-Sleep -Milliseconds 120
    [Native]::mouse_event(2,0,0,0,[UIntPtr]::Zero)
    [Native]::mouse_event(4,0,0,0,[UIntPtr]::Zero)
    Start-Sleep -Milliseconds 500
  }
  function Activate-UIWindow($window) {
    if ([Native]::GetForegroundWindow() -ne $window.handle) { Close-ShellPanel }
    if ([Native]::GetForegroundWindow() -ne $window.handle) {
      [void][Native]::ShowWindowAsync($window.handle,9)
      [void][Native]::SetForegroundWindow($window.handle)
      Start-Sleep -Milliseconds 350
    }
    foreach ($try in 1..3) {
      if ([Native]::GetForegroundWindow() -eq $window.handle) { break }
      # A scheduled process may need a key event before Windows lets it change the active window.
      [Native]::keybd_event(18,0,0,[UIntPtr]::Zero)
      [Native]::ForceForeground($window.handle)
      [Native]::keybd_event(18,0,2,[UIntPtr]::Zero)
      Start-Sleep -Milliseconds 500
    }
    if ([Native]::GetForegroundWindow() -ne $window.handle -and ![Native]::IsLocked()) {
      # An elevated window such as Task Manager can block switching. Let the shell minimize it, then restore only this window.
      Log '앞을 막은 창을 내리고 다시 시도'
      (New-Object -ComObject Shell.Application).MinimizeAll()
      Start-Sleep -Milliseconds 900
      [void][Native]::ShowWindowAsync($window.handle,9)
      Start-Sleep -Milliseconds 400
      [Native]::ForceForeground($window.handle)
      Start-Sleep -Milliseconds 500
      if ([Native]::GetForegroundWindow() -ne $window.handle) { Close-ShellPanel; Click-TitleBar $window }
    }
    $front=[Native]::GetForegroundWindow()
    if ($front -ne $window.handle) {
      if ([Native]::IsLocked()) { throw 'Windows 화면이 잠겨 있습니다.' }
      throw "대상 카카오톡 창을 활성화하지 못했습니다 (앞에 있는 프로그램: $(Front-Name))."
    }
  }
  function Visible-Bounds($window,[int]$width,[int]$height) {
    $r=New-Object Native+RECT
    if ([Native]::DwmGetWindowAttribute($window.handle,9,[ref]$r,16) -ne 0) { throw '카카오톡의 실제 창 영역을 읽지 못했습니다.' }
    $w=$r.Right-$r.Left; $h=$r.Bottom-$r.Top
    if ([Math]::Abs($w-$width) -gt 3 -or [Math]::Abs($h-$height) -gt 3) { throw "자동 UI 프로필 창 크기 불일치: 실제 $($w)x$($h), 기준 $($width)x$($height). 수동 보정 필요." }
    return [pscustomobject]@{left=$r.Left;top=$r.Top;right=$r.Right;bottom=$r.Bottom}
  }
  function Read-Pixel([int]$x,[int]$y) {
    $bitmap=New-Object Drawing.Bitmap 1,1
    $graphics=[Drawing.Graphics]::FromImage($bitmap)
    try { $graphics.CopyFromScreen($x,$y,0,0,$bitmap.Size); return $bitmap.GetPixel(0,0) }
    finally { $graphics.Dispose(); $bitmap.Dispose() }
  }
  function Is-LightPixel([int]$x,[int]$y) {
    $c=Read-Pixel $x $y
    return ($c.R -ge 220 -and $c.G -ge 220 -and $c.B -ge 220)
  }
  function Popup-Click($window,[int]$x,[int]$y) {
    if ([Native]::GetForegroundWindow() -ne $window.handle) { throw '메뉴 클릭 직전 활성 창이 변경되었습니다.' }
    $point=New-Object Native+POINT
    $point.X=$x; $point.Y=$y
    $under=[Native]::WindowFromPoint($point)
    if ($under -eq [IntPtr]::Zero) { throw '카카오톡 메뉴 위치를 확인하지 못했습니다.' }
    [uint32]$actualProcess=0
    [uint32]$targetProcess=0
    [void][Native]::GetWindowThreadProcessId($under,[ref]$actualProcess)
    [void][Native]::GetWindowThreadProcessId($window.handle,[ref]$targetProcess)
    if ($actualProcess -ne $targetProcess) { throw '다른 프로그램이 메뉴를 가리고 있습니다.' }
    [void][Native]::SetCursorPos($x,$y)
    Start-Sleep -Milliseconds 100
    if ([Native]::GetForegroundWindow() -ne $window.handle) { throw '메뉴 입력 중 활성 창이 변경되었습니다.' }
    [Native]::mouse_event(2,0,0,0,[UIntPtr]::Zero)
    [Native]::mouse_event(4,0,0,0,[UIntPtr]::Zero)
    Start-Sleep -Milliseconds 450
  }
  function Edit-Handle($window,[string]$id) {
    $element=UI-Control $window.handle $id
    if ($null -eq $element -or !$element.Current.IsEnabled) { throw "투표 입력칸 $id 를 확인할 수 없습니다." }
    $handle=[IntPtr]$element.Current.NativeWindowHandle
    if ($handle -eq [IntPtr]::Zero -or [Native]::GetDlgCtrlID($handle) -ne [int]$id -or [Native]::GetAncestor($handle,2) -ne $window.handle) {
      throw "투표 입력칸 $id 의 네이티브 컨트롤 검증에 실패했습니다."
    }
    return $handle
  }
  function Assert-AutoFields($window) {
    if ([Native]::GetForegroundWindow() -ne $window.handle) { throw '투표 작성창이 활성 상태가 아닙니다.' }
    $expected=@($titleForRun)+@($cfg.options)
    $ids=@('2000','1201','1202','1203')
    for($i=0;$i -lt $ids.Count;$i++) {
      if ([Native]::ReadEdit((Edit-Handle $window $ids[$i])) -cne [string]$expected[$i]) { throw "투표 입력 내용 검증 실패 (입력칸 $($ids[$i]))." }
    }
  }
  function Fill-AutoFields($window) {
    $ids=@('2000','1201','1202','1203')
    $expected=@($titleForRun)+@($cfg.options)
    foreach ($id in $ids) {
      if (![string]::IsNullOrEmpty([Native]::ReadEdit((Edit-Handle $window $id)))) { throw '입력칸에 기존 내용이 있어 중단합니다.' }
    }
    for($i=0;$i -lt $ids.Count;$i++) {
      if ([Native]::GetForegroundWindow() -ne $window.handle) { throw '투표 입력 중 활성 창이 변경되었습니다.' }
      [Native]::WriteEdit((Edit-Handle $window $ids[$i]),[string]$expected[$i])
    }
    Assert-AutoFields $window
    Log '제목과 3개 선택지 실제 입력값 일치 확인'
  }
  function Start-Kakao {
    # Starting the program again also brings a tray-hidden main window back.
    $running=Get-Process -Name KakaoTalk -ErrorAction SilentlyContinue | Select-Object -First 1
    $exe=if ($running) { $running.Path } else { @("$env:ProgramFiles\Kakao\KakaoTalk\KakaoTalk.exe","${env:ProgramFiles(x86)}\Kakao\KakaoTalk\KakaoTalk.exe") | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1 }
    if (!$exe) { throw '카카오톡 실행 파일을 찾지 못했습니다.' }
    if (!$running) { Log '카카오톡이 꺼져 있어 실행' }
    Start-Process -FilePath $exe -WorkingDirectory (Split-Path -Parent $exe)
  }
  function Wake-Desktop {
    # Keep the PC and display on while running, then let KakaoTalk reconnect.
    [void][Native]::SetThreadExecutionState([uint32]2147483651)
    [Native]::mouse_event(1,1,1,0,[UIntPtr]::Zero)
    if (!(Get-Process -Name KakaoTalk -ErrorAction SilentlyContinue)) { Start-Kakao }
    Log '화면 켜기 및 연결 대기 (40초)'
    Start-Sleep -Seconds 40
    if ([Native]::IsLocked()) { throw 'Windows 화면이 잠겨 있습니다. 로그인 옵션에서 다시 로그인 요구를 꺼 주세요.' }
    Log '화면 잠금 없음'
    Close-ShellPanel
  }
  function Wait-WinRt($operation,[type]$type) {
    $method=[WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.IsGenericMethodDefinition -and $_.GetGenericArguments().Count -eq 1 -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } | Select-Object -First 1
    $task=$method.MakeGenericMethod($type).Invoke($null,@($operation))
    if (!$task.Wait(10000)) { throw '화면 글자 읽기 시간 초과' }
    return $task.Result
  }
  function Get-OcrEngine {
    if ($null -eq $script:OcrEngine) {
      Add-Type -AssemblyName System.Runtime.WindowsRuntime
      $null=[Windows.Media.Ocr.OcrEngine,Windows.Foundation,ContentType=WindowsRuntime]
      $null=[Windows.Graphics.Imaging.BitmapDecoder,Windows.Foundation,ContentType=WindowsRuntime]
      $null=[Windows.Graphics.Imaging.SoftwareBitmap,Windows.Foundation,ContentType=WindowsRuntime]
      $null=[Windows.Globalization.Language,Windows.Foundation,ContentType=WindowsRuntime]
      $script:OcrEngine=[Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage(([Windows.Globalization.Language]::new('ko')))
      if ($null -eq $script:OcrEngine) { throw 'Windows 한국어 글자 인식 기능이 없어 화면을 확인할 수 없습니다.' }
    }
    return $script:OcrEngine
  }
  function Read-ScreenText([int]$x,[int]$y,[int]$width,[int]$height,[int]$scale) {
    $engine=Get-OcrEngine
    $source=New-Object Drawing.Bitmap $width,$height
    $large=New-Object Drawing.Bitmap ($width*$scale),($height*$scale)
    $g1=[Drawing.Graphics]::FromImage($source)
    $g2=[Drawing.Graphics]::FromImage($large)
    $memory=New-Object IO.MemoryStream
    try {
      $g1.CopyFromScreen($x,$y,0,0,$source.Size)
      $g2.InterpolationMode=[Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
      $g2.DrawImage($source,0,0,$large.Width,$large.Height)
      $large.Save($memory,[Drawing.Imaging.ImageFormat]::Bmp)
      $memory.Position=0
      $stream=[IO.WindowsRuntimeStreamExtensions]::AsRandomAccessStream($memory)
      $decoder=Wait-WinRt ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
      $software=Wait-WinRt ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
      $result=Wait-WinRt ($engine.RecognizeAsync($software)) ([Windows.Media.Ocr.OcrResult])
      return ([string]$result.Text -replace '\s','')
    } finally { $g1.Dispose(); $g2.Dispose(); $source.Dispose(); $large.Dispose(); $memory.Dispose() }
  }
  function Test-ScreenText([int]$x,[int]$y,[int]$width,[int]$height,[scriptblock]$match) {
    $script:LastText=''
    foreach ($scale in 3,4,2,5) {
      $script:LastText=Read-ScreenText $x $y $width $height $scale
      if (& $match $script:LastText) { return $true }
    }
    return $false
  }
  function Find-Popup($window,[int]$x,[int]$y) {
    # The popup must be a different KakaoTalk window directly under the point.
    $point=New-Object Native+POINT
    $point.X=$x; $point.Y=$y
    [uint32]$targetProcess=0
    [void][Native]::GetWindowThreadProcessId($window.handle,[ref]$targetProcess)
    $until=(Get-Date).AddSeconds(2)
    do {
      $under=[Native]::WindowFromPoint($point)
      if ($under -ne [IntPtr]::Zero) {
        $root=[Native]::GetAncestor($under,2)
        [uint32]$actualProcess=0
        [void][Native]::GetWindowThreadProcessId($root,[ref]$actualProcess)
        if ($root -ne $window.handle -and $actualProcess -eq $targetProcess) { return $root }
      }
      Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $until)
    throw '카카오톡 목록이 예상 위치에 열리지 않았습니다. 채팅창을 화면 위쪽으로 옮긴 뒤 다시 실행하세요.'
  }
  function Click-Popup($popup,[int]$x,[int]$y) {
    $point=New-Object Native+POINT
    $point.X=$x; $point.Y=$y
    [void][Native]::SetCursorPos($x,$y)
    Start-Sleep -Milliseconds 150
    if ([Native]::GetAncestor([Native]::WindowFromPoint($point),2) -ne $popup) { throw '선택할 항목이 목록 위에 있지 않습니다.' }
    [Native]::mouse_event(2,0,0,0,[UIntPtr]::Zero)
    [Native]::mouse_event(4,0,0,0,[UIntPtr]::Zero)
    Start-Sleep -Milliseconds 450
  }
  function Test-DateText([string]$text,[datetime]$date) {
    return (($text -replace '[Oo]','0') -match "$($date.Year)\D{1,2}0?$($date.Month)\D{1,2}0?$($date.Day)(?!\d)")
  }
  function Test-TimeText([string]$text,[datetime]$time) {
    $own,$other=if ($time.Hour -ge 12) { '[후훅추휴호]','[전진천젼]' } else { '[전진천젼]','[후훅추휴호]' }
    return ($text -match $own -and $text -notmatch $other -and ($text -replace '[Oo]','0') -match "(?<!\d)0?$($time.Hour % 12)\D{0,2}$($time.ToString('mm'))(?!\d)")
  }
  function Assert-Deadline($window) {
    if (!$cfg.closeTime) { return }
    if ([Native]::GetForegroundWindow() -ne $window.handle) { throw '투표 작성창이 활성 상태가 아닙니다.' }
    $area=Visible-Bounds $window 370 600
    $check=Read-Pixel ($area.left+48) ($area.top+398)
    if ($check.R -lt 200 -or $check.G -lt 160 -or $check.B -gt 110) { throw '종료시간 설정이 켜져 있지 않습니다.' }
    $time=[DateTime]::ParseExact([string]$cfg.closeTime,'HH:mm',[Globalization.CultureInfo]::InvariantCulture)
    $closeDate=(Get-Date).AddDays(2)
    if (!(Test-ScreenText ($area.left+39) ($area.top+427) 186 28 { param($t) Test-DateText $t $closeDate })) { throw "마감 날짜 확인 실패 (읽은 값: $($script:LastText))" }
    if (!(Test-ScreenText ($area.left+235) ($area.top+427) 96 28 { param($t) Test-TimeText $t $time })) { throw "마감 시각 확인 실패 (읽은 값: $($script:LastText))" }
  }
  function Set-Deadline($window) {
    if (!$cfg.closeTime) { return }
    Activate-UIWindow $window
    $area=Visible-Bounds $window 370 600
    $x=$area.left+185; $y=$area.top+300
    [void][Native]::SetCursorPos($x,$y)
    Start-Sleep -Milliseconds 150
    foreach ($i in 1..15) {
      Assert-ClickTarget $window $x $y
      [Native]::mouse_event(0x0800,0,0,[uint32]4294967176,[UIntPtr]::Zero)
      Start-Sleep -Milliseconds 40
    }
    Start-Sleep -Milliseconds 500
    $check=Read-Pixel ($area.left+48) ($area.top+398)
    if ($check.R -lt 200 -or $check.G -lt 160 -or $check.B -gt 110) { throw '종료시간 설정을 화면에서 찾지 못했습니다.' }
    $time=[DateTime]::ParseExact([string]$cfg.closeTime,'HH:mm',[Globalization.CultureInfo]::InvariantCulture)
    $picks=@(
      @{open=255;item=270;index=[int]($time.Hour -ge 12)},
      @{open=285;item=293;index=($time.Hour % 12)-1},
      @{open=304;item=313;index=[int]($time.Minute/5)}
    )
    foreach ($pick in $picks) {
      Activate-UIWindow $window
      Click-At ($area.left+$pick.open) ($area.top+440) $window
      $popup=Find-Popup $window ($area.left+$pick.item) ($area.top+463)
      Click-Popup $popup ($area.left+$pick.item) ($area.top+463+24*$pick.index)
    }
    Activate-UIWindow $window
    [void][Native]::SetCursorPos($x,$y)
    Start-Sleep -Milliseconds 300
    Assert-Deadline $window
    Log "마감 확인: $((Get-Date).AddDays(2).ToString('yyyy-MM-dd')) $($cfg.closeTime)"
  }
  function Main-Window {
    $found=@()
    foreach ($candidate in [Native]::VisibleByTitle('카카오톡')) {
      try { $found+=@(Window-Info $candidate) } catch { continue }
    }
    if ($found.Count -gt 1) { throw '카카오톡 메인 창을 하나로 확인하지 못했습니다.' }
    if ($found.Count -eq 1) { return $found[0] }
  }
  function Search-Box($main) {
    # Returns the visible native search edit near the top of the main window, waiting briefly for it to appear.
    $until=(Get-Date).AddSeconds(2)
    do {
      $script:EditInfo=@()
      foreach ($handle in [Native]::VisibleEdits($main.handle)) {
        $r=New-Object Native+RECT
        if (![Native]::GetWindowRect($handle,[ref]$r)) { continue }
        $x=$r.Left-$main.left; $y=$r.Top-$main.top; $w=$r.Right-$r.Left; $h=$r.Bottom-$r.Top
        $script:EditInfo+=@("$([Native]::ClassOf($handle)):$x,$y,$w,$h")
        if ($w -gt 40 -and $h -gt 8 -and $x -ge 60 -and $y -ge 70 -and ($y+$h) -le 145) {
          return [pscustomobject]@{handle=$handle;x=[int](($r.Left+$r.Right)/2);y=[int](($r.Top+$r.Bottom)/2)}
        }
      }
      Start-Sleep -Milliseconds 200
    } while ((Get-Date) -lt $until)
  }
  function Open-Room([string]$room) {
    Log '채팅방 창이 없어 이름으로 검색'
    $fresh=!(Get-Process -Name KakaoTalk -ErrorAction SilentlyContinue)
    if ($null -eq (Main-Window)) { Start-Kakao }
    # After a fresh start the login screen is shown until auto login finishes, so allow a few spaced tries.
    $tries=if ($fresh -or $AfterWake -or $Mode -eq 'Run') { 6 } else { 2 }
    $main=$null; $edit=$null; $reason=''
    foreach ($try in 1..$tries) {
      $until=(Get-Date).AddSeconds(15)
      do { $main=Main-Window; if ($null -eq $main) { Start-Sleep -Milliseconds 500 } } while ($null -eq $main -and (Get-Date) -lt $until)
      if ($null -eq $main) { $reason='메인 창 없음'; continue }
      if (![Native]::IsWindowEnabled($main.handle)) { throw '카카오톡에 열린 안내창이 있습니다. 닫고 다시 실행하세요.' }
      try {
        Activate-UIWindow $main
        $main=Window-Info $main.handle
        # Chat tab first, so the search covers chat rooms and not friends.
        Click-At ($main.left+32) ($main.top+118) $main
        $edit=Search-Box $main
        if ($null -eq $edit) {
          Click-At ($main.left+$main.width-112) ($main.top+57) $main
          $edit=Search-Box $main
        }
        $reason="창 $($main.width)x$($main.height), 입력칸 [$($script:EditInfo -join ' / ')]"
      } catch { $reason=$_.Exception.Message; $edit=$null }
      if ($null -ne $edit) { break }
      if ($try -lt $tries) { Start-Sleep -Seconds 8 }
    }
    if ($null -eq $edit) { throw "카카오톡 채팅 검색칸을 찾지 못했습니다 ($reason)." }
    Click-At $edit.x $edit.y $main
    if ([Native]::GetForegroundWindow() -ne $main.handle -or [Native]::FocusOf($main.handle) -ne $edit.handle) { throw '검색칸에 입력할 수 없습니다.' }
    # Clear a leftover search first; the same text again does not start a new search.
    if ([Native]::ReadEdit($edit.handle)) { [Native]::WriteEdit($edit.handle,''); Start-Sleep -Milliseconds 700 }
    # Select through a window message: Ctrl+A is KakaoTalk's add-friend shortcut.
    [Native]::SelectAllText($edit.handle)
    Start-Sleep -Milliseconds 150
    if (![Native]::IsWindowEnabled($main.handle) -or [Native]::FocusOf($main.handle) -ne $edit.handle) { throw '검색칸에 입력할 수 없습니다.' }
    Paste-Text $room
    $typed=[Native]::ReadEdit($edit.handle)
    if ($typed -cne $room) { throw "검색칸에 입력한 이름이 다릅니다 (글자 수 $($typed.Length))." }
    Log '검색칸에 방 이름 입력'
    Start-Sleep -Milliseconds 1500
    if ([Native]::GetForegroundWindow() -ne $main.handle -or [Native]::FocusOf($main.handle) -ne $edit.handle) { throw '검색 중 활성 창이 변경되었습니다.' }
    [Windows.Forms.SendKeys]::SendWait('{ENTER}')
    foreach ($step in 1..2) {
      $until=(Get-Date).AddSeconds(4)
      do {
        Start-Sleep -Milliseconds 250
        $chat=UI-Window $room '1006'
        if ($null -ne $chat) { Log '채팅방 이름 일치 확인'; return $chat }
      } while ((Get-Date) -lt $until)
      if ($step -eq 1) {
        # Enter does nothing when no result is highlighted. Open the first result; its window title is still checked.
        Log '첫 번째 검색 결과 더블클릭'
        Activate-UIWindow $main
        $x=$main.left+220; $y=$main.top+168
        [void][Native]::SetCursorPos($x,$y)
        Start-Sleep -Milliseconds 200
        Assert-ClickTarget $main $x $y
        foreach ($click in 1..2) {
          [Native]::mouse_event(2,0,0,0,[UIntPtr]::Zero)
          [Native]::mouse_event(4,0,0,0,[UIntPtr]::Zero)
          Start-Sleep -Milliseconds 80
        }
      }
    }
    throw '정한 이름과 정확히 같은 채팅방이 열리지 않았습니다. 단톡방 이름을 확인하세요.'
  }
  function Prepare-AutoPoll {
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    $chat=UI-Window $cfg.room '1006'
    if ($null -eq $chat) { $chat=Open-Room $cfg.room }
    Log '대상 일반 대화창 확인'
    $proc=Get-Process -Name KakaoTalk -ErrorAction Stop | Select-Object -First 1
    if ($proc.MainModule.FileVersionInfo.FileVersion -ne '26.11.0.5380') { throw '카카오톡 버전이 자동 UI 프로필 검증 대상과 다릅니다.' }
    $board=UI-Window $cfg.room '102'
    $draft=UI-Window $cfg.room '2000'
    if ($null -ne $draft) {
      Activate-UIWindow $draft
      if ($Mode -eq 'TestSubmit') { Assert-AutoFields $draft }
      elseif ($Mode -eq 'DryRun') { Fill-AutoFields $draft }
      else { throw '대상 채팅방에 이미 투표 작성창이 열려 있습니다.' }
      $board=$draft
    } else {
      if ($null -eq $board) {
        Activate-UIWindow $chat
        $area=Visible-Bounds $chat 380 640
        Click-At ($area.right-21) ($area.top+58) $chat
        # The menu opens to the left or right depending on the chat window position.
        $menu=Find-Popup $chat ($area.right-21) ($area.top+100)
        $r=New-Object Native+RECT
        if (![Native]::GetWindowRect($menu,[ref]$r)) { throw '메뉴 위치 읽기 실패' }
        # Only this menu item ends in these two letters; the first ones are often misread.
        if (!(Test-ScreenText $r.Left ($area.top+188) ($r.Right-$r.Left) 25 { param($t) $t.Contains('시판') })) { throw "톡게시판 메뉴를 찾지 못했습니다 (읽은 값: $($script:LastText))" }
        Click-Popup $menu ([int](($r.Left+$r.Right)/2)) ($area.top+200)
        $board=Wait-UIWindow $cfg.room '102'
        Log '톡게시판 화면 확인'
      }
      Activate-UIWindow $board
      $area=Visible-Bounds $board 370 600
      # Poll tab and its pencil button work whether the list is empty or already has polls.
      Click-At ($area.left+127) ($area.top+90) $board
      $board=Wait-UIWindow $cfg.room '102'
      Click-At ($area.right-68) ($area.top+48) $board
      $draft=Wait-UIWindow $cfg.room '2000'
      Log '내장 투표 작성창 확인'
      Activate-UIWindow $draft
      $board=$draft
      Fill-AutoFields $board
    }
    Set-Deadline $board
    $area=Visible-Bounds $board 370 600
    $x=$area.left+227; $y=$area.bottom-40
    $button=Read-Pixel ($x-27) ($y-10)
    if ($button.R -lt 200 -or $button.G -lt 160 -or $button.B -gt 110) { throw '등록 버튼의 예상 색상이 확인되지 않았습니다.' }
    Assert-ClickTarget $board $x $y
    return [pscustomobject]@{window=$board;x=$x;y=$y}
  }
  if ($Mode -eq 'Calibrate') {
    Clear-Proof $ApprovalPath
    Clear-Proof $ProofPath
    Write-Host '먼저 별도 테스트 채팅방에서 보정하고 실제 운영방도 별도로 재보정하세요. 마지막 등록 버튼은 클릭하지 않습니다.'
    Write-Host "첫 동작은 정확히 '$($cfg.room)' 채팅창에서 메뉴를 여는 클릭(C)이어야 합니다."
    $steps=@()
    while ($true) {
      Write-Host 'C=클릭 | T=제목 붙여넣기 | 숫자=선택지 붙여넣기 | F=등록 버튼 기록 후 종료 | Q=취소'
      $choice=(Read-Host '동작').Trim().ToUpperInvariant()
      if ($choice -eq 'Q') { throw '보정 취소' }
      $kind=''; $i=-1
      if ($choice -eq 'C') {$kind='click'} elseif ($choice -eq 'T') {$kind='title'} elseif ($choice -eq 'F') {$kind='submit'} elseif ($choice -match '^\d+$') {
        $i=[int]$choice-1
        if ($i -lt 0 -or $i -ge @($cfg.options).Count) { Write-Host '선택지 번호 오류'; continue }
        $kind='option'
      } else { continue }
      if ($steps.Count -eq 0 -and $kind -ne 'click') { Write-Host '처음에는 채팅창 메뉴 클릭을 기록하세요.'; continue }
      $s=Capture-Step $kind $i
      if ($steps.Count -eq 0 -and ($s.window -cne [string]$cfg.room -or (Unique-Chat $cfg.room) -ne [Native]::GetForegroundWindow())) { throw '첫 채팅창을 정확히 식별하지 못했습니다.' }
      if ($kind -in @('title','option') -and @($steps | Where-Object { $_.kind -eq $kind -and $_.index -eq $i }).Count -gt 0) { throw '같은 입력칸이 두 번 기록되었습니다. 다시 보정하세요.' }
      if ($kind -eq 'submit') {
        if (!($steps | Where-Object kind -eq 'title')) { throw '제목 기록이 필요합니다.' }
        foreach($n in 0..(@($cfg.options).Count-1)) {if (!($steps | Where-Object {$_.kind -eq 'option' -and $_.index -eq $n})) { throw "선택지 $($n+1) 기록이 필요합니다." }}
        $steps+=@($s)
        [pscustomobject]@{version=1;room=$cfg.room;optionCount=@($cfg.options).Count;steps=$steps} | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $MacroPath -Encoding UTF8
        $null=Read-Macro $cfg
        Write-Host '등록 버튼은 누르지 않았습니다. 작성창을 직접 닫고 처음 상태로 되돌려 주세요.'
        exit
      }
      $w=Window-Info ([Native]::GetForegroundWindow())
      if ($w.title -cne $s.window -or $w.width -ne $s.width -or $w.height -ne $s.height -or !(Compare-Signature $s.sig (Pixel-Signature ($w.left+[int]$s.x) ($w.top+[int]$s.y)))) { throw '보정 클릭 직전 화면이 달라졌습니다.' }
      Click-At ($w.left+[int]$s.x) ($w.top+[int]$s.y) $w
      $v=Step-Value $s
      if ($null -ne $v) { if (([Native]::GetForegroundWindow()) -ne $w.handle) { throw '붙여넣기 직전 활성 창이 변경되었습니다.' }; Paste-Text $v }
      $steps+=@($s)
      Write-Host "기록됨: $kind"
      # Return focus to console so the operator can choose the next step.
      $consoleHost=Get-Process -Id $PID
      if ($consoleHost.MainWindowHandle -ne 0) { [void][Native]::SetForegroundWindow($consoleHost.MainWindowHandle) }
      Write-Host '명령창으로 돌아와 다음 동작을 입력하세요.'
    }
  }
  $macro=Read-Macro $cfg
  $expectedProof=Proof-Key
  if ($Mode -eq 'DryRun') { Clear-Proof $ProofPath }
  $date=Get-Date -Format 'yyyy-MM-dd'
  $attempt=Join-Path $PSScriptRoot "attempt-$date.lock"
  if ($Mode -eq 'TestSubmit') { $attempt=Join-Path $PSScriptRoot "test-attempt-$date.lock" }
  if ($Mode -in @('Run','TestSubmit') -and (Test-Path -LiteralPath $attempt)) { throw '오늘 이미 등록을 시도했습니다. 단톡방에서 직접 확인하세요.' }
  if ($Mode -eq 'Run') {
    if (!(Has-Proof $ProofPath)) { throw '현재 보정에 대한 테스트 기록이 없습니다.' }
    if (!(Has-Proof $ApprovalPath)) { throw '이 설정과 보정에 대한 예약 승인이 없습니다.' }
    if (!(Has-TestRecord $cfg)) { throw '별도 시험 채팅방 실제 등록 확인이 필요합니다.' }
    if ((Get-Date).DayOfWeek.ToString() -notin @($cfg.days)) { throw '현재 요일은 예약 대상이 아닙니다.' }
    $scheduled=[DateTime]::Today.Add([TimeSpan]::Parse([string]$cfg.time))
    if ([Math]::Abs(((Get-Date)-$scheduled).TotalMinutes) -gt 5) { throw '예약 시간과 5분 이상 차이가 나므로 중단합니다.' }
  }
  if ($Mode -eq 'TestSubmit') {
    if (!(Has-Proof $ProofPath)) { throw '테스트 단톡방의 등록 전 테스트가 필요합니다.' }
    Show-Config $cfg
    Write-Host '아래 테스트는 선택한 테스트 채팅방에 실제 투표를 한 번 등록합니다.'
    if ((Read-Host '별도 테스트 채팅방임을 확인하고 실제 시험 등록을 허용하려면 TEST 입력') -cne 'TEST') { throw '시험 등록 취소' }
    if ((Proof-Key) -cne $expectedProof) { throw '시험 등록 승인 후 설정이 바뀌었습니다.' }
  }
  function Complete-Poll($w,[int]$x,[int]$y,[bool]$autoProfile) {
      if ($autoProfile) { Assert-AutoFields $w; Assert-Deadline $w }
      if ((Proof-Key) -cne $expectedProof) { throw '실행 중 설정 또는 보정이 변경되었습니다.' }
      if ($Mode -eq 'DryRun') {
        Save-Proof $ProofPath
        Log '테스트 성공: 등록 직전에서 중지 (실제 투표 없음)'
        Write-Host '카카오톡에서 작성 내용을 확인하고, 등록하지 않고 닫으세요.'
        exit
      }
      if ($Mode -eq 'Run' -and (!(Has-Proof $ApprovalPath) -or !(Has-TestRecord $cfg))) { throw '등록 직전 예약 승인 또는 별도 테스트 확인이 일치하지 않습니다.' }
      # Atomic lock before clicking: if anything fails after this, operator verifies manually.
      $stream=[IO.File]::Open($attempt,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
      $stream.Dispose()
      Log '투표 등록 시도 시작 (자동 재시도 금지)'
      Click-At $x $y $w
      Log '등록 버튼 클릭 완료. 실제 투표 생성 여부는 카카오톡에서 확인 필요.'
      if ($Mode -eq 'TestSubmit') {
        Write-Host '카카오톡 화면에서 테스트 투표가 정확히 1개 생성되었고 제목과 선택지가 일치하는지 확인하세요.'
        if ((Read-Host '실제 생성이 확인된 경우에만 CREATED 입력') -ceq 'CREATED') {
          [pscustomobject]@{confirmed=$true;room=$cfg.room;optionCount=@($cfg.options).Count;scriptHash=(File-Hash $PSCommandPath);confirmedAt=(Get-Date).ToString('o')} | ConvertTo-Json | Set-Content -LiteralPath $TestRecordPath -Encoding UTF8
          Log '운영자가 테스트 단톡방 투표 생성 성공을 확인했습니다.'
        } else { Log '시험 투표 생성 미확인. 자동 재시도하지 않습니다.' }
      }
      exit
  }
  if ($cfg.closeTime -and $macro.version -ne 2) { throw '마감 시간은 자동 UI 프로필에서만 지원합니다.' }
  if ($Mode -eq 'Run' -or $AfterWake) { Wake-Desktop }
  if ($macro.version -eq 2) {
    $prepared=Prepare-AutoPoll
    Complete-Poll $prepared.window $prepared.x $prepared.y $true
  }
  Activate-Chat ([string]$cfg.room)
  foreach ($s in $macro.steps) {
    $w=Window-Info ([Native]::GetForegroundWindow())
    if ($w.title -cne $s.window -or $w.width -ne $s.width -or $w.height -ne $s.height) { throw "창 검증 실패: $($s.kind)" }
    $x=$w.left+[int]$s.x; $y=$w.top+[int]$s.y
    [void][Native]::SetCursorPos($x,$y); Start-Sleep -Milliseconds 450
    if (!(Compare-Signature $s.sig (Pixel-Signature $x $y))) { throw "버튼 주변 화면이 보정과 다릅니다: $($s.kind). 재보정 또는 수동 확인 필요." }
    Assert-ClickTarget $w $x $y
    if ($s.kind -eq 'submit') { Complete-Poll $w $x $y $false }
    Click-At $x $y $w
    $v=Step-Value $s
    if ($null -ne $v) { if (([Native]::GetForegroundWindow()) -ne $w.handle) { throw '붙여넣기 직전 활성 창이 변경되었습니다.' }; Paste-Text $v }
  }
} catch {
  Log ("중단: "+$_.Exception.Message)
  exit 1
} finally {
  if ($null -ne $RunLock) { $RunLock.Dispose() }
}

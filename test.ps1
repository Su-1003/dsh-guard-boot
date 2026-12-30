# test.ps1 - regression suite for dsh-guard-boot.
#
# Every case builds an isolated sandbox under %TEMP%\dsh-guard-test-<stamp>\
#   <case>\crash\   crash-log directory fed to the watchdog
#   <case>\snap\    snapshot root (pre-boot-*, last-good, pre-rollback-*)
#   <case>\logs\    watchdog logs
# Nothing under ~\.dsh is touched.  All runs pass -NoNotice, so no dialogs.
#
# Usage:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File test.ps1
#   ... -File test.ps1 -Keep        keep the sandbox for inspection
#   ... -File test.ps1 -Filter g     run only cases whose name contains "g"
#
# Exit code: 0 = every case passed, 1 = at least one failed.

param(
    [string]$WorkRoot = '',
    [string]$Filter   = '',
    [switch]$Keep,
    # 受限环境（无桌面/会话隐藏启动）里假进程拿不到窗口句柄，
    # 依赖真窗口的断言会被标成 SKIP 而不是 FAIL。
    [switch]$AssumeNoWindow
)

$ErrorActionPreference = 'Stop'

$Here     = Split-Path -Parent $MyInvocation.MyCommand.Path
$Watchdog = Join-Path $Here 'watchdog.ps1'
$Restore  = Join-Path $Here 'restore.ps1'
$Preflight = Join-Path $Here 'preflight.ps1'
$Ps51     = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$RealProfile = Join-Path $env:USERPROFILE '.dsh\profiles\desktop'

if (-not (Test-Path -LiteralPath $Watchdog)) { throw "watchdog.ps1 not found next to test.ps1: $Watchdog" }
if (-not (Test-Path -LiteralPath $Ps51))     { throw "Windows PowerShell 5.1 not found: $Ps51" }
if (-not (Test-Path -LiteralPath $Restore))    { throw "restore.ps1 not found next to test.ps1: $Restore" }
if (-not (Test-Path -LiteralPath $RealProfile)) { throw "profile not found: $RealProfile" }
if (-not $WorkRoot) { $WorkRoot = Join-Path $env:TEMP ('dsh-guard-test-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
if (Test-Path -LiteralPath $WorkRoot) { Remove-Item -LiteralPath $WorkRoot -Recurse -Force }
New-Item -ItemType Directory -Path $WorkRoot -Force | Out-Null

$script:Passed = 0
$script:Failed = 0
$script:Failures = @()

function Assert([string]$name, [bool]$ok, [string]$detail) {
    if ($ok) {
        $script:Passed++
        Write-Host ('  PASS  ' + $name) -ForegroundColor Green
    } else {
        $script:Failed++
        $script:Failures += ($name + '  ' + $detail)
        Write-Host ('  FAIL  ' + $name + '   ' + $detail) -ForegroundColor Red
    }
}

function New-Case([string]$name) {
    $d = Join-Path $WorkRoot $name
    foreach ($sub in 'crash', 'snap', 'logs', 'profile') {
        New-Item -ItemType Directory -Path (Join-Path $d $sub) -Force | Out-Null
    }
    # 每个用例自带一份 profile 副本：回滚要往 profile 里写文件，
    # 用真实 profile 会污染 ~\.dsh（受限环境里也直接 Access denied）。
    foreach ($f in 'package.json', 'pnpm-lock.yaml', 'pnpm-workspace.yaml', 'cordis.yml', 'cordis.patch.yml', 'compatibility.json') {
        $src = Join-Path $RealProfile $f
        if (Test-Path -LiteralPath $src) {
            Copy-Item -LiteralPath $src -Destination (Join-Path $d ('profile\' + $f)) -Force
        }
    }
    return $d
}

function Write-CrashLog([string]$CrashDir, [string]$fileName, [int]$ageDays, [string[]]$lines) {
    $f = Join-Path $CrashDir $fileName
    Set-Content -LiteralPath $f -Value $lines -Encoding UTF8
    $stamp = (Get-Date).AddDays(-$ageDays)
    if ($ageDays -gt 0) { $stamp = $stamp.AddMinutes(-1) }   # 0 天 = 就是现在
    (Get-Item -LiteralPath $f).LastWriteTime = $stamp
    return $f
}

function New-CookieDb {
    param([string]$Path, [int]$AuthCookies, [int]$OtherCookies = 0)
    $js = @'
const { DatabaseSync } = require("node:sqlite");
const fs = require("node:fs");
const [p, a, o] = process.argv.slice(2);
try { fs.rmSync(p, { force: true }); } catch {}
const db = new DatabaseSync(p);
db.exec("create table cookies (name text, value text)");
const ins = db.prepare("insert into cookies(name,value) values (?,?)");
for (let i = 0; i < Number(a); i++) ins.run("dsh-auth-c" + i, "token-" + i);
for (let i = 0; i < Number(o); i++) ins.run("other-c" + i, "x");
db.close();
'@
    $tmp = Join-Path $env:TEMP ('dsh-cookie-mk-' + [guid]::NewGuid().ToString('N') + '.cjs')
    try {
        [System.IO.File]::WriteAllText($tmp, $js, (New-Object System.Text.UTF8Encoding($false)))
        $out = & node '--no-warnings' $tmp $Path $AuthCookies $OtherCookies 2>&1
        return @{ ok = ($LASTEXITCODE -eq 0); detail = (($out | Out-String).Trim()) }
    } catch {
        return @{ ok = $false; detail = $_.Exception.Message }
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Get-CookieSummary {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{ ok = $false; auth = -1; other = -1; detail = 'missing' } }
    $js = @'
const { DatabaseSync } = require("node:sqlite");
const db = new DatabaseSync(process.argv[2], { readOnly: true });
const a = db.prepare("select count(*) as c from cookies where name like 'dsh-auth-%'").get().c;
const o = db.prepare("select count(*) as c from cookies where name not like 'dsh-auth-%'").get().c;
console.log(a + "," + o);
db.close();
'@
    $tmp = Join-Path $env:TEMP ('dsh-cookie-rd-' + [guid]::NewGuid().ToString('N') + '.cjs')
    try {
        [System.IO.File]::WriteAllText($tmp, $js, (New-Object System.Text.UTF8Encoding($false)))
        $out = (& node '--no-warnings' $tmp $Path 2>$null) -join ''
        if ($LASTEXITCODE -eq 0 -and $out -match '^(\d+),(\d+)$') {
            return @{ ok = $true; auth = [int]$Matches[1]; other = [int]$Matches[2]; detail = $out }
        }
        return @{ ok = $false; auth = -1; other = -1; detail = $out }
    } catch {
        return @{ ok = $false; auth = -1; other = -1; detail = $_.Exception.Message }
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

function New-FreshProcess([string]$title) {
    return Start-Process -FilePath 'cmd.exe' -ArgumentList '/k', ('title ' + $title) -PassThru
}

function Stop-FreshProcess($proc) {
    if ($proc -and -not $proc.HasExited) { try { $proc.Kill() } catch {} }
}

# 这台机器/shell 能不能给假进程一个真窗口。拿不到时，所有「必须等到窗口
# 才认证 last-good」的断言都无法验证（不是脚本坏了），标 SKIP。
function Test-WindowCapability {
    $p = $null
    try {
        $p = New-FreshProcess 'win-probe'
        for ($i = 0; $i -lt 20; $i++) {
            Start-Sleep -Milliseconds 250
            $q = Get-Process -Id $p.Id -ErrorAction SilentlyContinue
            if (-not $q) { break }
            if ($q.MainWindowHandle -ne 0) { return $true }
        }
        return $false
    } catch {
        return $false
    } finally {
        Stop-FreshProcess $p
    }
}

$script:Skipped = 0
$script:WindowCapable = $false
if (-not $AssumeNoWindow) { $script:WindowCapable = Test-WindowCapability }

function AssertW([string]$name, [bool]$ok, [string]$detail) {
    if (-not $script:WindowCapable) {
        $script:Skipped++
        Write-Host ('  SKIP  ' + $name + '   no window in this environment') -ForegroundColor Yellow
        return
    }
    Assert $name $ok $detail
}

function Invoke-Watchdog {
    param(
        [string]$Dir,
        [hashtable]$Extra = @{},
        [string]$ProcessName = 'cmd',
        [string]$ProfileDir = '',
        [int]$StartupWatchSeconds = 10
    )
    if (-not $ProfileDir) { $ProfileDir = Join-Path $Dir 'profile' }
    $a = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Watchdog,
        '-ProfileName', 'desktop', '-ProfileDir', $ProfileDir,
        '-SnapshotRoot', (Join-Path $Dir 'snap'),
        '-CrashLogDir',  (Join-Path $Dir 'crash'),
        '-LogDir',       (Join-Path $Dir 'logs'),
        '-ProcessName',  $ProcessName,
        '-WaitSeconds', '1', '-StartupWatchSeconds', [string]$StartupWatchSeconds,
        '-KeepProcesses', '-NoRelaunch', '-NoNotice'
    )
    foreach ($k in $Extra.Keys) {
        $a += ('-' + $k)
        if ($Extra[$k] -ne $true) { $a += [string]$Extra[$k] }
    }
    # 用调用运算符而不是 Start-Process：-NoNewWindow 在受限环境会 Access is denied，
    # 且 -ArgumentList 拼接时不加引号，带空格的路径会被截断。
    & $Ps51 @a 2>$null | Out-Null
    return $LASTEXITCODE
}

function Start-WatchdogAsync {
    param(
        [string]$Dir,
        [hashtable]$Extra = @{},
        [string]$ProcessName = 'ping',
        [int]$StartupWatchSeconds = 10
    )
    $a = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Watchdog,
        '-ProfileName', 'desktop', '-ProfileDir', (Join-Path $Dir 'profile'),
        '-SnapshotRoot', (Join-Path $Dir 'snap'),
        '-CrashLogDir',  (Join-Path $Dir 'crash'),
        '-LogDir',       (Join-Path $Dir 'logs'),
        '-ProcessName',  $ProcessName,
        '-WaitSeconds', '1', '-StartupWatchSeconds', [string]$StartupWatchSeconds,
        '-KeepProcesses', '-NoRelaunch', '-NoNotice'
    )
    foreach ($k in $Extra.Keys) {
        $a += ('-' + $k)
        if ($Extra[$k] -ne $true) { $a += [string]$Extra[$k] }
    }
    $quoted = @()
    foreach ($x in $a) {
        if ($x -match '\s') { $quoted += ('"' + $x + '"') } else { $quoted += $x }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Ps51
    $psi.Arguments = ($quoted -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    return [System.Diagnostics.Process]::Start($psi)
}

function Invoke-Restore {
    param(
        [string]$Dir,
        [hashtable]$Extra = @{},
        [string]$ProcessName = 'testR-none'
    )
    $a = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Restore,
        '-ProfileDir',   (Join-Path $Dir 'profile'),
        '-SnapshotRoot', (Join-Path $Dir 'snap'),
        '-ProcessName',  $ProcessName,
        '-ConfigFile',   (Join-Path $Dir 'no-such-config.ini')
    )
    foreach ($k in $Extra.Keys) {
        $a += ('-' + $k)
        if ($Extra[$k] -ne $true) { $a += [string]$Extra[$k] }
    }
    $out = & $Ps51 @a 2>$null
    return @{ code = $LASTEXITCODE; out = (($out | Out-String).Trim()) }
}
function Invoke-Preflight {
    param(
        [string]$Dir,
        [int]$Cookies = 0,
        [hashtable]$Extra = @{},
        [switch]$RealSqlite,
        [int]$OtherCookies = 0,
        [switch]$WithPopup
    )
    $cookieDir = Join-Path $Dir 'net'
    if (-not (Test-Path -LiteralPath $cookieDir)) { New-Item -ItemType Directory -Path $cookieDir -Force | Out-Null }
    $db = Join-Path $cookieDir 'Cookies'
    if ($RealSqlite) {
        $mk = New-CookieDb -Path $db -AuthCookies $Cookies -OtherCookies $OtherCookies
        if (-not $mk.ok) { throw ('New-CookieDb failed: ' + $mk.detail) }
    } else {
        # 故意写成非 sqlite 的字节流：node:sqlite 打不开会自动退回字节扫描（method=byte-scan）
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('SQLite format 3')
        for ($i = 1; $i -le $Cookies; $i++) { [void]$sb.Append(' dsh-auth-c' + $i + ' ') }
        [System.IO.File]::WriteAllText($db, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
    }

    $a = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Preflight,
        '-CookieDir', $cookieDir,
        '-LogDir',    (Join-Path $Dir 'logs')
    )
    if (-not $WithPopup) { $a += '-NoPopup' }
    foreach ($k in $Extra.Keys) {
        $a += ('-' + $k)
        if ($Extra[$k] -ne $true) { $a += [string]$Extra[$k] }
    }
    $out = & $Ps51 @a 2>$null
    $logFile = Get-ChildItem -LiteralPath (Join-Path $Dir 'logs') -Filter 'preflight-*.log' -ErrorAction SilentlyContinue | Select-Object -First 1
    $logText = ''
    if ($logFile) { $logText = (Get-Content -LiteralPath $logFile.FullName -ErrorAction SilentlyContinue) -join "`n" }
    return @{ code = $LASTEXITCODE; log = $logText; stateFile = (Join-Path (Join-Path $Dir 'logs') 'preflight-state.json'); db = $db }
}
function Get-WatchdogLog([string]$Dir) {
    $f = Get-ChildItem -LiteralPath (Join-Path $Dir 'logs') -Filter 'watchdog-*.log' -ErrorAction SilentlyContinue |
         Sort-Object LastWriteTime | Select-Object -Last 1
    if (-not $f) { return '' }
    return (Get-Content -LiteralPath $f.FullName -ErrorAction SilentlyContinue) -join "`n"
}

function Count-Dirs([string]$Dir, [string]$Pattern) {
    return @(Get-ChildItem -LiteralPath $Dir -Directory -Filter $Pattern -ErrorAction SilentlyContinue).Count
}

$cases = [ordered]@{

    'a-healthy' = {
        $d = New-Case 'a-healthy'
        $proc = New-FreshProcess 'testA'
        Start-Sleep -Seconds 2
        $code = Invoke-Watchdog -Dir $d
        $log = Get-WatchdogLog $d
        Assert 'a exit 0' ($code -eq 0) ('exit=' + $code)
        AssertW 'a certified last-good' ($log -match 'OK: refreshed last-good') ''
        AssertW 'a last-good exists' (Test-Path -LiteralPath (Join-Path $d 'snap\last-good')) ''
        Stop-FreshProcess $proc
    }

    'b-no-window' = {
        $d = New-Case 'b-no-window'
        $proc = New-FreshProcess 'testB'
        Start-Sleep -Seconds 2
        $code = Invoke-Watchdog -Dir $d -Extra @{ SimulateNoWindow = $true }
        $log = Get-WatchdogLog $d
        Assert 'b exit 0' ($code -eq 0) ('exit=' + $code)
        Assert 'b skipped certifying' ($log -match 'SKIP: window never appeared') ''
        Assert 'b last-good absent' (-not (Test-Path -LiteralPath (Join-Path $d 'snap\last-good'))) ''
        Stop-FreshProcess $proc
    }

    'c-crash' = {
        $d = New-Case 'c-crash'
        $proc = New-FreshProcess 'testC'
        Start-Sleep -Seconds 2
        $code = Invoke-Watchdog -Dir $d -Extra @{ SimulateCrash = $true }
        $log = Get-WatchdogLog $d
        Assert 'c exit 1' ($code -eq 1) ('exit=' + $code)
        Assert 'c restored 6 files' ($log -match 'restored 6 config file') ''
        Assert 'c pre-rollback saved' ((Count-Dirs (Join-Path $d 'snap') 'pre-rollback-*') -ge 1) ''
        # B2：锁必须在重启之前释放，否则新实例的看门狗看到旧锁会直接 SKIP
        $iRel = $log.IndexOf('released lock before relaunch')
        $iEnd = $log.IndexOf('=== watchdog end (rolled back) ===')
        Assert 'c released lock before relaunch' (($iRel -ge 0) -and ($iEnd -gt $iRel)) ('rel=' + $iRel + ' end=' + $iEnd)
        Assert 'c wrote lock release' ($log -match 'released lock before relaunch') ''
        Stop-FreshProcess $proc
    }

    # DSH 0.4.0 起桌面认证不再用 dsh-auth-* cookie，旧「认证失败不回滚」特判已删除；
    # 即使日志里仍出现 Web authentication failed，也按普通失败回滚（退出码 1），不再有 exit 2。
    'd-authfail-legacy-text' = {
        $d = New-Case 'd-authfail-legacy-text'
        $proc = New-FreshProcess 'testD'
        Start-Sleep -Seconds 2
        $null = Write-CrashLog (Join-Path $d 'crash') ('crash-' + (Get-Date -Format 'yyyy-MM-ddTHH-mm-ss-fffZ') + '-host.log') 0 @('Error: desktop welcome: Web authentication failed')
        $code = Invoke-Watchdog -Dir $d
        $log = Get-WatchdogLog $d
        Assert 'd exit 1' ($code -eq 1) ('exit=' + $code)
        Assert 'd no AUTH-FAIL branch' ($log -notmatch 'AUTH-FAIL') ''
        Assert 'd restored 6 files' ($log -match 'restored 6 config file') ''
        Assert 'd pre-rollback saved' ((Count-Dirs (Join-Path $d 'snap') 'pre-rollback-*') -ge 1) ''
        Stop-FreshProcess $proc
    }

    'e-no-profile' = {
        $d = New-Case 'e-no-profile'
        $empty = Join-Path $WorkRoot 'e-empty-profile'
        New-Item -ItemType Directory -Path $empty -Force | Out-Null
        $proc = New-FreshProcess 'testE'
        Start-Sleep -Seconds 2
        $code = Invoke-Watchdog -Dir $d -ProfileDir $empty
        $log = Get-WatchdogLog $d
        Assert 'e exit 0 (fail-open)' ($code -eq 0) ('exit=' + $code)
        Assert 'e aborted' ($log -match 'ABORT') ''
        Stop-FreshProcess $proc
    }

    'f-prune' = {
        $d = New-Case 'f-prune'
        for ($i = 1; $i -le 8; $i++) {
            $p = Join-Path $d ('snap\pre-boot-2026010' + $i + '-000000')
            New-Item -ItemType Directory -Path $p -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $p 'package.json') -Value '{}' -Encoding UTF8
        }
        for ($i = 1; $i -le 12; $i++) {
            $p = Join-Path $d ('snap\pre-rollback-2026010' + $i + '-000000')
            New-Item -ItemType Directory -Path $p -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $p 'package.json') -Value '{}' -Encoding UTF8
        }        for ($i = 1; $i -le 12; $i++) {
            $p = Join-Path $d ('snap\pre-restore-2026010' + $i + '-000000')
            New-Item -ItemType Directory -Path $p -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $p 'package.json') -Value '{}' -Encoding UTF8
        }
        $proc = New-FreshProcess 'testF'
        Start-Sleep -Seconds 2
        $null = Invoke-Watchdog -Dir $d
        Assert 'f pre-boot pruned to 5'  ((Count-Dirs (Join-Path $d 'snap') 'pre-boot-*') -eq 5)  ('got ' + (Count-Dirs (Join-Path $d 'snap') 'pre-boot-*'))
        Assert 'f pre-rollback pruned to 10' ((Count-Dirs (Join-Path $d 'snap') 'pre-rollback-*') -eq 10) ('got ' + (Count-Dirs (Join-Path $d 'snap') 'pre-rollback-*'))
        Assert 'f pre-restore pruned to 10'  ((Count-Dirs (Join-Path $d 'snap') 'pre-restore-*')  -eq 10) ('got ' + (Count-Dirs (Join-Path $d 'snap') 'pre-restore-*'))
        Stop-FreshProcess $proc
    }

    'p1-preflight-quiet' = {
        $d = New-Case 'p1-preflight-quiet'
        $r = Invoke-Preflight -Dir $d -Cookies 3
        Assert 'p1 exit 0'           ($r.code -eq 0) ('code=' + $r.code)
        Assert 'p1 counts 3'         ($r.log -match 'auth-cookies=3') $r.log
        Assert 'p1 byte-scan used'   ($r.log -match 'byte-scan') $r.log
        Assert 'p1 no popup'         ($r.log -notmatch 'popup suppressed') $r.log
    }

    'p2-preflight-warn-first' = {
        $d = New-Case 'p2-preflight-warn-first'
        $r = Invoke-Preflight -Dir $d -Cookies 20
        Assert 'p2 warns once'       ($r.log -match 'popup suppressed') $r.log
        Assert 'p2 state written'    ($r.log -match 'warned and state updated \(20\)') $r.log
        Assert 'p2 state file'       (Test-Path -LiteralPath $r.stateFile) $r.stateFile
    }

    'p3-preflight-throttled' = {
        $d = New-Case 'p3-preflight-throttled'
        $null = Invoke-Preflight -Dir $d -Cookies 20
        $r = Invoke-Preflight -Dir $d -Cookies 20
        Assert 'p3 throttled'        ($r.log -match 'warn throttled') $r.log
        Assert 'p3 only one popup'   ((([regex]::Matches($r.log, 'popup suppressed')).Count) -eq 1) ('count=' + (([regex]::Matches($r.log, 'popup suppressed')).Count))
    }

    'p4-preflight-warn-grew' = {
        $d = New-Case 'p4-preflight-warn-grew'
        $null = Invoke-Preflight -Dir $d -Cookies 20
        $r = Invoke-Preflight -Dir $d -Cookies 30
        Assert 'p4 warns again'      ((([regex]::Matches($r.log, 'popup suppressed')).Count) -eq 2) ('count=' + (([regex]::Matches($r.log, 'popup suppressed')).Count))
    }

    'p5-preflight-clean-declined' = {
        $d = New-Case 'p5-preflight-clean-declined'
        $r = Invoke-Preflight -Dir $d -Cookies 40 -Extra @{ CleanCount = 30 }
        Assert 'p5 sees 40'          ($r.log -match 'auth-cookies=40') $r.log
        Assert 'p5 asks clean'       ($r.log -match 'popup suppressed') $r.log
        Assert 'p5 declined'         ($r.log -match 'user declined cleaning') $r.log
        Assert 'p5 db kept'          (Test-Path -LiteralPath $r.db) $r.db
        Assert 'p5 nothing deleted'  ($r.log -notmatch 'deleted whole cookie db') $r.log
    }
    'p6-preflight-clean-throttled' = {
        $d = New-Case 'p6-preflight-clean-throttled'
        $null = Invoke-Preflight -Dir $d -Cookies 40 -Extra @{ CleanCount = 30 }
        $r = Invoke-Preflight -Dir $d -Cookies 40 -Extra @{ CleanCount = 30 }
        Assert 'p6 throttled'        ($r.log -match 'clean prompt throttled') $r.log
        Assert 'p6 db kept'          (Test-Path -LiteralPath $r.db) $r.db
    }

    'q1-clean-request-balances' = {
        $d = New-Case 'q1-clean-request-balances'
        $logs = Join-Path $d 'logs'
        $req = Join-Path $logs 'clean-request.json'
        Set-Content -LiteralPath $req -Value '{}' -Encoding UTF8
        $t0 = Get-Date
        $r = Invoke-Preflight -Dir $d -Cookies 40 -RealSqlite -OtherCookies 2 -Extra @{ CleanCount = 30 } -WithPopup
        $elapsed = ((Get-Date) - $t0).TotalSeconds
        Assert 'q1 exit 0' ($r.code -eq 0) ('code=' + $r.code)
        Assert 'q1 log clean OK' ($r.log -match 'clean OK') $r.log
        Assert 'q1 request consumed' (-not (Test-Path -LiteralPath $req)) $r.log
        Assert 'q1 done file written' ((Get-ChildItem -LiteralPath $logs -Filter 'clean-done-*.json' -ErrorAction SilentlyContinue).Count -eq 1) $r.log
        $bak = Get-ChildItem -LiteralPath (Join-Path $d 'net') -Filter 'Cookies.bak-*' -ErrorAction SilentlyContinue | Select-Object -First 1
        Assert 'q1 backup exists' ($null -ne $bak) ''
        $sum = Get-CookieSummary -Path $r.db
        Assert 'q1 auth cookies removed' ($sum.ok -and $sum.auth -eq 0) $sum.detail
        Assert 'q1 non-auth cookies kept' ($sum.other -eq 2) $sum.detail
        if ($bak) {
            $bsum = Get-CookieSummary -Path $bak.FullName
            Assert 'q1 backup has 40 auth cookies' ($bsum.ok -and $bsum.auth -eq 40) $bsum.detail
        }
        Assert 'q1 automatic path did not block on popup' ($elapsed -lt 8) ('elapsed=' + $elapsed)
    }

    'q2-clean-request-fallback' = {
        $d = New-Case 'q2-clean-request-fallback'
        $logs = Join-Path $d 'logs'
        $req = Join-Path $logs 'clean-request.json'
        Set-Content -LiteralPath $req -Value '{}' -Encoding UTF8
        $t0 = Get-Date
        $r = Invoke-Preflight -Dir $d -Cookies 40 -WithPopup
        $elapsed = ((Get-Date) - $t0).TotalSeconds
        Assert 'q2 exit 0' ($r.code -eq 0) ('code=' + $r.code)
        Assert 'q2 logged whole-file rebuild' ($r.log -match '整个 Cookies 文件已重建') $r.log
        Assert 'q2 request consumed' (-not (Test-Path -LiteralPath $req)) $r.log
        Assert 'q2 cookies file removed' (-not (Test-Path -LiteralPath $r.db)) $r.db
        Assert 'q2 backup kept' ((Get-ChildItem -LiteralPath (Join-Path $d 'net') -Filter 'Cookies.bak-*' -ErrorAction SilentlyContinue).Count -eq 1) ''
        Assert 'q2 automatic fallback did not block on popup' ($elapsed -lt 8) ('elapsed=' + $elapsed)
    }

    'q3-manual-clean-sqlite' = {
        $d = New-Case 'q3-manual-clean-sqlite'
        $r = Invoke-Preflight -Dir $d -Cookies 35 -RealSqlite -OtherCookies 3 -Extra @{ Clean = $true; CleanCount = 30 }
        Assert 'q3 exit 0' ($r.code -eq 0) ('code=' + $r.code)
        Assert 'q3 log clean requested manually' ($r.log -match 'clean requested \(switch=True, file=False\)') $r.log
        Assert 'q3 log clean OK' ($r.log -match 'clean OK') $r.log
        $sum = Get-CookieSummary -Path $r.db
        Assert 'q3 auth cookies removed' ($sum.ok -and $sum.auth -eq 0) $sum.detail
        Assert 'q3 non-auth cookies kept' ($sum.other -eq 3) $sum.detail
    }

    'q4-clean-failure-keeps-request' = {
        $d = New-Case 'q4-clean-failure-keeps-request'
        $logs = Join-Path $d 'logs'
        $req = Join-Path $logs 'clean-request.json'
        Set-Content -LiteralPath $req -Value '{}' -Encoding UTF8
        $net = Join-Path $d 'net'
        New-Item -ItemType Directory -Path $net -Force | Out-Null
        $startSec = Get-Date
        $streams = @()
        try {
            # 提前锁住接下来 12 秒内所有可能的备份目标，逼备份失败
            for ($i = 0; $i -lt 12; $i++) {
                $ts = $startSec.AddSeconds($i).ToString('yyyyMMdd-HHmmss')
                $bp = Join-Path $net ('Cookies.bak-' + $ts)
                if (-not (Test-Path -LiteralPath $bp)) {
                    $fs = [System.IO.File]::Open($bp, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                    $streams += $fs
                }
            }
            $t0 = Get-Date
            $r = Invoke-Preflight -Dir $d -Cookies 35 -RealSqlite -Extra @{ CleanCount = 30 } -WithPopup
            $elapsed = ((Get-Date) - $t0).TotalSeconds
        } finally {
            foreach ($s in $streams) { try { $s.Close(); $s.Dispose() } catch {} }
            Get-ChildItem -LiteralPath $net -Filter 'Cookies.bak-*' -File -ErrorAction SilentlyContinue | ForEach-Object {
                Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
            }
        }
        Assert 'q4 exit 0' ($r.code -eq 0) ('code=' + $r.code)
        Assert 'q4 request kept' (Test-Path -LiteralPath $req) $r.log
        Assert 'q4 logged clean FAILED' ($r.log -match 'clean FAILED, request kept for next boot') $r.log
        Assert 'q4 automatic failure did not block on popup' ($elapsed -lt 8) ('elapsed=' + $elapsed)
        $sum = Get-CookieSummary -Path $r.db
        Assert 'q4 auth cookies untouched' ($sum.ok -and $sum.auth -eq 35) $sum.detail
    }

    'w1-late-crash-during-window-wait' = {
        $d = New-Case 'w1-late-crash-during-window-wait'
        $ping = Start-Process -FilePath 'ping.exe' -ArgumentList '127.0.0.1', '-n', '30' -WindowStyle Hidden -PassThru
        try {
            Start-Sleep -Milliseconds 500
            $p = Start-WatchdogAsync -Dir $d -ProcessName 'ping' -StartupWatchSeconds 4
            $log = ''
            $deadline = (Get-Date).AddSeconds(5)
            do {
                Start-Sleep -Milliseconds 150
                $log = Get-WatchdogLog $d
            } while ((Get-Date) -lt $deadline -and ($log -notmatch 'check: new-crash-logs=0'))
            Assert 'w1 initial check saw no crash' ($log -match 'check: new-crash-logs=0') $log
            $null = Write-CrashLog (Join-Path $d 'crash') 'crash-2026-12-16T21-50-00-000Z-web-boot.log' 0 @('Error: late boot failure')
            if (-not $p.WaitForExit(15000)) { try { $p.Kill() } catch {} }
            $code = $p.ExitCode
            $log = Get-WatchdogLog $d
            Assert 'w1 exit 1' ($code -eq 1) ('exit=' + $code + ' log=' + $log)
            Assert 'w1 detected crash during window wait' ($log -match 'appeared during startup wait') $log
            Assert 'w1 did not certify last-good' (-not (Test-Path -LiteralPath (Join-Path $d 'snap\last-good'))) ''
            Assert 'w1 did not log healthy end' ($log -notmatch '=== watchdog end \(healthy\) ===') $log
        } finally {
            Stop-FreshProcess $ping
        }
    }

    'w2-total-failure-cap' = {
        $d = New-Case 'w2-total-failure-cap'
        $state = '{"fingerprint":"some earlier different error","count":1,"total":1,"at":"2026-12-16T00:00:00"}'
        Set-Content -LiteralPath (Join-Path $d 'snap\fail-streak.json') -Value $state -Encoding UTF8
        $proc = New-FreshProcess 'testW2'
        Start-Sleep -Seconds 2
        $code = Invoke-Watchdog -Dir $d -Extra @{ SimulateCrash = $true }
        $log = Get-WatchdogLog $d
        Assert 'w2 exit 3' ($code -eq 3) ('exit=' + $code)
        Assert 'w2 stopped on changed fingerprint' ($log -match 'fingerprint changed') $log
        Assert 'w2 did not roll back again' ((Count-Dirs (Join-Path $d 'snap') 'pre-rollback-*') -eq 0) ''
        $st = Get-Content -LiteralPath (Join-Path $d 'snap\fail-streak.json') -Raw | ConvertFrom-Json
        Assert 'w2 persisted total=2' ([int]$st.total -eq 2) ('total=' + $st.total)
        Stop-FreshProcess $proc
    }

    'w3-incomplete-snapshot-keeps-last-good' = {
        $d = New-Case 'w3-incomplete-snapshot-keeps-last-good'
        $good = Join-Path $d 'snap\last-good'
        New-Item -ItemType Directory -Path $good -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $good 'package.json') -Value 'GOOD:old' -Encoding UTF8
        Remove-Item -LiteralPath (Join-Path $d 'profile\compatibility.json') -Force
        $proc = New-FreshProcess 'testW3'
        Start-Sleep -Seconds 2
        $code = Invoke-Watchdog -Dir $d
        $log = Get-WatchdogLog $d
        Assert 'w3 exit 0 (fail-open)' ($code -eq 0) ('exit=' + $code)
        Assert 'w3 aborted incomplete snapshot' ($log -match 'snapshot incomplete \(5/6 files') $log
        Assert 'w3 kept old last-good' ((Get-Content -LiteralPath (Join-Path $good 'package.json') -Raw) -match 'GOOD:old') ''
        Stop-FreshProcess $proc
    }

    'w4-rollback-removes-extra-managed-file' = {
        $d = New-Case 'w4-rollback-removes-extra-managed-file'
        $good = Join-Path $d 'snap\last-good'
        New-Item -ItemType Directory -Path $good -Force | Out-Null
        foreach ($f in 'package.json', 'pnpm-lock.yaml', 'pnpm-workspace.yaml', 'cordis.yml', 'cordis.patch.yml') {
            Set-Content -LiteralPath (Join-Path $good $f) -Value ('GOOD:' + $f) -Encoding UTF8
        }
        Set-Content -LiteralPath (Join-Path $d 'profile\keep-me.txt') -Value 'unmanaged' -Encoding UTF8
        $proc = New-FreshProcess 'testW4'
        Start-Sleep -Seconds 2
        $code = Invoke-Watchdog -Dir $d -Extra @{ SimulateCrash = $true }
        Assert 'w4 exit 1' ($code -eq 1) ('exit=' + $code)
        Assert 'w4 removed managed file missing from snapshot' (-not (Test-Path -LiteralPath (Join-Path $d 'profile\compatibility.json'))) ''
        Assert 'w4 restored managed files' ((Get-Content -LiteralPath (Join-Path $d 'profile\package.json') -Raw) -match 'GOOD:package.json') ''
        Assert 'w4 kept unmanaged file' (Test-Path -LiteralPath (Join-Path $d 'profile\keep-me.txt')) ''
        Stop-FreshProcess $proc
    }

    'w5-fingerprint-ignores-meta-lines' = {
        $d = New-Case 'w5-fingerprint-ignores-meta-lines'
        $proc = New-FreshProcess 'testW5'
        Start-Sleep -Seconds 2
        $null = Write-CrashLog (Join-Path $d 'crash') 'crash-2026-12-16T21-55-00-000Z-web-boot.log' 0 @(
            '--- error ---',
            'time: 2026-12-16T21:55:00Z',
            'source: main',
            'DesktopHostFatalError: boom at boot',
            'exit code: 1'
        )
        $code = Invoke-Watchdog -Dir $d
        $log = Get-WatchdogLog $d
        Assert 'w5 exit 1' ($code -eq 1) ('exit=' + $code)
        Assert 'w5 fingerprint is the Error line' ($log -match 'fingerprint: DesktopHostFatalError: boom at boot') $log
        Stop-FreshProcess $proc
    }
    'g-old-logs-healthy' = {
        $d = New-Case 'g-old-logs-healthy'
        for ($i = 1; $i -le 3; $i++) {
            $null = Write-CrashLog (Join-Path $d 'crash') ('crash-2026-10-20T10-0' + $i + '-00-000Z-web-boot.log') 2 @('old crash ' + $i)
        }
        $proc = New-FreshProcess 'testG'
        Start-Sleep -Seconds 2
        $code = Invoke-Watchdog -Dir $d
        $log = Get-WatchdogLog $d
        Assert 'g exit 0' ($code -eq 0) ('exit=' + $code)
        Assert 'g ignored old crash logs' ($log -match 'new-crash-logs=0') ''
        AssertW 'g certified last-good' (Test-Path -LiteralPath (Join-Path $d 'snap\last-good')) ''
        Stop-FreshProcess $proc
    }

    'h-old-plus-new' = {
        $d = New-Case 'h-old-plus-new'
        for ($i = 1; $i -le 3; $i++) {
            $null = Write-CrashLog (Join-Path $d 'crash') ('crash-2026-10-20T10-0' + $i + '-00-000Z-web-boot.log') 2 @('old crash ' + $i)
        }
        $proc = New-FreshProcess 'testH'
        Start-Sleep -Seconds 2
        $null = Write-CrashLog (Join-Path $d 'crash') 'crash-2026-10-26T00-50-00-000Z-web-boot.log' 0 @('Error: web boot: 1 entry did not activate')
        $code = Invoke-Watchdog -Dir $d
        $log = Get-WatchdogLog $d
        Assert 'h exit 1' ($code -eq 1) ('exit=' + $code)
        Assert 'h detected 1 new log' ($log -match 'new-crash-logs=1') ''
        Stop-FreshProcess $proc
    }

    'i-same-name-rewritten' = {
        $d = New-Case 'i-same-name-rewritten'
        $name = 'crash-2026-10-26T00-45-00-000Z-web-boot.log'
        $null = Write-CrashLog (Join-Path $d 'crash') $name 1 @('old crash')
        $proc = New-FreshProcess 'testI'
        Start-Sleep -Seconds 2
        $null = Write-CrashLog (Join-Path $d 'crash') $name 0 @('Error: web boot: 1 entry did not activate')
        $code = Invoke-Watchdog -Dir $d
        $log = Get-WatchdogLog $d
        Assert 'i exit 1' ($code -eq 1) ('exit=' + $code)
        Assert 'i caught the rewrite' ($log -match 'new-crash-logs=1') ''
        Assert 'i rolled back' ($log -match 'restored 6 config file') ''
        Stop-FreshProcess $proc
    }

    'l1-lock-held' = {
        $d = New-Case 'l1-lock-held'
        $holder = Start-Process -FilePath 'powershell.exe' `
            -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 30' -PassThru
        Start-Sleep -Seconds 2
        Set-Content -LiteralPath (Join-Path $d 'snap\watchdog.lock') -Value ('pid=' + $holder.Id) -Encoding ASCII
        $proc = New-FreshProcess 'testL1'
        Start-Sleep -Seconds 2
        $code = Invoke-Watchdog -Dir $d
        $log = Get-WatchdogLog $d
        Assert 'l1 exit 0' ($code -eq 0) ('exit=' + $code)
        Assert 'l1 saw the other watchdog' ($log -match 'another watchdog') ''
        Assert 'l1 did not snapshot' (-not (Test-Path -Path (Join-Path $d 'snap\pre-boot-*'))) ''
        Assert 'l1 left the foreign lock alone' ((Get-Content -LiteralPath (Join-Path $d 'snap\watchdog.lock') -Raw) -match ('pid=' + $holder.Id)) ''
        Stop-FreshProcess $proc
        Stop-FreshProcess $holder
    }

    'l2-lock-stale' = {
        $d = New-Case 'l2-lock-stale'
        Set-Content -LiteralPath (Join-Path $d 'snap\watchdog.lock') -Value 'pid=999999' -Encoding ASCII
        $proc = New-FreshProcess 'testL2'
        Start-Sleep -Seconds 2
        $code = Invoke-Watchdog -Dir $d
        $log = Get-WatchdogLog $d
        Assert 'l2 exit 0' ($code -eq 0) ('exit=' + $code)
        Assert 'l2 took over stale lock' ($log -match 'lock\s+:') ''
        Assert 'l2 released the lock' (-not (Test-Path -LiteralPath (Join-Path $d 'snap\watchdog.lock'))) ''
        Stop-FreshProcess $proc
    }

    'n1-hang-first' = {
        $d = New-Case 'n1-hang-first'
        # 先放一份「崩溃连续失败」计数，用来验证卡死不会把它清掉
        Set-Content -LiteralPath (Join-Path $d 'snap\fail-streak.json') -Value '{"fingerprint":"x","streak":1}' -Encoding UTF8
        $proc = New-FreshProcess 'testN1'
        Start-Sleep -Seconds 2
        $code = Invoke-Watchdog -Dir $d -Extra @{ SimulateNoWindow = $true }
        $log = Get-WatchdogLog $d
        Assert 'n1 exit 0' ($code -eq 0) ('exit=' + $code)
        Assert 'n1 counted the hang' ($log -match 'HANG: no window again \(streak 1\)') ''
        Assert 'n1 hang streak file written' (Test-Path -LiteralPath (Join-Path $d 'snap\hang-streak.json')) ''
        Assert 'n1 kept fail-streak' (Test-Path -LiteralPath (Join-Path $d 'snap\fail-streak.json')) ''
        Stop-FreshProcess $proc
    }

    'n2-hang-twice' = {
        $d = New-Case 'n2-hang-twice'
        Set-Content -LiteralPath (Join-Path $d 'snap\hang-streak.json') -Value '{"count":1,"at":"2026-10-26T00:00:00"}' -Encoding UTF8
        $proc = New-FreshProcess 'testN2'
        Start-Sleep -Seconds 2
        $code = Invoke-Watchdog -Dir $d -Extra @{ SimulateNoWindow = $true }
        $log = Get-WatchdogLog $d
        Assert 'n2 exit 0' ($code -eq 0) ('exit=' + $code)
        Assert 'n2 reached streak 2' ($log -match 'HANG: no window again \(streak 2\)') ''
        Assert 'n2 still did not certify' (-not (Test-Path -LiteralPath (Join-Path $d 'snap\last-good'))) ''
        Stop-FreshProcess $proc
    }

    'n3-hang-cleared-by-healthy' = {
        $d = New-Case 'n3-hang-cleared-by-healthy'
        Set-Content -LiteralPath (Join-Path $d 'snap\hang-streak.json') -Value '{"count":3,"at":"2026-10-26T00:00:00"}' -Encoding UTF8
        $proc = New-FreshProcess 'testN3'
        Start-Sleep -Seconds 2
        $code = Invoke-Watchdog -Dir $d
        $log = Get-WatchdogLog $d
        Assert 'n3 exit 0' ($code -eq 0) ('exit=' + $code)
        AssertW 'n3 certified' ($log -match 'OK: refreshed last-good') ''
        AssertW 'n3 cleared hang streak' (-not (Test-Path -LiteralPath (Join-Path $d 'snap\hang-streak.json'))) ''
        Stop-FreshProcess $proc
    }

    'r1-restore-ok' = {
        $d = New-Case 'r1-restore-ok'
        $good = Join-Path $d 'snap\last-good'
        New-Item -ItemType Directory -Path $good -Force | Out-Null
        foreach ($f in 'package.json', 'cordis.patch.yml', 'cordis.yml') {
            Set-Content -LiteralPath (Join-Path $good $f) -Value ('GOOD:' + $f) -Encoding UTF8
        }
        $r = Invoke-Restore -Dir $d -Extra @{ From = 'last-good' }
        Assert 'r1 exit 0' ($r.code -eq 0) ('exit=' + $r.code + ' out=' + $r.out)
        $pkg = Get-Content -LiteralPath (Join-Path $d 'profile\package.json') -Raw
        Assert 'r1 copied package.json' ($pkg -match 'GOOD:package.json') ''
        Assert 'r1 copied cordis.patch.yml' ((Get-Content -LiteralPath (Join-Path $d 'profile\cordis.patch.yml') -Raw) -match 'GOOD:cordis') ''
        # 快照里没有的文件必须原样保留
        Assert 'r1 kept file the snapshot lacks' (Test-Path -LiteralPath (Join-Path $d 'profile\pnpm-lock.yaml')) ''
        Assert 'r1 reported the missing file' ($r.out -match 'not in snapshot') ''
        Assert 'r1 saved pre-restore backup' ((Count-Dirs (Join-Path $d 'snap') 'pre-restore-*') -eq 1) ''
        Assert 'r1 backup has the real content' ((Get-Content -LiteralPath ((Get-ChildItem -LiteralPath (Join-Path $d 'snap') -Directory -Filter 'pre-restore-*' | Select-Object -First 1).FullName + '\package.json') -Raw) -notmatch 'GOOD:') ''
    }

    'r2-refuse-running' = {
        $d = New-Case 'r2-refuse-running'
        $good = Join-Path $d 'snap\last-good'
        New-Item -ItemType Directory -Path $good -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $good 'package.json') -Value 'GOOD:refused' -Encoding UTF8
        $before = (Get-Item -LiteralPath (Join-Path $d 'profile\package.json')).Length
        $proc = New-FreshProcess 'testR2'
        Start-Sleep -Seconds 2
        $r = Invoke-Restore -Dir $d -Extra @{ From = 'last-good' } -ProcessName 'cmd'
        Assert 'r2 exit 2' ($r.code -eq 2) ('exit=' + $r.code + ' out=' + $r.out)
        Assert 'r2 refused in words' ($r.out -match 'REFUSED') ''
        Assert 'r2 nothing changed' ((Get-Content -LiteralPath (Join-Path $d 'profile\package.json') -Raw) -notmatch 'GOOD:refused') ''
        Assert 'r2 no pre-restore backup' ((Count-Dirs (Join-Path $d 'snap') 'pre-restore-*') -eq 0) ''
        Stop-FreshProcess $proc
    }

    'r3-not-found' = {
        $d = New-Case 'r3-not-found'
        $r = Invoke-Restore -Dir $d -Extra @{ From = 'no-such-snapshot' }
        Assert 'r3 exit 3' ($r.code -eq 3) ('exit=' + $r.code)
        Assert 'r3 says not found' ($r.out -match 'snapshot not found') ''
    }

    'r4-list' = {
        $d = New-Case 'r4-list'
        $good = Join-Path $d 'snap\last-good'
        New-Item -ItemType Directory -Path $good -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $good 'package.json') -Value '{}' -Encoding UTF8
        $pre = Join-Path $d 'snap\pre-boot-20260101-000000'
        New-Item -ItemType Directory -Path $pre -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $pre 'package.json') -Value '{}' -Encoding UTF8
        $r = Invoke-Restore -Dir $d -Extra @{ List = $true }
        Assert 'r4 exit 0' ($r.code -eq 0) ('exit=' + $r.code)
        Assert 'r4 lists last-good' ($r.out -match 'last-good') ''
        Assert 'r4 lists pre-boot' ($r.out -match 'pre-boot-') ''
        Assert 'r4 marks rollback target' ($r.out -match 'rollback target') ''
    }

    'r5-prune' = {
        $d = New-Case 'r5-prune'
        $good = Join-Path $d 'snap\last-good'
        New-Item -ItemType Directory -Path $good -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $good 'package.json') -Value 'GOOD:prune' -Encoding UTF8
        $r = Invoke-Restore -Dir $d -Extra @{ From = 'last-good'; Prune = $true }
        Assert 'r5 exit 0' ($r.code -eq 0) ('exit=' + $r.code + ' out=' + $r.out)
        Assert 'r5 pruned managed files' ($r.out -match 'will delete \(managed names only\)') ''
        Assert 'r5 removed compatibility.json' (-not (Test-Path -LiteralPath (Join-Path $d 'profile\compatibility.json'))) ''
        # 非受管文件绝不能动
        Set-Content -LiteralPath (Join-Path $d 'profile\keep-me.txt') -Value 'x' -Encoding UTF8
        $null = Invoke-Restore -Dir $d -Extra @{ From = 'last-good'; Prune = $true }
        Assert 'r5 kept unmanaged file' (Test-Path -LiteralPath (Join-Path $d 'profile\keep-me.txt')) ''
    }

    'r6-refuse-watchdog-lock' = {
        $d = New-Case 'r6-refuse-watchdog-lock'
        $good = Join-Path $d 'snap\last-good'
        New-Item -ItemType Directory -Path $good -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $good 'package.json') -Value 'GOOD:locked' -Encoding UTF8
        # 拿测试进程自己的 pid 造一把「活锁」——它确实是活着的 powershell
        Set-Content -LiteralPath (Join-Path $d 'snap\watchdog.lock') -Value ('pid=' + $PID) -Encoding Ascii
        $r = Invoke-Restore -Dir $d -Extra @{ From = 'last-good' }
        Assert 'r6 exit 2'          ($r.code -eq 2) ('exit=' + $r.code + ' out=' + $r.out)
        Assert 'r6 names the lock'  ($r.out -match 'a watchdog is running') $r.out
        Assert 'r6 nothing changed' ((Get-Content -LiteralPath (Join-Path $d 'profile\package.json') -Raw) -notmatch 'GOOD:locked') ''
        $f = Invoke-Restore -Dir $d -Extra @{ From = 'last-good'; Force = $true }
        Assert 'r6 force overrides' ($f.code -eq 0) ('exit=' + $f.code + ' out=' + $f.out)
        Assert 'r6 force copied'    ((Get-Content -LiteralPath (Join-Path $d 'profile\package.json') -Raw) -match 'GOOD:locked') ''
    }
}

Write-Host ''
Write-Host ('dsh-guard-boot regression suite   sandbox: ' + $WorkRoot) -ForegroundColor Cyan
Write-Host ''

foreach ($name in $cases.Keys) {
    if ($Filter -and ($name -notlike ('*' + $Filter + '*'))) { continue }
    Write-Host ('case ' + $name) -ForegroundColor White
    & $cases[$name]
}

Write-Host ''
Write-Host ('passed: ' + $script:Passed + '   failed: ' + $script:Failed + '   skipped: ' + $script:Skipped) -ForegroundColor Cyan
if ($script:Skipped -gt 0) {
    Write-Host 'skipped assertions need a real window (run this suite from a normal desktop PowerShell to verify them)' -ForegroundColor Yellow
}
if ($script:Failed -gt 0) {
    Write-Host 'failures:' -ForegroundColor Red
    foreach ($f in $script:Failures) { Write-Host ('  - ' + $f) -ForegroundColor Red }
}

if ($Keep) {
    Write-Host ('sandbox kept: ' + $WorkRoot) -ForegroundColor Yellow
} else {
    Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failed -gt 0) { exit 1 }
exit 0

$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot) 'scripts/processes.ps1')

# All enumeration, termination and waiting in this test use in-memory fixtures.
$session = [Diagnostics.Process]::GetCurrentProcess().SessionId
$root = 'C:\Fixture\ShadowBot'
$versionDir = "$root\shadowbot-6.4.14"
$agentPath = "$versionDir\opencode.exe"
$support = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ShadowBot'

function New-ExitFixture([int]$Id, [string]$Path) {
    $item = [pscustomobject]@{
        Id = $Id; ProcessName = [IO.Path]::GetFileNameWithoutExtension($Path)
        Path = $Path; SessionId = $session; StartTime = [datetime]::UtcNow
        HasExited = $false; Calls = 0; Budget = 0
    }
    $item | Add-Member ScriptMethod Kill { $this.Calls++ }
    $item | Add-Member ScriptMethod WaitForExit {
        param($Milliseconds)
        $this.Budget = $Milliseconds
        $this.HasExited = $true
        return $true
    }
    $item
}

function Get-Process([string[]]$Name) {
    $script:scans++
    foreach ($item in $script:fixtures) {
        if ($item.HasExited) { continue }
        if (!$Name -or $item.ProcessName -like $Name[0] -or $item.ProcessName -eq $Name[1]) { $item }
    }
}

$script:fixtures = @(
    New-ExitFixture 1 "$root\ShadowBot.exe"
    New-ExitFixture 2 "$versionDir\ShadowBot.Shell.exe"
    New-ExitFixture 3 $agentPath
    New-ExitFixture 4 "$support/support_X86/Chrome/ShadowBot.ChromeBridge.exe"
    New-ExitFixture 5 "$root\shadowbot-6.3.39\ShadowBot.Shell.exe"
    New-ExitFixture 6 "$versionDir\ShadowBot.Explorer.exe"
    New-ExitFixture 7 'C:\Other\opencode.exe'
    New-ExitFixture 8 "$support\support_X86\ShadowBot.Other.exe"
    New-ExitFixture 9 "$versionDir\ShadowBot.Inaccessible.exe"
    New-ExitFixture 10 "$versionDir\ShadowBot.UnknownStart.exe"
    New-ExitFixture 11 "$support/support_X64/Chrome/ShadowBot.ChromeBridge.exe"
    New-ExitFixture 12 "$versionDir\python\python.exe"
    New-ExitFixture 13 "$versionDir\CefSharp.BrowserSubprocess.exe"
    New-ExitFixture 14 "$versionDir\shadowbot-pi.exe"
    New-ExitFixture 15 'C:\Other\chrome.exe'
    New-ExitFixture 21 "$root\shadowbot-6.3.39\python\python.exe"
    New-ExitFixture 22 "$versionDir\ShadowBotBrowser.exe"
    New-ExitFixture 23 "$versionDir\ShadowBot.MissingPath.exe"
    New-ExitFixture 24 "$versionDir\ShadowBot.UnknownSession.exe"
    New-ExitFixture 25 'ShadowBot.InvalidPath.exe'
)
$script:fixtures[5].SessionId++
$script:fixtures[8] | Add-Member -Force ScriptProperty Path { throw 'Access denied' }
$script:fixtures[9].StartTime = $null
$script:fixtures[17].Path = ''
$script:fixtures[18].SessionId = $null
$plan = Get-ShadowBotExitPlan $root $agentPath
if (($plan.targets.id -join ',') -ne '1,2,3,4') { throw 'Unexpected termination scope.' }
if (($plan.manual.id -join ',') -ne '5,6,7,8,9,10,22,23,24,25') { throw 'Lost manual blockers.' }
if ($plan.targets[1].started -cne [string]$script:fixtures[1].StartTime.Ticks) { throw 'Missing launch identity.' }

# A failed kill must not prevent the other targets from exiting. A process
# appearing after confirmation is only reported by the final scan.
$script:fixtures[0] | Add-Member -Force ScriptMethod Kill { throw 'Access denied' }
$script:fixtures[1] | Add-Member -Force ScriptMethod WaitForExit {
    param($Milliseconds)
    $this.Budget = $Milliseconds
    Start-Sleep -Milliseconds 25
    $this.HasExited = $true
    return $true
}
$script:fixtures += New-ExitFixture 16 "$versionDir\ShadowBot.Late.exe"
$script:scans = 0
$failure = $null
try { Stop-ShadowBotForSwitch $plan } catch { $failure = $_.Exception.Message }
if ($failure -notmatch 'ShadowBot \(PID 1\).*Access denied' -or $failure -notmatch 'ShadowBot.Late \(PID 16\)' -or
    $failure -notmatch 'opencode \(PID 7\)' -or $failure -match 'PID [234]\)') { throw "Incorrect residuals: $failure" }
if ($script:scans -ne 1 -or $script:fixtures[-1].Calls -ne 0) { throw 'Termination rescanned or added a new target.' }
if ($script:fixtures[2].Budget -le 0 -or $script:fixtures[2].Budget -ge $script:fixtures[1].Budget) { throw 'Wait budget was reset.' }

# A blocker can remain even when none of the processes belongs to this installation.
$script:fixtures = @(New-ExitFixture 31 'C:\Other\opencode.exe')
$plan = Get-ShadowBotExitPlan $root $agentPath
$failure = $null
try { Stop-ShadowBotForSwitch $plan } catch { $failure = $_.Exception.Message }
if ($plan.targets.Count -or $script:fixtures[0].Calls -or $failure -notmatch 'opencode \(PID 31\)') { throw 'Manual blocker was lost.' }

# An unreadable exit status cannot stop processing subsequent targets.
$script:fixtures = @(
    New-ExitFixture 32 "$root\ShadowBot.exe"
    New-ExitFixture 33 "$versionDir\ShadowBot.Shell.exe"
)
$script:fixtures[0] | Add-Member -Force ScriptProperty HasExited { throw 'Cannot read status' }
$script:fixtures[1] | Add-Member -Force ScriptMethod Kill { $this.Calls++; throw 'Access denied' }
$failure = $null
try { Stop-ShadowBotForSwitch (Get-ShadowBotExitPlan $root $agentPath) } catch { $failure = $_.Exception.Message }
if ($script:fixtures[0].Calls -or $script:fixtures[1].Calls -ne 1 -or
    $failure -notmatch 'PID 32' -or $failure -notmatch 'PID 33') { throw "All-failure handling: $failure" }

$script:fixtures = @(New-ExitFixture 34 $agentPath)
$script:fixtures[0] | Add-Member -Force ScriptMethod WaitForExit { param($Milliseconds) $this.Budget = $Milliseconds; return $false }
$failure = $null
try { Stop-ShadowBotForSwitch (Get-ShadowBotExitPlan $root $agentPath) } catch { $failure = $_.Exception.Message }
if ($script:fixtures[0].Budget -notin 1..1800 -or $failure -notmatch 'opencode \(PID 34\)') { throw 'Timed-out process was lost.' }

$script:fixtures = @(New-ExitFixture 17 "$versionDir\ShadowBot.Shell.exe")
$result = Stop-ShadowBotForSwitch (Get-ShadowBotExitPlan $root $agentPath)
if ($result.message -ne '影刀已退出。' -or $script:fixtures[0].Calls -ne 1) { throw 'Confirmed exit failed.' }
$result = Stop-ShadowBotForSwitch (Get-ShadowBotExitPlan $root $agentPath)
if ($result.message -ne '影刀已经关闭。' -or $script:fixtures[0].Calls -ne 1) { throw 'Repeated exit failed.' }
Write-Output 'Force-exit classification and termination tests passed.'

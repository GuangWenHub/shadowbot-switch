function Test-SharedChromeBridge([string]$Name, [string]$Path) {
    if ($Name -ne 'ShadowBot.ChromeBridge' -or !$Path) { return $false }
    $shared = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ShadowBot\support_X64\Chrome\ShadowBot.ChromeBridge.exe'
    [IO.Path]::GetFullPath($Path) -eq $shared
}

function Get-SwitchProcesses {
    @(Get-Process -Name 'ShadowBot*', 'opencode' -ErrorAction SilentlyContinue | Where-Object {
        try { $_.ProcessName -ne 'shadowbot-pi' -and !(Test-SharedChromeBridge $_.ProcessName $_.Path) }
        catch { $true } # An unidentified blocker must not permit a switch.
    })
}

function Get-SwitchProcessLabel($Process) {
    $label = @{ id = $null; name = '未知进程' }
    try {
        $label.id = $Process.Id
        if ($Process.ProcessName) { $label.name = $Process.ProcessName }
    } catch { } # The process may have exited during enumeration.
    return $label
}

function Get-ShadowBotExitPlan([string]$Directory, [string]$AgentPath) {
    $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Directory))
    $agent = [IO.Path]::GetFullPath($AgentPath)
    $versionDir = [IO.Path]::GetDirectoryName($agent)
    if ([IO.Path]::GetDirectoryName($versionDir) -ne $root -or
        [IO.Path]::GetFileName($versionDir) -notlike 'shadowbot-*' -or
        [IO.Path]::GetFileName($agent) -ne 'opencode.exe') { throw '无法确认影刀版本目录。' }
    $launcher = Join-Path $root 'ShadowBot.exe'
    $bridge = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ShadowBot\support_X86\Chrome\ShadowBot.ChromeBridge.exe'
    $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $plan = @{ targets = @(); manual = @() }
    # Only blockers are candidates. A Python interpreter or browser bundled with
    # ShadowBot can be running independently, including from the current release.
    foreach ($process in Get-SwitchProcesses) {
        $label = Get-SwitchProcessLabel $process
        $selected = $false
        try {
            $path = $process.Path
            $sessionId = $process.SessionId
            if (!$path -or ![IO.Path]::IsPathFullyQualified($path) -or $null -eq $sessionId -or $sessionId -ne $session) {
                $plan.manual += $label
                continue
            }
            $path = [IO.Path]::GetFullPath($path)
            $isHost = $label.name -like 'ShadowBot*' -and $label.name -ne 'ShadowBotBrowser' -and
                ($path -eq $launcher -or $path -eq $bridge -or [IO.Path]::GetDirectoryName($path) -eq $versionDir)
            if ($label.id -gt 0 -and [IO.Path]::GetFileName($path) -eq "$($label.name).exe" -and ($isHost -or $path -eq $agent)) {
                # Pin the process before recording its identity. Kill() then uses
                # this handle even if the process exits and its PID is recycled.
                if ($process -is [Diagnostics.Process]) {
                    $handle = $process.SafeHandle
                    if (!$handle -or $handle.IsInvalid -or $handle.IsClosed) { throw '无法获取进程句柄。' }
                    $process.Refresh()
                    if ($process.SessionId -ne $session -or [IO.Path]::GetFullPath($process.Path) -ne $path) { throw '进程已变化。' }
                }
                $started = $process.StartTime.ToUniversalTime().Ticks
                if ($started -gt 0) {
                    $plan.targets += @{ id = $label.id; name = $label.name; path = $path; started = [string]$started; process = $process }
                    $selected = $true
                    continue
                }
            }
        } catch { } # Incomplete identity is never permission to terminate.
        finally { if (!$selected -and $process -is [Diagnostics.Process]) { $process.Dispose() } }
        $plan.manual += $label
    }
    return $plan
}

function Close-ShadowBotExitPlan($Plan) {
    foreach ($target in $Plan.targets) {
        if ($target.process -is [Diagnostics.Process]) { $target.process.Dispose() }
    }
}

function Stop-ShadowBotForSwitch($Plan) {
    $failures = @{}
    $pending = foreach ($target in $Plan.targets) {
        try {
            if ($target.process.HasExited -ne $false) { continue }
            $target.process.Kill()
            $target
        } catch {
            $failures[$target.id] = $_.Exception.Message
        }
    }
    # Send every termination request before sharing one wait budget across them.
    $timer = [Diagnostics.Stopwatch]::StartNew()
    foreach ($target in $pending) {
        $left = 1800 - $timer.ElapsedMilliseconds
        if ($left -le 0) { break }
        try { [void]$target.process.WaitForExit([int]$left) }
        catch { $failures[$target.id] = $_.Exception.Message }
    }
    $remaining = foreach ($process in Get-SwitchProcesses) {
        $label = Get-SwitchProcessLabel $process
        $name = "$($label.name) (PID $($label.id))"
        if ($label.id -and $failures[$label.id]) { $name += "：$($failures[$label.id])" }
        $name
    }
    if ($remaining) { throw "仍有进程阻止切换，请手动处理：$($remaining -join '、')。" }
    if (!$Plan.targets.Count) { return @{ message = '影刀已经关闭。' } }
    return @{ message = '影刀已退出。' }
}

function Open-SwitchWaitControl([string]$Name, [switch]$Create) {
    $control = @{ Name = $Name }
    try {
        $control.Gate = if ($Create) { [Threading.Mutex]::new($false, "$Name-Gate") }
            else { [Threading.Mutex]::OpenExisting("$Name-Gate") }
        foreach ($key in 'Waiting', 'Cancel', 'Stopped') {
            $control[$key] = if ($Create) {
                [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, "$Name-$key")
            } else { [Threading.EventWaitHandle]::OpenExisting("$Name-$key") }
        }
        return $control
    } catch {
        Close-SwitchWaitControl $control
        throw
    }
}

function Close-SwitchWaitControl($Control) {
    foreach ($key in 'Waiting', 'Cancel', 'Stopped', 'Gate') {
        if ($Control[$key]) { $Control[$key].Dispose() }
    }
}

function Enter-SwitchWaitGate($Control) {
    try { [void]$Control.Gate.WaitOne() }
    catch [Threading.AbandonedMutexException] { } # WaitOne granted ownership.
}

function Wait-SwitchProcesses([switch]$Wait, [int]$TimeoutSeconds = 300) {
    # The UI owns these events. Only this first, pre-mutation wait can acknowledge
    # cancellation; repair may wait again after it has already changed the install.
    $control = $null
    if ($env:SHADOWBOT_SWITCH_WAIT_CONTROL) {
        $control = Open-SwitchWaitControl $env:SHADOWBOT_SWITCH_WAIT_CONTROL
        $env:SHADOWBOT_SWITCH_WAIT_CONTROL = $null
    }
    try {
        $running = @(Get-SwitchProcesses)
        if (!$running.Count) { return }
        Write-Host '需要先退出影刀：保存工作后从托盘退出影刀，并关闭下面这些进程。'
        Write-Host ($running | Select-Object Id, ProcessName, Path | Format-Table | Out-String).TrimEnd()
        if (!$Wait) { throw '影刀还在运行。退出后重新运行这条命令，或加上 --wait 自动等待。' }
        Write-Host "正在等待影刀退出（最多 $TimeoutSeconds 秒）…"
        $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
        if ($control) { [void]$control.Waiting.Set() }
        while ($true) {
            if ($control -and $control.Cancel.WaitOne(0)) {
                [void]$control.Stopped.Set()
                throw '已停止等待，没有切换。'
            }
            if (!@(Get-SwitchProcesses).Count) { return }
            if ([DateTime]::UtcNow -ge $deadline) { throw '等待影刀退出超时，还没有切换。退出影刀后重新运行这条命令。' }
            Start-Sleep -Milliseconds 500
        }
    } finally {
        if ($control) {
            # Retire the waiting flag before mutation, under the same lock held
            # by the UI from its eligibility check through the final process scan.
            Enter-SwitchWaitGate $control
            try { [void]$control.Waiting.Reset() }
            finally { $control.Gate.ReleaseMutex(); Close-SwitchWaitControl $control }
        }
    }
}

function Assert-SwitchProcessesStopped {
    if (@(Get-SwitchProcesses).Count) { throw '影刀或 OpenCode 再次启动，已停止切换。请退出后重试。' }
}

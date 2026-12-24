$ErrorActionPreference = 'Stop'
$repository = Split-Path $PSScriptRoot
. (Join-Path $repository 'scripts/ui-server.ps1')
$base = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).Path.TrimEnd([IO.Path]::DirectorySeparatorChar)
$root = Join-Path $base "shadowbot-ui-$([Guid]::NewGuid())"
New-Item -ItemType Directory -Path $root | Out-Null
$server = $null

function Assert-Throws([scriptblock]$Action, [string]$Pattern, [string]$Message) {
    try { & $Action } catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw "$Message Got: $($_.Exception.Message)" }
        return
    }
    throw "$Message It did not throw."
}

try {
    $state = Join-Path $root 'state'
    New-Item -ItemType Directory -Path $state | Out-Null
    $script:Ui = @{ Project = $repository; State = $state; Token = (New-UiToken); Job = $null; JobCount = 0; Detected = @{ value = $null } }

    Assert-Throws { ConvertTo-UiJobArguments @{ cmd='update'; harness='pi'; localOnly='false' } } '布尔值' 'Invalid localOnly accepted.'
    Assert-Throws { ConvertTo-UiJobArguments @{ cmd='use'; harness='pi'; localOnly=$true } } '只能用于更新' 'localOnly accepted for use.'
    if ('--local-only' -notin (ConvertTo-UiJobArguments @{ cmd='update'; harness='pi'; localOnly=$true })) { throw 'localOnly lost.' }
    Assert-Throws { Invoke-UiApi '/api/updates/check' @{mirror='bad'} } '下载源' 'Invalid check mirror accepted.'
    $script:Ui.Job = @{ Done = $false }
    Assert-Throws { Invoke-UiApi '/api/updates/check' @{} } '任务运行中' 'Check during job accepted.'
    $script:Ui.Job = $null
    & {
        function Get-ToolchainSource($Mirror) { if ($Mirror -ne 'direct') { throw 'Wrong check mirror.' }; @{ npm='https://registry.example'; offline=$null } }
        function Invoke-UpstreamRequest($Uri) {
            $name = $Uri.Split('/')[-1].Replace('%2f','/')
            @{ name = $name; versions = @{ '1.6.3' = @{} } } | ConvertTo-Json -Depth 4
        }
        $cache = Invoke-UiApi '/api/updates/check' @{ mirror='direct' }
        if ($cache.items.pi.candidate -ne '1.6.3' -or ((Get-UiState @{}).harnesses | Where-Object id -eq 'pi').upstream.candidate -ne '1.6.3') { throw 'UI lost cached upstream report.' }
    }
    foreach ($job in 'repair', 'use', 'update') {
        if ((ConvertTo-UiJobArguments @{cmd = $job; harness = 'pi'}) -contains '--mirror') { throw 'Default source overrode environment.' }
        Assert-Throws { ConvertTo-UiJobArguments @{cmd = $job; harness = 'pi'; mirror = @( 'aliyun' )} } '下载源无效' 'Mirror array accepted.'
    }
    $repair = ConvertTo-UiJobArguments @{cmd = 'repair'; mirror = 'direct'; offlineDir = $root}
    if (($repair -join '|') -ne "repair|--mirror|direct|--offline-dir|$root|--wait|--timeout|$script:UiWaitSeconds") { throw 'Repair sources were lost.' }
    $registryDir = New-Item -ItemType Directory -Force -Path (Join-Path $root 'harnesses/original')
    Copy-Item -LiteralPath (Join-Path $repository 'harnesses/original/harness.json') -Destination $registryDir.FullName
    $script:Ui.Project = $root
    $script:Ui.State = Join-Path $root 'missing'
    if ((Get-UiState @{}).canUninstall) { throw 'Empty project offered uninstall.' }
    $script:Ui.Project = $repository
    $script:Ui.State = $state
    if (!(Get-UiState @{}).canUninstall) { throw 'Existing project state cannot be uninstalled.' }
    foreach ($job in 'use', 'update') {
        $arguments = ConvertTo-UiJobArguments @{ cmd = $job; harness = 'pi'; mirror = 'aliyun' }
        if (($arguments -join '|') -cne "$job|pi|--mirror|aliyun|--wait|--timeout|$script:UiWaitSeconds") { throw 'Mirror was lost.' }
        Assert-Throws { ConvertTo-UiJobArguments @{ cmd = $job; harness = 'pi'; mirror = '--yes' } } '下载源无效' 'Unknown mirror accepted.'
    }
    $arguments = ConvertTo-UiJobArguments @{ cmd = 'uninstall'; purgeData = $true; shadowbotDir = $root }
    if (($arguments -join '|') -cne "uninstall|--yes|--purge-data|--wait|--timeout|$script:UiWaitSeconds|--shadowbot-dir|$root") { throw 'Unexpected uninstall options.' }
    if ((ConvertTo-UiJobArguments @{cmd = 'uninstall'}) -contains '--purge-data') { throw 'Uninstall must preserve history by default.' }
    Assert-Throws { ConvertTo-UiJobArguments @{cmd = 'uninstall'; purgeData = 'false'} } '布尔值' 'Invalid purge option accepted.'

    # JSON arrays preserve permission precedence across PowerShell 7 versions.
    & {
        function Invoke-UiControl([string[]]$Arguments) {
            $script:capturedArgs = $Arguments
            $pos = [array]::IndexOf($Arguments, '--from')
            if ($pos -ge 0) {
                $script:capturedStage = $Arguments[$pos + 1]
                $script:capturedBytes = [IO.File]::ReadAllBytes($script:capturedStage)
            }
            @{ exitCode = 0; stdout = '{"data":{}}'; stderr = '' }
        }
        $digest = 'a' * 64
        $out = Invoke-UiApi '/api/rules/save' @{ scope='installation'; content="甲`r`n乙"; expect=$digest }
        if ($out.exitCode -ne 0 -or (Test-Path -LiteralPath $script:capturedStage) -or [Text.Encoding]::UTF8.GetString($script:capturedBytes) -cne "甲`r`n乙") { throw 'Rule staging failed.' }
        [void](Invoke-UiApi '/api/settings/save' @{ expect='absent'; thinkingCommand=$false; localTerminal=$true; unrelated=1; mcpPermission=@(@{pattern='*'; action='ask'}, @{pattern='docs_*'; action='allow'}) })
        $patch = [Text.Encoding]::UTF8.GetString($script:capturedBytes) | ConvertFrom-Json -AsHashtable
        if ($patch.localTerminal -ne $true -or $patch.thinkingCommand -ne $false -or $patch.ContainsKey('unrelated') -or ($patch.mcpPermission.pattern -join ',') -cne '*,docs_*') { throw 'Settings staging changed order or fields.' }
        $stage = Invoke-UiApi '/api/config/stage' @{content='{"version":1}'}
        $file = Get-UiStagePath $stage.id
        [void](Invoke-UiApi '/api/config/import' @{stage=$stage.id; replace=$false; dryRun=$true})
        if (!(Test-Path -LiteralPath $file) -or '--dry-run' -notin $script:capturedArgs) { throw 'Preview lost stage.' }
        [void](Invoke-UiApi '/api/config/import' @{stage=$stage.id; replace=$true; dryRun=$false})
        if (Test-Path -LiteralPath $file) { throw 'Committed import kept stage.' }
        Assert-Throws { Get-UiStagePath $stage.id } '过期' 'Missing stage accepted.'
        Assert-Throws { Get-UiStagePath '../bad' } '编号' 'Bad stage id accepted.'
        Assert-Throws { New-UiStageFile ([string][char]0xD800) } '编码' 'Unpaired surrogate accepted.'
        Assert-Throws { ConvertTo-UiCommand @{cmd='config.restore'; id=[guid]::NewGuid().ToString(); dryRun='false'} } '布尔' 'Non-boolean accepted.'
        Assert-Throws { ConvertTo-UiCommand @{cmd='config.backups'; limit='5'} } '分页' 'Invalid limit accepted.'
        Assert-Throws { ConvertTo-UiCommand @{cmd='rules.remove'; scope='other'; expect=$digest} } '范围' 'Bad scope accepted.'
        Assert-Throws { ConvertTo-UiCommand @{cmd='rules.remove'; scope='application'; expect='wrong'} } '摘要' 'Bad digest accepted.'
        $script:Ui.Job = @{ Done = $false }
        Assert-Throws { Invoke-UiApi '/api/rules/save' @{} } '任务运行中' 'Rules save during a job accepted.'
        Assert-Throws { ConvertTo-UiCommand @{cmd='apps.add'; path=$root} } '任务运行中' 'App write during a job accepted.'
        $script:Ui.Job = $null
    }
    & {
        function Invoke-UiProcess($FileName, [string[]]$Arguments) { $Arguments -join '|' }
        $fake = Join-Path $state 'shadowbot-pi.exe'
        [IO.File]::WriteAllText($fake, '')
        try {
            foreach ($cmd in 'rules.show','settings.show','log') {
                $argsForControl = ConvertTo-UiCommand @{ cmd=$cmd }
                $route = Invoke-UiControl $argsForControl
                if ($route -cne ('config|' + ($argsForControl -join '|'))) { throw "Wrong launcher route for $cmd" }
            }
        } finally { [IO.File]::Delete($fake) }
    }
    # Tokens are random hex and compared in full.
    $token = New-UiToken
    if ($token -cnotmatch '^[0-9a-f]{64}$' -or $token -eq (New-UiToken)) { throw 'Tokens must be 64 random hex characters.' }
    if (!(Test-UiToken $token $token) -or (Test-UiToken $token ($token.Substring(0, 63) + 'x')) -or (Test-UiToken $token $token.Substring(1)) -or (Test-UiToken $token '') -or (Test-UiToken '' '')) {
        throw 'Token comparison accepted a wrong token.'
    }

    # Only whitelisted commands reach the control program, always with explicit arguments.
    $arguments = ConvertTo-UiCommand @{ cmd = 'skills.list' }
    if (($arguments -join '|') -cne 'skills|list|--json|--global') { throw "Unscoped requests must use --global: $($arguments -join ' ')" }
    $arguments = ConvertTo-UiCommand @{ cmd = 'skills.enable'; name = 'report-export'; app = 'C:\Apps\finance' }
    if (($arguments -join '|') -cne 'skills|enable|report-export|--json|--app|C:\Apps\finance') { throw "Scoped requests lost their app: $($arguments -join ' ')" }
    $arguments = ConvertTo-UiCommand @{ cmd = 'mcp.add'; name = 'local-tools'; transport = 'stdio'; command = 'node'; args = @('server.js', '--app', ' '); cwd = 'C:\Tools'; permission = 'ask' }
    if (($arguments -join '|') -cne 'mcp|add|local-tools|--command|node|--arg|server.js|--arg|--app|--cwd|C:\Tools|--permission|ask|--json|--global') {
        throw "MCP arguments must stay paired with --arg: $($arguments -join ' ')"
    }
    $arguments = ConvertTo-UiCommand @{ cmd = 'mcp.add'; name = 'docs'; transport = 'http'; url = 'https://example.com/mcp' }
    if (($arguments -join '|') -cne 'mcp|add|docs|--url|https://example.com/mcp|--json|--global') { throw "HTTP MCP arguments are wrong: $($arguments -join ' ')" }
    $arguments = ConvertTo-UiCommand @{ cmd = 'mcp.test' }
    if (($arguments -join '|') -cne 'mcp|test|--json|--global') { throw 'mcp.test without a name must test every MCP.' }
    Assert-Throws { ConvertTo-UiCommand @{ cmd = 'apps.select' } } '不支持的操作' 'Commands outside the whitelist must be refused.'
    Assert-Throws { ConvertTo-UiCommand @{ cmd = 'Skills.List' } } '不支持的操作' 'Command names must match exactly.'
    Assert-Throws { ConvertTo-UiCommand @{ cmd = 'skills.remove'; name = '--global' } } '名称无效' 'Option-looking skill names must be refused.'
    Assert-Throws { ConvertTo-UiCommand @{ cmd = 'skills.enable'; name = 'Report Export' } } '名称无效' 'Skill names must follow the CLI rule.'
    Assert-Throws { ConvertTo-UiCommand @{ cmd = 'mcp.remove'; name = 'a b' } } '名称无效' 'MCP names must follow the CLI rule.'
    Assert-Throws { ConvertTo-UiCommand @{ cmd = 'skills.add'; path = 'skills\report-export' } } '完整路径' 'Relative skill paths must be refused.'
    Assert-Throws { ConvertTo-UiCommand @{ cmd = 'skills.list'; app = 'C:\Apps\a"b' } } '完整路径' 'Paths with quotes must be refused.'
    Assert-Throws { ConvertTo-UiCommand @{ cmd = 'mcp.add'; name = 'docs'; transport = 'http'; url = 'file:///C:/x' } } 'http' 'Non-HTTP MCP URLs must be refused.'
    Assert-Throws { ConvertTo-UiCommand @{ cmd = 'mcp.add'; name = 'docs'; transport = 'pipe' } } 'stdio' 'Unknown MCP transports must be refused.'
    Assert-Throws { ConvertTo-UiCommand @{ cmd = 'mcp.add'; name = 'docs'; transport = 'http'; url = 'https://x'; permission = 'always' } } '授权' 'Unknown permissions must be refused.'
    Assert-Throws { ConvertTo-UiCommand @{ cmd = 'config.open'; target = 'settings' } } 'mcp 或 skills' 'Only the two config files may be opened.'
    if ((Assert-UiPath '  "C:\Skills\demo"  ') -cne 'C:\Skills\demo') { throw 'Pasted paths should lose surrounding quotes and spaces.' }

    # Long tasks always wait with a timeout, and repair stays an array.
    $arguments = ConvertTo-UiJobArguments @{ cmd = 'repair'; shadowbotDir = 'D:\ShadowBot' }
    if ($arguments -isnot [array] -or ($arguments -join '|') -cne "repair|--wait|--timeout|$script:UiWaitSeconds") { throw "Repair arguments are wrong: $($arguments -join ' ')" }
    $arguments = ConvertTo-UiJobArguments @{ cmd = 'use'; harness = 'pi'; shadowbotDir = 'D:\ShadowBot' }
    if (($arguments -join '|') -cne "use|pi|--wait|--timeout|$script:UiWaitSeconds|--shadowbot-dir|D:\ShadowBot") { throw "Use arguments are wrong: $($arguments -join ' ')" }
    $arguments = ConvertTo-UiJobArguments @{ cmd = 'update'; harness = 'pi' }
    if (($arguments -join '|') -cne "update|pi|--wait|--timeout|$script:UiWaitSeconds") { throw "Update arguments are wrong: $($arguments -join ' ')" }
    Assert-Throws { ConvertTo-UiJobArguments @{ cmd = 'use'; harness = 'repair' } } '未知 harness' 'Job harnesses must come from the registry.'
    Assert-Throws { ConvertTo-UiJobArguments @{ cmd = 'remove-all' } } '不支持的任务' 'Unknown jobs must be refused.'

    # Arguments survive the -EncodedCommand round trip literally, including quote look-alikes.
    if ((ConvertTo-UiQuoted "it's") -cne "'it''s'" -or (ConvertTo-UiQuoted "a$([char]0x2019)b") -cne "'a$([char]0x2019)$([char]0x2019)b'") { throw 'Quoting must double every single quote character.' }
    $echo = Join-Path $root "echo's.ps1"
    Set-Content -LiteralPath $echo -Encoding utf8 -Value 'foreach ($item in $args) { [Console]::Out.WriteLine("<$item>") }'
    $values = @("it's", "a$([char]0x2018)b$([char]0x201B)c", '$(Write-Output injected)', "'; Write-Output injected; '", '中文 路径', '--app')
    $script:Ui.Project = $root
    $result = Invoke-UiProcess (Get-Process -Id $PID).Path @('-NoProfile', '-NonInteractive', '-EncodedCommand', (New-UiEncodedCommand $echo $values)) 60
    $script:Ui.Project = $repository
    $expected = ($values | ForEach-Object { "<$_>" }) -join "`n"
    if ($result.exitCode -ne 0 -or ($result.stdout.Trim() -replace "`r", '') -cne $expected) { throw "Encoded arguments changed on the way: $($result.stdout) $($result.stderr)" }
    if ((ConvertTo-UiPlainText "$([char]27)[31mred$([char]27)[0m") -cne 'red') { throw 'ANSI colors must be removed from output.' }

    # Skill preview reads only the front matter name.
    $skill = Join-Path $root 'report-export'
    New-Item -ItemType Directory -Path $skill | Out-Null
    Assert-Throws { Get-UiSkillPreview $skill } 'SKILL.md' 'A folder without SKILL.md must be reported.'
    Set-Content -LiteralPath (Join-Path $skill 'SKILL.md') -Encoding utf8 -Value "# report"
    Assert-Throws { Get-UiSkillPreview $skill } '---' 'SKILL.md without front matter must be reported.'
    Set-Content -LiteralPath (Join-Path $skill 'SKILL.md') -Encoding utf8 -Value "---`ndescription: export`nname: 'report-export'`n---`n# report"
    if ((Get-UiSkillPreview $skill) -cne 'report-export') { throw 'Skill preview did not read the name.' }
    Assert-Throws { Get-UiSkillPreview (Join-Path $root 'missing') } '不存在' 'A missing folder must be reported.'

    # State works before installation and follows the install record afterwards.
    $view = Get-UiState @{ shadowbotDir = 'D:\ShadowBot' }
    $pi = @($view.harnesses | Where-Object id -eq 'pi')[0]
    if ($view.installed -or $view.ready -or $view.selected -cne 'original' -or $pi.installed -or $view.shadowbot.directory -cne 'D:\ShadowBot') { throw 'State before installation is wrong.' }
    Assert-Throws { Get-UiState @{ shadowbotDir = 'ShadowBot' } } '完整路径' 'A relative ShadowBot directory must be refused.'
    $shadowbotHome = Join-Path $root 'ShadowBot'
    New-Item -ItemType Directory -Path $shadowbotHome | Out-Null
    # Use a versioned file as a host fixture. It is never executed.
    $hostFile = Join-Path $shadowbotHome 'ShadowBot.exe'
    Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32/cmd.exe') -Destination $hostFile
    $oldDir = Join-Path $shadowbotHome 'shadowbot-6.3.39'
    New-Item -ItemType Directory -Path $oldDir | Out-Null
    New-Item -ItemType File -Path (Join-Path $oldDir 'opencode.exe') | Out-Null
    $null = Get-UiState @{shadowbotDir=$shadowbotHome}
    Assert-Throws { Invoke-UiApi '/api/shadowbot/exit-plan' @{directory=$shadowbotHome; jobId=$null} } '版本与程序目录不一致' 'Accepted fallback to an older release.'
    $versionDir = Join-Path $shadowbotHome "shadowbot-$(Get-UiShadowBotVersion $shadowbotHome)"
    New-Item -ItemType Directory -Path $versionDir | Out-Null
    $agentPath = Join-Path $versionDir 'opencode.exe'
    New-Item -ItemType File -Path $agentPath | Out-Null
    $fixture = [pscustomobject]@{
        Id = 123; ProcessName = 'opencode'; Path = $agentPath
        SessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
        StartTime = [datetime]::UtcNow; HasExited = $false; Calls = 0
    }
    $fixture | Add-Member ScriptMethod Kill { $this.Calls++; $this.HasExited = $true }
    $fixture | Add-Member ScriptMethod WaitForExit { $this.HasExited }
    function Get-SwitchProcesses { if (!$fixture.HasExited) { $fixture } }
    function New-ExitRequest($JobId = $null) {
        $request = @{ directory = $shadowbotHome; jobId = $JobId }
        $preview = Invoke-UiApi '/api/shadowbot/exit-plan' $request
        if ($preview.targets.Count -ne 1 -or $preview.targets[0].id -ne 123 -or $preview.targets[0].Keys.Count -ne 2 -or
            $preview.manual.Count -ne 0 -or !$preview.token) { throw 'Invalid process preview.' }
        $request + @{ confirmed = $true; token = $preview.token }
    }
    $view = Get-UiState @{shadowbotDir=$shadowbotHome}
    Assert-Throws { Invoke-UiApi '/api/shadowbot/exit-plan' @{directory=$root; jobId=$null} } '未确认' 'Accepted a different installation.'
    $request = New-ExitRequest
    $request.confirmed = $false
    Assert-Throws { Invoke-UiApi '/api/shadowbot/force-exit' $request } '确认' 'Accepted an unconfirmed exit.'
    $request.confirmed = $true
    $fixture.StartTime = $fixture.StartTime.AddSeconds(1)
    Assert-Throws { Invoke-UiApi '/api/shadowbot/force-exit' $request } '进程已变化' 'Killed a replacement process with a reused PID.'
    $request = New-ExitRequest
    $script:Ui.ExitPreview.timer = @{Elapsed=[timespan]::FromSeconds(61)}
    Assert-Throws { Invoke-UiApi '/api/shadowbot/force-exit' $request } '已失效' 'Accepted an expired preview.'
    $request = New-ExitRequest
    if ($fixture.Calls -ne 0) { throw 'An invalid request reached Kill.' }
    if ((Invoke-UiApi '/api/shadowbot/force-exit' $request).message -ne '影刀已退出。' -or $fixture.Calls -ne 1) { throw 'Manual installation was rejected.' }
    $fixture.HasExited = $false
    Assert-Throws { Invoke-UiApi '/api/shadowbot/force-exit' $request } '已失效' 'Replayed a confirmation.'

    # Another console or CLI may have acquired the lock after the preview.
    foreach ($lock in $repository, $agentPath) {
        $request = New-ExitRequest
        $held = [Threading.ManualResetEventSlim]::new()
        $release = [Threading.ManualResetEventSlim]::new()
        $worker = [PowerShell]::Create()
        try {
            [void]$worker.AddScript({
                param($Repository, $Lock, $Held, $Release)
                . (Join-Path $Repository 'scripts/activation.ps1')
                Invoke-InstallationLock $Lock { $Held.Set(); [void]$Release.Wait(15000) }
            }).AddArgument($repository).AddArgument($lock).AddArgument($held).AddArgument($release)
            $pending = $worker.BeginInvoke()
            if (!$held.Wait(10000)) { throw 'Fixture failed to take the installation lock.' }
            Assert-Throws { Invoke-UiApi '/api/shadowbot/force-exit' $request } '另一个安装' 'Failed to respect an installation lock.'
            if ($fixture.Calls -ne 1) { throw 'A second console terminated a process.' }
        } finally {
            $release.Set()
            $worker.EndInvoke($pending)
            $worker.Dispose(); $held.Dispose(); $release.Dispose()
        }
    }
    $script:Ui.Job = @{ Id = 1; Done = $false; Directory = $shadowbotHome }
    if ((Get-UiState @{}).shadowbot.directory -ne $shadowbotHome) { throw 'Refresh forgot the selected installation.' }
    $script:Ui.Job = $null
    @{ agentPath = (Join-Path (Join-Path $shadowbotHome 'agent') 'opencode.exe'); harnesses = @{ pi = @{ version = '1.5.2' } } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $state 'install.json')
    @{ mode = 'pi' } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $state 'backend.json')
    Set-Content -LiteralPath (Join-Path $state 'switch.pending.json') -Value '{}'
    $view = Get-UiState @{ shadowbotDir = 'D:\Other' }
    $pi = @($view.harnesses | Where-Object id -eq 'pi')[0]
    if (!$view.installed -or $view.ready -or $view.selected -cne 'pi' -or !$pi.selected -or $pi.version -cne '1.5.2' -or !$view.recoveryPending) { throw 'State after installation is wrong.' }
    if ($view.shadowbot.directory -cne $shadowbotHome) { throw 'The install record must decide the ShadowBot directory.' }
    if ($pi.availableVersion -cne (Get-RuntimeVersion $repository (Get-Harness $repository 'pi')) -or $pi.updateStatus -cne 'unknown') { throw 'Missing release metadata must not claim the runtime is current.' }

    # Compare the exact build inputs, including changes with no SDK version bump.
    $comparisonProject = Join-Path $root 'comparison'
    New-Item -ItemType Directory -Path $comparisonProject | Out-Null
    Copy-Item -LiteralPath (Join-Path $repository 'harnesses') -Destination $comparisonProject -Recurse
    foreach ($directory in 'launcher', 'src', 'scripts', 'skills', 'contract') {
        New-Item -ItemType Directory -Path (Join-Path $comparisonProject $directory) | Out-Null
    }
    foreach ($file in 'package.json', 'package-lock.json', 'go.mod', 'go.sum', 'tsconfig.json', 'contract/schema.sql', 'scripts/toolchain.ps1', 'install.ps1', 'src/fixture.ts') {
        Set-Content -LiteralPath (Join-Path $comparisonProject $file) -Value 'fixture'
    }
    $spec = Get-Harness $comparisonProject 'pi'
    $localVersion = Get-RuntimeVersion $comparisonProject $spec
    $localRelease = Get-RuntimeReleaseId $comparisonProject $spec (Get-ToolchainNodeHash) $localVersion
    $comparisonInstall = @{ harnesses = @{ pi = @{ version = $localVersion; release = $localRelease } } }
    $comparisonInstall | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $state 'install.json')
    $script:Ui.Project = $comparisonProject
    $view = Get-UiState @{}
    if (($view.harnesses | Where-Object id -eq 'pi').updateStatus -cne 'current') { throw 'Matching build inputs must report current.' }
    if (($view.harnesses | Where-Object id -eq 'original').updateStatus -cne 'bundled') { throw 'Bundled harness updates belong to ShadowBot.' }
    Set-Content -LiteralPath (Join-Path $comparisonProject 'src/fixture.ts') -Value 'changed adapter'
    $pi = (Get-UiState @{}).harnesses | Where-Object id -eq 'pi'
    if ($pi.updateStatus -cne 'different' -or $pi.version -cne $pi.availableVersion) { throw 'Adapter-only changes must be visible even at the same version.' }
    $dir = Join-Path $comparisonProject 'harnesses/pi'
    $hash = Get-HarnessDependencyHash $dir
    $set = Get-HarnessDependencyPath $state $spec.id $hash
    New-Item -ItemType Directory -Path $set -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $dir 'package.json'),(Join-Path $dir 'package-lock.json') -Destination $set
    $deps = @{ source='upstream'; lockHash=$hash; explicit=$false; packages=@{} }
    $comparisonInstall.harnesses.pi = @{ version='1.6.3'; dependencies=$deps; release=(Get-RuntimeReleaseId $comparisonProject $spec (Get-ToolchainNodeHash) '1.6.3' $deps) }
    $comparisonInstall | ConvertTo-Json -Depth 7 | Set-Content -LiteralPath (Join-Path $state 'install.json')
    $pi = (Get-UiState @{}).harnesses | Where-Object id -eq 'pi'
    if ($pi.updateStatus -ne 'current' -or $pi.pinnedVersion -ne '1.5.2' -or $pi.availableVersion -ne '1.6.3') { throw 'UI suggested downgrading installed upstream runtime.' }
    Add-Content (Join-Path $comparisonProject 'src/fixture.ts') 'source change'
    if (((Get-UiState @{}).harnesses | Where-Object id -eq 'pi').updateStatus -ne 'different') { throw 'Upstream release ignored source change.' }
    Remove-Item -LiteralPath $set -Recurse
    if (((Get-UiState @{}).harnesses | Where-Object id -eq 'pi').updateStatus -ne 'unknown') { throw 'Missing upstream set was not detected.' }
    Remove-Item -LiteralPath (Join-Path $comparisonProject 'harnesses/pi/package.json')
    if (((Get-UiState @{}).harnesses | Where-Object id -eq 'pi').updateStatus -cne 'unknown') { throw 'Unreadable local metadata must report unknown.' }
    $script:Ui.Project = $repository
    Assert-Throws { Invoke-UiApi '/api/run' @{ cmd = 'skills.list' } } '安装尚未就绪' 'Management commands need the installed control program.'
    Assert-Throws { Invoke-UiApi '/api/nope' @{} } '找不到' 'Unknown endpoints must be refused.'

    # Real child processes exercise cancellation without touching ShadowBot.
    $jobProject = Join-Path $root 'jobs'
    New-Item -ItemType Directory -Path $jobProject | Out-Null
    Copy-Item -LiteralPath (Join-Path $repository 'harnesses') -Destination $jobProject -Recurse
    Copy-Item -LiteralPath (Join-Path $repository 'scripts/processes.ps1') -Destination $jobProject
    Set-Content -LiteralPath (Join-Path $jobProject 'switch.ps1') -Encoding utf8 -Value @'
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'processes.ps1')
function Get-SwitchProcesses {
    if (Test-Path (Join-Path $PSScriptRoot 'running')) {
        return [pscustomobject]@{ Id = 123; ProcessName = 'fixture'; Path = 'fixture.exe' }
    }
    # Pause after the last process snapshot, before the waiting flag resets.
    if (Test-Path (Join-Path $PSScriptRoot 'race')) {
        Set-Content (Join-Path $PSScriptRoot 'snapshot') 'ready'
        while (!(Test-Path (Join-Path $PSScriptRoot 'release'))) { Start-Sleep -Milliseconds 20 }
    }
}
try {
    Write-Host '检查安装：中文日志' -ForegroundColor Gray
    Write-Warning 'fixture warning'
    [Console]::Error.WriteLine('fixture stderr')
    Write-Progress -Activity 'fixture progress' -Status 'working' -PercentComplete 50
    $timeout = if (Test-Path (Join-Path $PSScriptRoot 'timeout')) { 1 } else { 15 }
    Wait-SwitchProcesses -Wait -TimeoutSeconds $timeout
    Set-Content (Join-Path $PSScriptRoot 'changed') 'mutation started'
    if (Test-Path (Join-Path $PSScriptRoot 'second')) {
        Set-Content (Join-Path $PSScriptRoot 'running') 'busy again'
        Wait-SwitchProcesses -Wait -TimeoutSeconds 15
    }
    while (!(Test-Path (Join-Path $PSScriptRoot 'finish'))) { Start-Sleep -Milliseconds 20 }
    exit 0
} catch { Write-Host $_.Exception.Message; exit 1 }
'@
    function Wait-TestJob([scriptblock]$Condition) {
        $deadline = [DateTime]::UtcNow.AddSeconds(20)
        while ($true) {
            Update-UiJob $script:Ui.Job
            if (& $Condition) { return }
            if ([DateTime]::UtcNow -gt $deadline) { throw "Timed out waiting for fixture job: $($script:Ui.Job.Lines -join ' ')" }
            Start-Sleep -Milliseconds 30
        }
    }
    function Start-TestJob([string[]]$Flags, [string]$Command = 'use') {
        foreach ($name in 'running', 'race', 'snapshot', 'release', 'changed', 'finish', 'timeout', 'second') {
            $path = Join-Path $jobProject $name
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
        }
        foreach ($name in $Flags) { Set-Content -LiteralPath (Join-Path $jobProject $name) 'fixture' }
        $script:Ui.Upstream = @{ items=@{} }
        [void](Start-UiJob @{ cmd = $Command; harness = 'original' })
        if ($script:Ui.Upstream) { throw 'Job kept obsolete upstream check.' }
    }
    $script:Ui.Project = $jobProject
    # Encoded PowerShell commands must stream readable host/warning/error output,
    # rather than serializing information and progress records as CLIXML.
    Start-TestJob @()
    Wait-TestJob { Test-Path (Join-Path $jobProject 'changed') }
    Wait-TestJob { ($script:Ui.Job.Lines -join "`n") -match '检查安装：中文日志' }
    Set-Content (Join-Path $jobProject 'finish') 'continue'
    Wait-TestJob { $script:Ui.Job.Done }
    $progress = Get-UiJobProgress @{ id = $script:Ui.Job.Id }
    $logText = $progress.lines -join "`n"
    if ($progress.exitCode -ne 0 -or $logText -notmatch 'fixture warning' -or $logText -notmatch 'fixture stderr' -or $logText -match '#< CLIXML|<Objs|<Obj |<S S=') {
        throw 'Task logs must preserve readable Chinese, warning and stderr text without PowerShell XML.'
    }

    $script:Ui.DisplayedDirectory = $shadowbotHome
    $idleRequest = New-ExitRequest
    Start-TestJob @('running')
    Wait-TestJob { (Get-UiJobProgress @{ id = $script:Ui.Job.Id }).waiting }
    Assert-Throws { Invoke-UiApi '/api/shadowbot/force-exit' $idleRequest } '任务已变化' 'Reused idle confirmation during a job.'
    $oldRequest = New-ExitRequest $script:Ui.Job.Id
    if (!(Invoke-UiApi '/api/jobs/stop' @{ id = $script:Ui.Job.Id }).accepted) { throw 'A waiting job must accept cancellation.' }
    Assert-Throws { Invoke-UiApi '/api/shadowbot/force-exit' $oldRequest } '没有在等待' 'Accepted confirmation after cancellation.'
    Wait-TestJob { $script:Ui.Job.Done }
    Assert-Throws { Invoke-UiApi '/api/shadowbot/force-exit' $oldRequest } '任务已变化' 'Reused a job confirmation while idle.'
    $progress = Get-UiJobProgress @{ id = $script:Ui.Job.Id }
    if (!$progress.stopped -or $progress.waiting -or $progress.exitCode -eq 0 -or (Test-Path (Join-Path $jobProject 'changed'))) { throw 'Cancellation must be acknowledged before any mutation.' }

    # The final wait cannot finish while force-exit is still inspecting its result.
    Start-TestJob @('running', 'race')
    Wait-TestJob { (Get-UiJobProgress @{ id = $script:Ui.Job.Id }).waiting }
    Assert-Throws { Invoke-UiApi '/api/shadowbot/force-exit' $oldRequest } '任务已变化' 'Reused a job confirmation for the next job.'
    $oldRequest.jobId = $script:Ui.Job.Id
    Assert-Throws { Invoke-UiApi '/api/shadowbot/force-exit' $oldRequest } '已失效' 'Reused an old token with a new job ID.'
    & {
        function Stop-ShadowBotForSwitch($Plan) {
            if ($Plan.targets[0].id -ne 123) { throw 'Expected the previewed process.' }
            Remove-Item -LiteralPath (Join-Path $jobProject 'running')
            Wait-TestJob { Test-Path (Join-Path $jobProject 'snapshot') }
            Set-Content (Join-Path $jobProject 'release') 'continue'
            Start-Sleep -Milliseconds 700
            if (Test-Path (Join-Path $jobProject 'changed')) { throw 'Mutation started during force-exit.' }
        }
        Invoke-UiApi '/api/shadowbot/force-exit' (New-ExitRequest $script:Ui.Job.Id)
        Wait-TestJob { Test-Path (Join-Path $jobProject 'changed') }
        Assert-Throws { New-ExitRequest $script:Ui.Job.Id } '没有在等待' 'Late force-exit accepted.'
    }
    Set-Content (Join-Path $jobProject 'finish') 'continue'
    Wait-TestJob { $script:Ui.Job.Done }

    # A cancellation racing with the final process snapshot must not kill the job.
    Start-TestJob @('running', 'race')
    Wait-TestJob { (Get-UiJobProgress @{ id = $script:Ui.Job.Id }).waiting }
    Remove-Item -LiteralPath (Join-Path $jobProject 'running')
    Wait-TestJob { Test-Path (Join-Path $jobProject 'snapshot') }
    if (!(Stop-UiJob $script:Ui.Job)) { throw 'Race fixture must still advertise waiting.' }
    Set-Content (Join-Path $jobProject 'release') 'continue'
    Wait-TestJob { Test-Path (Join-Path $jobProject 'changed') }
    $progress = Get-UiJobProgress @{ id = $script:Ui.Job.Id }
    if ($progress.waiting -or $progress.stopped -or (Stop-UiJob $script:Ui.Job)) { throw 'A late stop must not cancel a mutation or claim it stopped.' }
    Set-Content (Join-Path $jobProject 'finish') 'continue'
    Wait-TestJob { $script:Ui.Job.Done }
    if ($script:Ui.Job.Stopped -or $script:Ui.Job.ExitCode -ne 0) { throw 'A late cancellation must leave the job running to completion.' }

    # Repair waits again after changing the locator; that wait cannot be cancelled.
    Start-TestJob @('second') 'repair'
    Wait-TestJob { Test-Path (Join-Path $jobProject 'running') }
    Assert-Throws { New-ExitRequest $script:Ui.Job.Id } '没有在等待' 'A repair exposed force-exit after mutation.'
    if ((Get-UiJobProgress @{ id = $script:Ui.Job.Id }).waiting -or (Stop-UiJob $script:Ui.Job)) { throw 'A second wait after mutation must refuse cancellation.' }
    [void]$script:Ui.Job.WaitControl.Cancel.Set()
    Remove-Item -LiteralPath (Join-Path $jobProject 'running')
    Set-Content (Join-Path $jobProject 'finish') 'continue'
    Wait-TestJob { $script:Ui.Job.Done }
    if ($script:Ui.Job.Stopped -or $script:Ui.Job.ExitCode -ne 0) { throw 'Repair must ignore late requests in subsequent waits.' }

    Start-TestJob @('running', 'timeout')
    Wait-TestJob { (Get-UiJobProgress @{ id = $script:Ui.Job.Id }).waiting }
    $expired = New-ExitRequest $script:Ui.Job.Id
    Wait-TestJob { $script:Ui.Job.Done }
    Assert-Throws { Invoke-UiApi '/api/shadowbot/force-exit' $expired } '任务已变化' 'Accepted confirmation after timeout.'
    if ($script:Ui.Job.Stopped -or $script:Ui.Job.ExitCode -eq 0 -or (Test-Path (Join-Path $jobProject 'changed'))) { throw 'Timeout must fail without claiming cancellation or mutating.' }
    $script:Ui.Project = $repository

    # The real server: token required, static files carry CSP, and bye lets it exit.
    $project = Join-Path $root 'project'
    New-Item -ItemType Directory -Path (Join-Path $project 'scripts') | Out-Null
    foreach ($name in @('ui.ps1', 'ui', 'harnesses')) { Copy-Item -LiteralPath (Join-Path $repository $name) -Destination $project -Recurse }
    foreach ($name in @('ui-server.ps1', 'activation.ps1', 'harnesses.ps1', 'discovery.ps1', 'processes.ps1', 'runtime.ps1', 'upstream.ps1', 'toolchain.ps1')) { Copy-Item -LiteralPath (Join-Path $repository "scripts/$name") -Destination (Join-Path $project 'scripts') }
    $log = Join-Path $root 'server.log'
    $server = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-File', (Join-Path $project 'ui.ps1'), '-NoBrowser') -RedirectStandardOutput $log -PassThru -NoNewWindow
    $url = $null
    for ($i = 0; $i -lt 100 -and !$url; $i++) {
        Start-Sleep -Milliseconds 200
        if ((Test-Path -LiteralPath $log) -and (Get-Content -LiteralPath $log -Raw -Encoding utf8) -match '(http://localhost:\d+/)#([0-9a-f]{64})') { $url = $Matches[1]; $serverToken = $Matches[2] }
    }
    if (!$url) { throw "The UI server did not print its address: $(Get-Content -LiteralPath $log -Raw -ErrorAction SilentlyContinue)" }
    $page = Invoke-WebRequest -Uri $url -SkipHttpErrorCheck
    if ($page.StatusCode -ne 200 -or "$($page.Headers['Content-Security-Policy'])" -notmatch "script-src 'self'" -or $page.Content -notmatch 'app.js') { throw 'The page must be served with its CSP.' }
    $denied = Invoke-WebRequest -Uri "${url}api/state" -Method Post -Body '{}' -ContentType 'application/json' -SkipHttpErrorCheck
    if ($denied.StatusCode -ne 403) { throw "Requests without the token must be refused, got $($denied.StatusCode)." }
    $wrong = Invoke-WebRequest -Uri "${url}api/state" -Method Post -Body '{}' -ContentType 'application/json' -Headers @{ 'X-Token' = ('0' * 64) } -SkipHttpErrorCheck
    if ($wrong.StatusCode -ne 403) { throw 'Requests with a wrong token must be refused.' }
    $headers = @{ 'X-Token' = $serverToken }
    $answer = Invoke-WebRequest -Uri "${url}api/state" -Method Post -Body '{}' -ContentType 'application/json' -Headers $headers -SkipHttpErrorCheck
    if ($answer.StatusCode -ne 200 -or ($answer.Content | ConvertFrom-Json).installed) { throw 'The token must unlock the state endpoint.' }
    $raw = '{"note":"' + ('x' * 1MB) + '"}'
    $stageResponse = Invoke-WebRequest -Uri "${url}api/config/stage" -Method Post -Body $raw -ContentType 'application/json' -Headers $headers
    $staged = $stageResponse.Content | ConvertFrom-Json
    if ($staged.bytes -ne $raw.Length -or $staged.id -cnotmatch '^[0-9a-f]{32}$') { throw 'Large raw stage body was changed.' }
    $discard = Invoke-WebRequest -Uri "${url}api/config/discard" -Method Post -Body (@{stage=$staged.id} | ConvertTo-Json) -ContentType 'application/json' -Headers $headers
    if (!($discard.Content | ConvertFrom-Json).ok) { throw 'Discard failed.' }
    $large = Invoke-WebRequest -Uri "${url}api/run" -Method Post -Body $raw -ContentType 'application/json' -Headers $headers -SkipHttpErrorCheck
    if ($large.StatusCode -ne 413) { throw 'Normal endpoints must retain their 1 MiB limit.' }
    $badRule = Invoke-WebRequest -Uri "${url}api/rules/save" -Method Post -Body '{"content":"\ud800","expect":"absent","scope":"installation"}' -ContentType 'application/json' -Headers $headers -SkipHttpErrorCheck
    if ($badRule.StatusCode -ne 400 -or $badRule.Content -notmatch '无法编码') { throw 'Invalid surrogate accepted.' }
    $refused = Invoke-WebRequest -Uri "${url}api/run" -Method Post -Body '{"cmd":"apps.select"}' -ContentType 'application/json' -Headers $headers -SkipHttpErrorCheck
    if ($refused.StatusCode -ne 400 -or ($refused.Content | ConvertFrom-Json).error -notmatch '不支持的操作') { throw 'Unknown commands must come back as errors.' }
    $missing = Invoke-WebRequest -Uri "${url}../switch.ps1" -SkipHttpErrorCheck
    if ($missing.StatusCode -eq 200) { throw 'Only the UI files may be served.' }
    Invoke-WebRequest -Uri "${url}api/bye" -Method Post -Body $serverToken -ContentType 'text/plain' | Out-Null
    if (!$server.WaitForExit(15000)) { throw 'The server did not exit after the page said goodbye.' }
    $server = $null
} finally {
    if ($script:Ui.Job -and !$script:Ui.Job.Done) { try { $script:Ui.Job.Process.Kill($true); $script:Ui.Job.Process.Dispose(); Close-SwitchWaitControl $script:Ui.Job.WaitControl } catch { } }
    if ($server -and !$server.HasExited) { try { $server.Kill($true) } catch { } }
    $resolved = (Resolve-Path -LiteralPath $root).Path
    if ((Split-Path $resolved) -ne $base -or !(Split-Path -Leaf $resolved).StartsWith('shadowbot-ui-')) { throw 'Unexpected test path.' }
    Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
}

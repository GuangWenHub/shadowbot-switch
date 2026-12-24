using namespace System.Management.Automation.Host
using namespace System.Globalization

class TerminalHost : PSHost {
    [PSHost] $parent
    [Nullable[int]] $exitCode
    TerminalHost([PSHost] $parent) { $this.parent = $parent }
    [void] SetShouldExit([int] $code) { $this.exitCode = $code }
    [string] get_Name() { return $this.parent.Name }
    [version] get_Version() { return $this.parent.Version }
    [guid] get_InstanceId() { return $this.parent.InstanceId }
    [PSHostUserInterface] get_UI() { return $this.parent.UI }
    [CultureInfo] get_CurrentCulture() { return $this.parent.CurrentCulture }
    [CultureInfo] get_CurrentUICulture() { return $this.parent.CurrentUICulture }
    [void] EnterNestedPrompt() { $this.parent.EnterNestedPrompt() }
    [void] ExitNestedPrompt() { $this.parent.ExitNestedPrompt() }
    [void] NotifyBeginApplication() { $this.parent.NotifyBeginApplication() }
    [void] NotifyEndApplication() { $this.parent.NotifyEndApplication() }
}

[Console]::InputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$terminalHost = [TerminalHost]::new($Host)
$runspace = [runspacefactory]::CreateRunspace($terminalHost)
try {
    $runspace.Open()
    $setup = $runspace.CreatePipeline({
        if ($PSStyle) { $PSStyle.OutputRendering = 'PlainText' }
        # Cmdlets leave LASTEXITCODE untouched. Use it only for a native failure.
        $ExecutionContext.InvokeCommand.PostCommandLookupAction = {
            param($name, $lookup)
            $command = $lookup.Command
            if ($command -is [System.Management.Automation.AliasInfo]) { $command = $command.ResolvedCommand }
            $global:shadowbotNativeCommand = $command.CommandType -in 'Application', 'ExternalScript'
        }
    }.ToString())
    $null = $setup.Invoke()

    # A top-level history pipeline preserves $? after return and runs the script as supplied.
    $pipeline = $runspace.CreatePipeline([Console]::In.ReadToEnd(), $true)
    $pipeline.Commands[0].MergeMyResults('Error', 'Output')
    $pipeline.Commands.Add('Out-Default')
    $null = $pipeline.Invoke()
    if ($null -ne $terminalHost.exitCode) { exit $terminalHost.exitCode }
    $state = $runspace.SessionStateProxy
    if (!$state.GetVariable('?')) {
        $code = $state.GetVariable('LASTEXITCODE')
        if ($code -and $state.GetVariable('shadowbotNativeCommand')) { exit $code }
        exit 1
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.GetBaseException().Message)
    exit 1
} finally {
    $runspace.Dispose()
}

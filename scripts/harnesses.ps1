$script:NpmPackagePattern = '^(?:@[a-z0-9][a-z0-9._~-]*/)?[a-z0-9][a-z0-9._~-]*$'
function Assert-NpmPackageName($Name) {
    if ($Name -isnot [string] -or $Name.Length -gt 214 -or $Name.Contains("`n") -or $Name -cnotmatch $script:NpmPackagePattern) { throw 'npm 包名无效。' }
}

function Get-HarnessRegistry([string]$Project) {
    $names = @{}
    @(Get-ChildItem -LiteralPath (Join-Path $Project 'harnesses') -Directory | ForEach-Object {
        $spec = Get-Content -LiteralPath (Join-Path $_.FullName 'harness.json') -Raw | ConvertFrom-Json
        if ($spec.id -cnotmatch '^[a-z][a-z0-9-]{0,63}$' -or $spec.id -ne $_.Name -or $spec.id -eq 'observe' -or $spec.kind -notin 'managed', 'bundled') { throw 'Invalid harness registration.' }
        if (!$spec.name -or $null -eq $spec.aliases -or $spec.capabilities.skills -isnot [bool] -or $spec.capabilities.mcp -isnot [bool]) { throw 'Invalid harness capabilities or aliases.' }
        if ($spec.capabilities.PSObject.Properties['localTerminal'] -and $spec.capabilities.localTerminal -isnot [bool]) { throw 'Invalid localTerminal capability.' }
        foreach ($name in @($spec.id) + @($spec.aliases)) {
            if ($name -cnotmatch '^[a-z][a-z0-9-]{0,63}$' -or $names.ContainsKey($name)) { throw 'Invalid or duplicate harness name.' }
            $names[$name] = $true
        }
        if ($spec.PSObject.Properties['upstream']) {
            $packages = $spec.upstream.packages
            if ($spec.kind -cne 'managed' -or $spec.upstream.type -cne 'npm-lockstep' -or $packages -isnot [array] -or
                $packages.Count -notin (1..16) -or $packages -cnotcontains $spec.versionPackage) { throw 'Invalid harness upstream registration.' }
            $seen = @{}
            foreach ($package in $packages) {
                Assert-NpmPackageName $package
                if ($seen.ContainsKey($package)) { throw 'Duplicate upstream package.' }
                $seen[$package] = $true
            }
        }
        if ($spec.kind -eq 'managed') {
            foreach ($path in @($spec.adapter, $spec.launch.executable)) {
                if (!$path -or $path -match '[:\\]' -or @($path.Split('/') | Where-Object { $_ -in '', '.', '..' }).Count) { throw 'Invalid harness runtime path.' }
            }
            if ($null -eq $spec.launch.args) { throw 'Missing harness launch arguments.' }
        }
        $spec
    } | Sort-Object @{ Expression = { if ($null -ne $_.menuOrder) { $_.menuOrder } else { 100 } } }, id)
}

function Get-BundledHarness([string]$Project) {
    $bundled = @(Get-HarnessRegistry $Project | Where-Object kind -eq 'bundled')
    if ($bundled.Count -ne 1) { throw 'Exactly one bundled harness must be registered.' }
    $bundled[0]
}

function Get-Harness([string]$Project, [string]$Name) {
    $registry = @(Get-HarnessRegistry $Project)
    $found = @($registry | Where-Object { $_.id -eq $Name -or $_.aliases -contains $Name })
    if ($found.Count -ne 1) { throw "未知 harness：$Name。可用：$(($registry.id) -join ', ')" }
    $found[0]
}

function Get-SelectedHarness([string]$State, [string]$Project = (Split-Path $State)) {
    $path = Join-Path $State 'backend.json'
    if (!(Test-Path -LiteralPath $path)) { return (Get-BundledHarness $Project).id }
    $selected = (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).mode
    if ($selected -eq 'observe') { return (Get-BundledHarness $Project).id }
    $selected
}

function Add-LegacyManifestFields($Release) {
    # A retained old Pi service reads these fields itself to locate schema.sql.
    # Keep them until that legacy record is replaced by a new adapter release.
    $legacyPi = $Release.harnesses.pi
    if ($legacyPi -and $legacyPi.legacy) {
        $Release.runtimeRelease = $legacyPi.release
        $Release.piVersion = $legacyPi.version
    }
    $Release
}

function ConvertTo-HarnessInstallation($Install) {
    if (!$Install -or $Install.runtime) { return $Install }
    # Legacy metadata is translated once; all new writes use the neutral format.
    $copy = $Install | ConvertTo-Json -Depth 16 | ConvertFrom-Json -AsHashtable
    if ($Install.runtimeRelease -and $Install.piVersion) {
        $copy.runtime = @{ harness = 'pi'; release = $Install.runtimeRelease }
        $copy.harnesses = @{ pi = @{ release = $Install.runtimeRelease; version = $Install.piVersion; adapter = 'adapters/pi/index.js'; launch = @{ executable = 'node.exe'; args = @('{runtime}/service/main.js') }; capabilities = @{ skills = $true; mcp = $true } } }
        # A legacy release does not contain the new adapter module. It may be reused
        # for launch, but is rebuilt before being used by the new control service.
        $copy.harnesses.pi.legacy = $true
    }
    $copy
}

function Get-InstallationRuntime($State, $Install, [string]$Harness) {
    $record = if ($Harness -and $Install.harnesses) { $Install.harnesses[$Harness] } else { $null }
    if ($record) { return Get-ReleasePath $State $record.release '' $Harness }
    if ($Install.runtime) { return Get-ReleasePath $State $Install.runtime.release '' $Install.runtime.harness }
    Get-ReleasePath $State $Install.runtimeRelease $Install.piVersion
}

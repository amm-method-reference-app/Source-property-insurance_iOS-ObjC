<#
.SYNOPSIS
  Read-only report of what this host can and cannot do for the Objective-C property-insurance project.

.DESCRIPTION
  Does not start, stop, install or modify anything. It only runs "node --version" and a one-line
  node:sqlite probe, looks for Apple toolchain commands, and reads free disk space.

  Usage: powershell -File scripts\check-env.ps1
  Exit code: 0 when Node and node:sqlite work (the Node tooling can run), 1 otherwise.
  The absence of xcodebuild/clang/sw_vers is expected on Windows and does not change the exit code.
#>
Set-StrictMode -Version 2
$ErrorActionPreference = 'Continue'

$root = Split-Path -Parent $PSScriptRoot
$nodeOk = $false
$sqliteOk = $false

Write-Output '== Environment report (read-only) =='
Write-Output ("Host:        {0} | PowerShell {1}" -f [System.Environment]::OSVersion.VersionString, $PSVersionTable.PSVersion)
Write-Output ("Project dir: {0}" -f $root)
Write-Output ''

Write-Output '-- Node.js --'
$node = Get-Command node -ErrorAction SilentlyContinue
if ($null -eq $node) {
    Write-Output 'node:          NOT FOUND on PATH (the scripts in scripts\ cannot run)'
} else {
    $nodeVersion = (& node --version) | Select-Object -First 1
    $nodeOk = $true
    Write-Output ("node:          {0} ({1})" -f $nodeVersion, $node.Source)
    $probe = "try { const { DatabaseSync } = require('node:sqlite'); const d = new DatabaseSync(':memory:'); const v = d.prepare('select sqlite_version() v').get().v; d.close(); console.log('OK sqlite ' + v); } catch (e) { console.log('FAIL ' + e.message); }"
    $probeOut = (& node --no-warnings -e $probe) | Select-Object -First 1
    if ($probeOut -like 'OK*') {
        $sqliteOk = $true
        Write-Output ("node:sqlite:   loads ({0})" -f $probeOut)
    } else {
        Write-Output ("node:sqlite:   does NOT load ({0}); schema-tests.js and db-check.js need Node 22.5+ " -f $probeOut)
    }
}
Write-Output ''

Write-Output '-- Apple toolchain (expected missing on Windows) --'
foreach ($tool in @('xcodebuild', 'xcrun', 'clang', 'sw_vers', 'swift')) {
    $cmd = Get-Command $tool -ErrorAction SilentlyContinue
    if ($null -eq $cmd) {
        Write-Output ("{0,-13} not found" -f ($tool + ':'))
    } else {
        Write-Output ("{0,-13} found at {1}" -f ($tool + ':'), $cmd.Source)
    }
}
Write-Output ''

Write-Output '-- Disk space --'
$drive = (Split-Path -Qualifier $root).TrimEnd(':')
$psd = Get-PSDrive -Name $drive -ErrorAction SilentlyContinue
if ($null -eq $psd) {
    Write-Output ("drive {0}:      not available" -f $drive)
} else {
    $freeGb = [math]::Round($psd.Free / 1GB, 1)
    $totalGb = [math]::Round(($psd.Free + $psd.Used) / 1GB, 1)
    Write-Output ("drive {0}:      {1} GB free of {2} GB" -f $drive, $freeGb, $totalGb)
}
Write-Output ''

Write-Output '-- Project files (presence only) --'
foreach ($rel in @('Resources\schema.sql', 'Resources\seed.sql', 'Resources\Info.plist', 'Resources\app.config.plist',
                   'project\PropertyInsurance.xcodeproj\project.pbxproj', 'scripts\out\demo-credentials.txt')) {
    $state = if (Test-Path -LiteralPath (Join-Path $root $rel)) { 'present' } else { 'missing' }
    Write-Output ("{0,-52} {1}" -f $rel, $state)
}
Write-Output ''

Write-Output '== Summary =='
Write-Output ("Node tooling (seed, db-check, schema-tests, static-check, loc, gen-xcodeproj): {0}" -f $(if ($nodeOk -and $sqliteOk) { 'can run on this host' } else { 'CANNOT fully run on this host' }))
Write-Output 'iOS build: Not run on this host. There is no Xcode, no iOS SDK and no simulator here, so the Objective-C code and the generated Xcode project were never compiled, linked or launched, and XCTest never ran.'
Write-Output 'What was executed instead: SQL against SQLite via Node, plus static text analysis. That does not prove the app builds.'

if ($nodeOk -and $sqliteOk) { exit 0 } else { exit 1 }

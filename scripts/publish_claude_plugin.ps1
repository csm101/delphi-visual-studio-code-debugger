# Puts what build_claude_plugin.ps1 assembled into the plugin's repository, as
# one commit. Whoever installed the plugin gets it as an update when the version
# in the extension's package.json has changed.
#
#   -Push   without it the commit is made in dist\claude-plugin-repo and stays there
[CmdletBinding()]
param(
  [switch]$Push,
  [string]$Repository = 'https://github.com/csm101/delphi-debugger-profiler-for-claude.git')

$ErrorActionPreference = 'Stop'
$repo    = Split-Path $PSScriptRoot -Parent
$plugin  = Join-Path $repo 'dist\claude-plugin'
$clone   = Join-Path $repo 'dist\claude-plugin-repo'
if (-not (Test-Path (Join-Path $plugin 'server\DelphiDebuggerMcp.exe'))) { throw 'Run build_claude_plugin.bat first.' }
$version = (Get-Content -Raw (Join-Path $plugin '.claude-plugin\plugin.json') | ConvertFrom-Json).version

function Invoke-Git {
  & git -C $clone @args
  if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed." }
}

if (Test-Path $clone) { Remove-Item $clone -Recurse -Force -Confirm:$false }
& git clone --quiet --depth 1 $Repository $clone
if ($LASTEXITCODE -ne 0) { throw "Cannot clone $Repository." }

Get-ChildItem $clone -Force | Where-Object Name -ne '.git' | Remove-Item -Recurse -Force -Confirm:$false
Copy-Item (Join-Path $plugin '*') $clone -Recurse -Force
Invoke-Git add --all
& git -C $clone diff --cached --quiet
if ($LASTEXITCODE -eq 0) { 'Nothing changed.'; return }
Invoke-Git commit --quiet -m "Version $version"
if ($Push) { Invoke-Git push --quiet origin HEAD:main; "Published version $version." }
else       { "Version $version is committed in $clone, not pushed (-Push)." }

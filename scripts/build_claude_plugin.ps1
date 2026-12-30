# Assembles the Claude Code plugin: the MCP server, its libraries and the skills.
#
# Output: dist\claude-plugin\, the content of the plugin's own repository
# (csm101/delphi-debugger-profiler-for-claude):
#
#   .claude-plugin\plugin.json   (version from the extension's package.json)
#   skills\...
#   server\DelphiDebuggerMcp.exe, DelphiProfRt*.dll, Zydis.dll
#
# The catalog that lists it, the marketplace "mca-software", is a repository of
# its own (csm101/claude-plugins) and does not change with a release.
#
# To try it:  claude --plugin-dir <that folder>
#
# Nothing is published from here: see publish_claude_plugin.ps1.
#
#   -SkipBuild   take the MCP server as it is in MCPDebugger\Win64\Debug
[CmdletBinding()]
param([switch]$SkipBuild)

$ErrorActionPreference = 'Stop'
$repo   = Split-Path $PSScriptRoot -Parent
$plugin = Join-Path $repo 'dist\claude-plugin'
$server = Join-Path $repo 'MCPDebugger\Win64\Debug'
$zydis  = Join-Path $repo 'ThirdParty\Zydis'

if (-not $SkipBuild) {
  & cmd /c (Join-Path $PSScriptRoot 'build_mcp.bat')
  if ($LASTEXITCODE -ne 0) { throw 'build_mcp.bat failed.' }
}

if (Test-Path $plugin) { Remove-Item $plugin -Recurse -Force -Confirm:$false }
New-Item -ItemType Directory -Force (Join-Path $plugin 'server') | Out-Null

Copy-Item (Join-Path $repo 'plugin\*') $plugin -Recurse -Force
Copy-Item (Join-Path $repo 'LICENSE') $plugin
foreach ($file in 'DelphiDebuggerMcp.exe', 'DelphiProfRt64.dll', 'DelphiProfRt32.dll') {
  Copy-Item (Join-Path $server $file) (Join-Path $plugin 'server')
}
Copy-Item (Join-Path $zydis 'bin\x64\Zydis.dll') (Join-Path $plugin 'server')
Copy-Item (Join-Path $zydis 'LICENSE') (Join-Path $plugin 'server\Zydis-LICENSE.txt')

# One source of truth for the version: the extension's manifest.
$version  = (Get-Content -Raw (Join-Path $repo 'install\mca-software.delphi-debugger\package.json') | ConvertFrom-Json).version
$manifest = Join-Path $plugin '.claude-plugin\plugin.json'
$json     = Get-Content -Raw $manifest | ConvertFrom-Json
$json | Add-Member -NotePropertyName version -NotePropertyValue $version -Force
[IO.File]::WriteAllText($manifest, ($json | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))

$size = (Get-ChildItem $plugin -Recurse -File | Measure-Object Length -Sum).Sum / 1MB
'Built {0} (version {1}, {2:N1} MB)' -f $plugin, $version, $size

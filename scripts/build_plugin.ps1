# Assembles the Claude Code plugin: the MCP server, its libraries and the skills.
#
# Output: dist\claude-plugin\, a complete plugin marketplace with one plugin:
#
#   .claude-plugin\marketplace.json
#   delphi-debugger\.claude-plugin\plugin.json   (version from the extension's package.json)
#   delphi-debugger\skills\...
#   delphi-debugger\server\DelphiDebuggerMcp.exe, DelphiProfRt*.dll, Zydis.dll
#
# To try it:  claude plugin marketplace add <that folder>
#             claude plugin install delphi-debugger@mca-software
#
# Nothing is published from here.
#
#   -SkipBuild   take the MCP server as it is in MCPDebugger\Win64\Debug
[CmdletBinding()]
param([switch]$SkipBuild)

$ErrorActionPreference = 'Stop'
$repo   = Split-Path $PSScriptRoot -Parent
$output = Join-Path $repo 'dist\claude-plugin'
$plugin = Join-Path $output 'delphi-debugger'
$server = Join-Path $repo 'MCPDebugger\Win64\Debug'
$zydis  = Join-Path $repo 'ThirdParty\Zydis'

if (-not $SkipBuild) {
  & cmd /c (Join-Path $PSScriptRoot 'build_mcp.bat')
  if ($LASTEXITCODE -ne 0) { throw 'build_mcp.bat failed.' }
}

if (Test-Path $output) { Remove-Item $output -Recurse -Force -Confirm:$false }
New-Item -ItemType Directory -Force (Join-Path $output '.claude-plugin'), (Join-Path $plugin 'server') | Out-Null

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
$utf8 = New-Object System.Text.UTF8Encoding($false)
[IO.File]::WriteAllText($manifest, ($json | ConvertTo-Json -Depth 10), $utf8)

$marketplace = [ordered]@{
  name    = 'mca-software'
  description = 'Tools for Delphi developers by MCA Software.'
  owner   = @{ name = $json.author.name }
  plugins = @([ordered]@{ name = $json.name; source = './delphi-debugger'; description = $json.description })
}
[IO.File]::WriteAllText((Join-Path $output '.claude-plugin\marketplace.json'), ($marketplace | ConvertTo-Json -Depth 10), $utf8)

$size = (Get-ChildItem $output -Recurse -File | Measure-Object Length -Sum).Sum / 1MB
'Built {0} (version {1}, {2:N1} MB)' -f $output, $version, $size

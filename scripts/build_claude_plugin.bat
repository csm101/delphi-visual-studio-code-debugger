@echo off
rem Assembles the Claude Code plugin into dist\claude-plugin; see build_claude_plugin.ps1.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0build_claude_plugin.ps1" %*
exit /b %ERRORLEVEL%

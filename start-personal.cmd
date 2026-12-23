@echo off
rem RayBan Claude with a separate (personal) Claude account profile
set CLAUDE_CONFIG_DIR=%USERPROFILE%\.claude-raybanclaude
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start.ps1" %*


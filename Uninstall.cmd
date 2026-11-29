@echo off
rem Claude Accounts - remove the app's slots, state and device token.
rem Claude Desktop and your own login are not touched.
rem Headless: Uninstall.cmd -Quiet -Yes   (arguments are forwarded as given)
setlocal
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%PS%" set "PS=powershell.exe"
rem No `start`: its own success would be reported instead of the uninstaller's
rem exit code, so a failed removal looked like a clean one to a script or a
rem shortcut wrapper.
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0src\uninstall.ps1" %*
set "CODE=%ERRORLEVEL%"
exit /b %CODE%

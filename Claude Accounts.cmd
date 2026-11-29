@echo off
rem Claude Accounts - the only file to run.
rem No installer: the portable folder is signed script-by-script. This .cmd
rem verifies EVERY src\*.ps1 against the project certificate thumbprint, then
rem uses AllSigned when they all pass and the documented Bypass fallback when
rem they do not. A bad secondary script used to fail silently in the hidden
rem window; now the failing file is printed and the console pauses first.
rem
rem verify.ps1 separates a soft failure (exit 3: every file carries the
rem expected signature, but the certificate is not trusted on this PC yet) from
rem a hard failure (exit 2: missing/changed/foreign/unreadable signature).
rem Soft starts with one friendly line and no pause; hard names the files and
rem pauses before the Bypass fallback.
setlocal
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%PS%" set "PS=powershell.exe"
set "APP_DIR=%~dp0"
rem A trailing backslash before the closing quote escapes it when Windows
rem parses the command line, so keep the folder path bare.
if "%APP_DIR:~-1%"=="\" set "APP_DIR=%APP_DIR:~0,-1%"
set "APP=%APP_DIR%\src\manager.ps1"
set "VERIFY=%APP_DIR%\src\verify.ps1"
rem Signer thumbprint of the project certificate (see TRUST.md). A different
rem trusted certificate must not satisfy the check.
set "SIGN_THUMB=CED92322F9447CB227BCDFF3BCC85E2AE9CF87BF"
rem An empty pin is not "any trusted signer": refuse before a foreign but trusted
rem certificate can satisfy the check.
if "%SIGN_THUMB%"=="" (
  echo Claude Accounts: no signer thumbprint is pinned in this launcher.
  exit /b 2
)
set "CHECK_ONLY="
if /i "%~1"=="/check" set "CHECK_ONLY=-CheckOnly"
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%VERIFY%" -Root "%APP_DIR%" -ExpectedThumbprint "%SIGN_THUMB%" %CHECK_ONLY%
set "CHECK=%ERRORLEVEL%"
rem /check: verification only, no pause, no window (used by tools/app-test.mjs).
rem It returns 0 all trusted, 3 signed but untrusted, 2 anything else.
if /i "%~1"=="/check" exit /b %CHECK%
if "%CHECK%"=="0" goto signed
if "%CHECK%"=="3" goto untrusted
goto fallback

:signed
start "" "%PS%" -NoProfile -ExecutionPolicy AllSigned -WindowStyle Hidden -File "%APP%"
exit /b 0

:untrusted
echo Claude Accounts: the release is signed correctly but its certificate is not trusted on this PC yet; starting normally ^(import code-signing.cer once to enable the checks^).
start "" "%PS%" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%APP%"
exit /b 0

:fallback
echo.
echo Claude Accounts: the project signature check failed for the file^(s^) listed above.
echo The certificate is not trusted on this PC or a file was changed after signing.
echo Import code-signing.cer once to enable the signature checks; launching anyway.
echo.
pause
start "" "%PS%" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%APP%"
exit /b 0

@echo off
setlocal EnableExtensions DisableDelayedExpansion

if not defined APPDATA (
  >&2 echo error: APPDATA is not set.
  exit /b 1
)

for %%I in ("%~dp0.") do set "REX_SOURCE=%%~fI"
set "REX_TARGET=%APPDATA%\rex"

if not exist "%REX_SOURCE%\windows.lua" (
  >&2 echo error: Windows Rex config not found at "%REX_SOURCE%\windows.lua".
  exit /b 1
)

rem Link the common entry point, keybindings, and Windows-specific Lua module.
if not exist "%REX_TARGET%" (
  mklink /J "%REX_TARGET%" "%REX_SOURCE%"
  if not errorlevel 1 exit /b 0
  >&2 echo error: Could not create the Rex config junction.
  exit /b 1
)

rem Accept only a junction to this checkout. Never replace existing config.
powershell.exe -NoLogo -NoProfile -NonInteractive -Command "$item = Get-Item -LiteralPath $env:REX_TARGET -Force -ErrorAction SilentlyContinue; if ($item.LinkType -eq 'Junction' -and $item.Target -contains $env:REX_SOURCE) { exit 0 }; exit 1"
if not errorlevel 1 exit /b 0

>&2 echo error: "%REX_TARGET%" already exists.
>&2 echo Save any Windows-specific Lua settings in "%REX_SOURCE%\windows.lua", then move the old config aside.
exit /b 1

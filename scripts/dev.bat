@echo off
chcp 65001 >nul
setlocal
set PY=<SDK_ROOT>\python\python.exe

if not exist "%PY%" (
  echo [x] 找不到 Python: %PY%
  pause
  exit /b 1
)

"%PY%" "%~dp0dev.py" %*
if errorlevel 1 (
  echo.
  pause
) else (
  timeout /t 3 >nul
)
endlocal

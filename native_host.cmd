@echo off
if exist "%~dp0native_host.exe" (
  "%~dp0native_host.exe"
  exit /b %errorlevel%
)
if exist "%SystemRoot%\Microsoft.NET\Framework64\v4.0.30319\csc.exe" if exist "%~dp0native_host.cs" (
  "%SystemRoot%\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /optimize+ /target:exe /r:System.Web.Extensions.dll /out:"%~dp0native_host.exe" "%~dp0native_host.cs" >nul 2>nul
  if exist "%~dp0native_host.exe" (
    "%~dp0native_host.exe"
    exit /b %errorlevel%
  )
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0native_host.ps1"

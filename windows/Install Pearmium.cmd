@echo off
rem Installs Pearmium into Program Files and sets up its updater.
rem Windows asks for administrator rights.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0updater\install.ps1"

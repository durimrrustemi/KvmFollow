@echo off
rem Starts KvmFollow hidden in the tray.
start "" powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0KvmFollow.ps1"

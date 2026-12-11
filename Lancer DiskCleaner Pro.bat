@echo off
rem Lance DiskCleaner Pro (demande automatiquement les droits administrateur)
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0DiskCleanerPro.ps1"

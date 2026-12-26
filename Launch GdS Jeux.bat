@echo off
title GDS Jeux - Gestionnaire de serveurs de jeu
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -sta -File "%~dp0GdSJeux.ps1"
if errorlevel 1 pause

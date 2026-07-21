@echo off
title Javillo's POS v2 Setup
echo Starting Javillo's POS v2 Environment Setup...
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install_python.ps1"
pause

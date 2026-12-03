@echo off
setlocal
title Seoul S3 recovery - Seoul
echo Select an S3 backup and preview first. Existing DBs block recreation.
echo DB-only recovery requires existing network, EKS and bastion.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0restore-from-s3.ps1" -Interactive
set "taskExit=%errorlevel%"
pause
exit /b %taskExit%

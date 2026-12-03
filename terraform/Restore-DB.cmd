@echo off
setlocal
title Seoul S3 recovery - DB
echo Latest App+Auth+MLflow backup is selected automatically. Preview first.
echo Existing DBs block recreation. Retained passwords are reused.
echo DB-only recovery requires existing network, EKS and bastion.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0restore-from-s3.ps1" -Interactive -RdsOnly
set "taskExit=%errorlevel%"
pause
exit /b %taskExit%

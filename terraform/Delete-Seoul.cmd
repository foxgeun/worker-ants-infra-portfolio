@echo off
setlocal
title Delete Seoul base infrastructure
echo Target: team account 123456789012 / Seoul / worker-ants-dev
echo Scope: Bastion - EKS - Network. DB resources and DB state are never modified.
echo Clean live VPC dependencies manually: DB connections, PVCs, load balancers and dynamic nodes.
echo This script checks prerequisites and asks for DELETE before applying saved plans.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0destroy-all.ps1"
set "taskExit=%errorlevel%"
echo.
if "%taskExit%"=="0" (echo FINISHED. See result above. ECR and S3 stores are outside this deletion scope.) else (echo STOPPED. Fix the reported prerequisite or error before retrying.)
pause
exit /b %taskExit%

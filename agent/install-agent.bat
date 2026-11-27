@echo off
setlocal EnableDelayedExpansion

:: 1. Comprobar privilegios de Administrador
net session >nul 2>&1
if %errorLevel% neq 0 (
    echo [ERROR] Este script requiere privilegios de Administrador.
    echo Por favor, haz clic derecho y selecciona "Ejecutar como administrador".
    pause
    exit /b 1
)

set "SCRIPT_DIR=%~dp0"
if "%SCRIPT_DIR:~-1%"=="\" set "SCRIPT_DIR=%SCRIPT_DIR:~0,-1%"
set "TARGET_DIR=C:\Madisa\Telemetry"
set "EXE_FILE=%SCRIPT_DIR%\dist\MadisaTelemetryAgent.exe"
if not exist "%EXE_FILE%" set "EXE_FILE=%SCRIPT_DIR%\MadisaTelemetryAgent.exe"
set "PS_SCRIPT=%SCRIPT_DIR%\agent-snapshot.ps1"

echo ======================================================
echo    INSTALADOR MADISA TELEMETRY AGENT v2.0.0
echo ======================================================

if exist "%EXE_FILE%" (
    echo [*] Instalando desde ejecutable autónomo: %EXE_FILE%
    if not exist "%TARGET_DIR%" mkdir "%TARGET_DIR%"
    if exist "%SCRIPT_DIR%\config.json" if not exist "%TARGET_DIR%\config.json" (
        copy /Y "%SCRIPT_DIR%\config.json" "%TARGET_DIR%\config.json" >nul
    )
    "%EXE_FILE%" -Install -Silent -OutputDir "%TARGET_DIR%"
    if %errorLevel% neq 0 (
        echo [ERROR] Fallo durante la instalación del ejecutable.
        pause
        exit /b 1
    )
    echo [OK] Agente v2 instalado en %TARGET_DIR%.
    timeout /t 4 >nul
    exit /b 0
)

if not exist "%PS_SCRIPT%" (
    echo [ERROR] No se encuentra ni MadisaTelemetryAgent.exe ni agent-snapshot.ps1
    pause
    exit /b 1
)

echo [*] Instalando en modo script PowerShell en %TARGET_DIR%...
if not exist "%TARGET_DIR%" mkdir "%TARGET_DIR%"
copy /Y "%PS_SCRIPT%" "%TARGET_DIR%\agent-snapshot.ps1" >nul
if exist "%SCRIPT_DIR%\config.json" if not exist "%TARGET_DIR%\config.json" (
    copy /Y "%SCRIPT_DIR%\config.json" "%TARGET_DIR%\config.json" >nul
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -NonInteractive -File "%TARGET_DIR%\agent-snapshot.ps1" -Install -Silent -OutputDir "%TARGET_DIR%"
if %errorLevel% neq 0 (
    echo [ERROR] Fallo instalando el agente PowerShell.
    pause
    exit /b 1
)

echo.
echo ======================================================
echo [OK] Agente v2 instalado y configurado correctamente.
echo La telemetria se enviara cada 5 minutos de forma continua.
echo ======================================================
timeout /t 4 >nul
exit /b 0

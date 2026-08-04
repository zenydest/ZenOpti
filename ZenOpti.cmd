@echo off
setlocal enabledelayedexpansion
cd /d "%~dp0"

rem ===========================================================================
rem  ZenOpti - lanzador
rem  Resuelve los tres motivos por los que la ventana se cierra sin decir nada
rem  al copiar la carpeta a otra maquina:
rem    1. Directiva de ejecucion restringida  -> -ExecutionPolicy Bypass
rem    2. Archivos marcados como "de otro equipo" (Mark of the Web) -> Unblock
rem    3. La ventana se cierra al terminar y se lleva el error -> pause al final
rem ===========================================================================

echo.
echo   ZenOpti - preparando...
echo.

rem --- Que exista PowerShell -------------------------------------------------
where powershell.exe >nul 2>&1
if errorlevel 1 (
    echo   ERROR: no se encontro powershell.exe en el PATH.
    echo   ZenOpti necesita Windows PowerShell 5.1.
    echo.
    pause
    exit /b 1
)

rem --- Que estemos en la carpeta correcta ------------------------------------
if not exist "%~dp0ZenOpti.ps1" (
    echo   ERROR: no se encontro ZenOpti.ps1 junto a este lanzador.
    echo   Carpeta actual: %~dp0
    echo.
    pause
    exit /b 1
)
if not exist "%~dp0modules" (
    echo   ERROR: falta la carpeta "modules".
    echo   La copia quedo incompleta: copia la carpeta ZenOpti entera.
    echo.
    pause
    exit /b 1
)

rem --- Desbloquear archivos copiados de otra maquina --------------------------
echo   Desbloqueando archivos copiados...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command ^
    "Get-ChildItem -LiteralPath '%~dp0' -Recurse -File -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue"

rem --- Arrancar ---------------------------------------------------------------
echo   Iniciando ZenOpti...
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0ZenOpti.ps1"
set ZENEXIT=%errorlevel%

echo.
if not "%ZENEXIT%"=="0" (
    echo   ---------------------------------------------------------
    echo    ZenOpti termino con codigo %ZENEXIT%
    echo    Si arriba hay un error, copialo entero para reportarlo.
    echo   ---------------------------------------------------------
)

echo   Ventana en pausa a proposito: no se cierra sola para que puedas
echo   leer cualquier mensaje.
echo.
pause

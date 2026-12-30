@echo off
setlocal
cd /d "%~dp0"
if "%~1"=="" (
    python "%~dp0loader\build_loader.py" --uninstall
) else (
    python "%~dp0loader\build_loader.py" --uninstall --game-data "%~1"
)
exit /b %errorlevel%

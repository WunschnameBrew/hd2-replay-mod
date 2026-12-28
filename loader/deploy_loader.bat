@echo off
setlocal
cd /d "%~dp0"
if "%~1"=="" (
    python "%~dp0build_loader.py" --deploy
) else (
    python "%~dp0build_loader.py" --deploy --game-data "%~1"
)
exit /b %errorlevel%

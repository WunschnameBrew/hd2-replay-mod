@echo off
setlocal
cd /d "%~dp0"
python "%~dp0builder\build_ingame_replay_pack.py" %*
set "RC=%errorlevel%"
echo.
pause
exit /b %RC%

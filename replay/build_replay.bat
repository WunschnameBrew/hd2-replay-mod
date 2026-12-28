@echo off
setlocal
cd /d "%~dp0"
python "%~dp0build_ingame_replay_pack.py" %*
exit /b %errorlevel%

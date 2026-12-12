@echo off
call "%~dp0start.cmd" --init-db
exit /b %errorlevel%

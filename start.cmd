@echo off
setlocal
cd /d "%~dp0" || exit /b 1
set "PY=.venv\Scripts\python.exe"
if not exist "%PY%" (
    python -m venv .venv
    if errorlevel 1 goto failed
)
"%PY%" -B -c "import flask, pyodbc, apscheduler, qrcode, waitress" >nul 2>&1
if errorlevel 1 (
    "%PY%" -B -m pip install --disable-pip-version-check --no-index --find-links .packages -r requirements.txt
    if errorlevel 1 goto failed
)
"%PY%" -B -X utf8 app\app.py %*
if errorlevel 1 goto failed
if /i "%~1"=="--init-db" pause
exit /b 0

:failed
pause
exit /b 1

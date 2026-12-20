@echo off
chcp 65001 >nul
setlocal EnableExtensions
cd /d "%~dp0"

set "PY_EXE="
set "PY_ARGS="

py -3 -c "import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)" >nul 2>nul
if not errorlevel 1 (
  set "PY_EXE=py"
  set "PY_ARGS=-3"
)

if not defined PY_EXE (
  python -c "import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)" >nul 2>nul
  if not errorlevel 1 set "PY_EXE=python"
)

if not defined PY_EXE (
  if exist "%USERPROFILE%\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe" (
    set "PY_EXE=%USERPROFILE%\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe"
  )
)

if not defined PY_EXE (
  for /d %%D in ("%LOCALAPPDATA%\Programs\Python\Python3*") do (
    if exist "%%D\python.exe" set "PY_EXE=%%D\python.exe"
  )
)

if not defined PY_EXE (
  echo.
  echo 未找到 Python 3.8 或更高版本，请先安装 Python: https://www.python.org/downloads/
  echo 安装时请勾选 "Add python.exe to PATH"。
  echo.
  pause
  exit /b 1
)

echo 使用 Python: "%PY_EXE%"
echo 默认端口 8000，文件保存到 uploads 目录。可以用参数覆盖，例如：
echo   start-server.bat --port 9000 --token 你的令牌
echo.
"%PY_EXE%" %PY_ARGS% "%~dp0server\server.py" --host 0.0.0.0 --port 8000 --dir "%~dp0uploads" %*
set "EXIT_CODE=%ERRORLEVEL%"

echo.
echo 服务器已退出 (exit code %EXIT_CODE%)。
pause
exit /b %EXIT_CODE%

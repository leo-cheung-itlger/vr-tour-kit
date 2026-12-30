@echo off
setlocal
cd /d "%~dp0"
if not defined VSCMD_ARG_TGT_ARCH call "%ProgramFiles(x86)%\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat" >nul
if /i not "%VSCMD_ARG_TGT_ARCH%"=="x64" exit /b 1
set "target=session"
if /i "%~1"=="pixels" set "target=pixels"
if /i "%~1"=="comfort" (
    cl /nologo /std:c++17 /EHsc /utf-8 /MT /O2 comfort.cpp /Fo:"%TEMP%\vrpair-comfort-%RANDOM%.obj" /Fe:comfort.exe /link /Brepro user32.lib
) else (
    cl /nologo /std:c++17 /EHsc /utf-8 /MT vrpair.cpp /Fo:"%TEMP%\vrpair-%target%-%RANDOM%.obj" /Fe:%target%.exe /link /Brepro d3d11.lib dxgi.lib
)
exit /b %errorlevel%

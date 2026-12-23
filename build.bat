@echo off
rem Usage: build.bat [run ^| test ^| debug ^| setup]
setlocal
cd /d "%~dp0"

if not defined ODIN for /f "delims=" %%I in ('where odin.exe 2^>nul') do if not defined ODIN set "ODIN=%%I"
if not defined ODIN if exist "C:\tools\odin\dist\odin.exe" set "ODIN=C:\tools\odin\dist\odin.exe"
if not defined ODIN echo Odin was not found. Add it to PATH or set ODIN to the full path of odin.exe. & exit /b 1

rem Odin locates MSVC through the Visual Studio setup registry, which can be
rem incomplete, so load the compiler environment explicitly when it is missing.
if defined VCToolsInstallDir goto :ready
for %%R in ("%ProgramFiles%" "%ProgramFiles(x86)%") do for %%E in (Enterprise Professional Community BuildTools) do (
  if not defined VCVARS if exist "%%~R\Microsoft Visual Studio\2022\%%E\VC\Auxiliary\Build\vcvars64.bat" set "VCVARS=%%~R\Microsoft Visual Studio\2022\%%E\VC\Auxiliary\Build\vcvars64.bat"
)
if defined VCVARS call "%VCVARS%" >nul 2>nul

:ready
if not exist build mkdir build
if "%~1"=="test" goto :test

rem The small C++ runtime goes into the exe, because a fresh Windows has no VCRUNTIME140.dll.
rem The rest of the C library is part of Windows since version 10.
rem States and programs of 512 bands live on the stack, and the usual 1 MB was more than half used.
set LINK_FLAGS=-extra-linker-flags:"/STACK:4194304 /NODEFAULTLIB:msvcrt.lib /NODEFAULTLIB:vcruntime.lib /NODEFAULTLIB:libucrt.lib libcmt.lib libvcruntime.lib ucrt.lib"
if "%~1"=="debug" "%ODIN%" build src -out:build\eq-debug.exe -resource:src\eq.rc -debug -vet -strict-style -extra-linker-flags:"/STACK:4194304" & exit /b
"%ODIN%" build src -out:build\eq.exe -resource:src\eq.rc -o:speed -subsystem:windows -vet -strict-style %LINK_FLAGS% || exit /b 1
if "%~1"=="setup" "%ODIN%" build src -out:build\odin-eq-setup.exe -resource:src\setup.rc -define:INSTALLER=true -o:speed -subsystem:windows -vet -strict-style %LINK_FLAGS% || exit /b 1
if "%~1"=="run" start "" build\eq.exe
exit /b 0

:test
"%ODIN%" test src\dsp -out:build\dsp-test.exe -vet -strict-style || exit /b 1
"%ODIN%" test src\remote -out:build\remote-test.exe -vet -strict-style || exit /b 1
"%ODIN%" test src\vst3 -out:build\vst3-test.exe -vet -strict-style || exit /b 1
"%ODIN%" test src\audio -out:build\audio-test.exe -vet -strict-style || exit /b 1
exit /b 0

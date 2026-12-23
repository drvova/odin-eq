@echo off
rem Tests the driver's core in user mode, then builds, analyzes and checks the
rem package in build\driver. It neither signs nor installs anything.
setlocal
cd /d "%~dp0"

if defined VCToolsInstallDir goto :ready
for %%R in ("%ProgramFiles%" "%ProgramFiles(x86)%") do for %%E in (Enterprise Professional Community BuildTools) do (
  if not defined VCVARS if exist "%%~R\Microsoft Visual Studio\2022\%%E\VC\Auxiliary\Build\vcvars64.bat" set "VCVARS=%%~R\Microsoft Visual Studio\2022\%%E\VC\Auxiliary\Build\vcvars64.bat"
)
if not defined VCVARS echo The Visual Studio 2022 C++ build tools were not found. & exit /b 1
call "%VCVARS%" >nul

:ready
set "KIT=%ProgramFiles(x86)%\Windows Kits\10"
set WDK=
for /f "delims=" %%V in ('dir /b /ad /on "%KIT%\Include"') do if exist "%KIT%\Include\%%V\km\portcls.h" set "WDK=%%V"
if not defined WDK echo The Windows Driver Kit was not found. & exit /b 1

set "OBJ=..\build\driver-obj"
set "OUT=..\build\driver"
if not exist "%OBJ%" mkdir "%OBJ%"
if not exist "%OUT%" mkdir "%OUT%"

cl /nologo /std:c++17 /O2 /W4 /WX /EHsc test.cpp /Fo"%OBJ%\\" /Fe"%OBJ%\test.exe" || exit /b 1
"%OBJ%\test.exe" || exit /b 1

rem NTDDI 0x0A000008 is Windows 10 2004, the oldest version odineq.inf accepts.
set DEFINES=/D_AMD64_ /DAMD64 /D_WIN64 /D_WIN32_WINNT=0x0A00 /DWINVER=0x0A00 /DNTDDI_VERSION=0x0A000008 /DNDEBUG
set INCLUDES=/X /I"%KIT%\Include\%WDK%\km" /I"%KIT%\Include\%WDK%\km\crt" /I"%KIT%\Include\%WDK%\shared"
cl /nologo /c /kernel /std:c++17 /O2 /Oi /Zi /GS /guard:cf /Qspectre /Gy /Zp8 /W4 /WX /external:W0 /external:I"%KIT%\Include" /analyze /analyze:external- %DEFINES% %INCLUDES% driver.cpp /Fo"%OBJ%\driver.obj" /Fd"%OBJ%\driver.pdb" || exit /b 1

link /nologo /WX /DRIVER /KERNEL /SUBSYSTEM:NATIVE,10.00 /ENTRY:GsDriverEntry /MACHINE:X64 /NODEFAULTLIB /DYNAMICBASE /NXCOMPAT /GUARD:CF /OPT:REF /OPT:ICF /RELEASE /DEBUG ^
  /LIBPATH:"%KIT%\Lib\%WDK%\km\x64" /PDB:"%OUT%\odineq.pdb" /OUT:"%OUT%\odineq.sys" ^
  "%OBJ%\driver.obj" portcls.lib stdunk.lib ks.lib ntoskrnl.lib hal.lib wdmsec.lib libcntpr.lib BufferOverflowFastFailK.lib || exit /b 1

copy /y odineq.inf "%OUT%" >nul || exit /b 1
set INFVERIF=
for /f "delims=" %%F in ('dir /b /s "%KIT%\Tools\infverif.exe" 2^>nul ^| findstr /i "\\x64\\"') do set "INFVERIF=%%F"
if not defined INFVERIF echo InfVerif was not found, so odineq.inf was not checked. & exit /b 1
"%INFVERIF%" /w /v "%OUT%\odineq.inf" || exit /b 1
echo Built build\driver\odineq.sys, unsigned.
exit /b 0

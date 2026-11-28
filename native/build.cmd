@echo off
rem Builds sbs3d.dll (x64, static CRT) into ..\mod\SBS3D\native\.
setlocal
set "VSWHERE=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe"
for /f "usebackq delims=" %%i in (`"%VSWHERE%" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do set "VSDIR=%%i"
if not defined VSDIR (echo MSVC not found & exit /b 1)
call "%VSDIR%\VC\Auxiliary\Build\vcvars64.bat" >nul || exit /b 1
cd /d "%~dp0"
set "OUT=..\mod\SBS3D\native"
if not exist "%OUT%" mkdir "%OUT%"
if not exist obj mkdir obj
cl /nologo /O2 /MT /EHsc /std:c++17 /W4 /wd4100 /GS- /D_CRT_SECURE_NO_WARNINGS /Foobj\ sbs3d.cpp ui.cpp /LD /link /OUT:"%OUT%\sbs3d.dll" /IMPLIB:obj\sbs3d.lib /PDB:obj\sbs3d.pdb /DEBUG /OPT:REF /OPT:ICF || exit /b 1
del "%OUT%\sbs3d.exp" 2>nul
echo built %OUT%\sbs3d.dll

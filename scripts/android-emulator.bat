@echo off
rem ============================================================================
rem  ������׿ģ���� + װ����� App����"���Լ���һ��"�á�
rem
rem    scripts\android-emulator.bat            �ֻ���hgdj30��720x1280 @320��
rem    scripts\android-emulator.bat tablet     ƽ�壨snevol_tablet��Pixel Tablet��
rem    ... --headless                          ����ʾ���ڣ�¼��/��ͼ�ã�
rem    ... --fresh                             ���ģ���������������״λ�״̬���ˣ�
rem    ... --no-install                        ֻ��ģ��������װ App
rem
rem  ��һ����Ҫ 1~2 ���ӣ�����������֮���п��ջ��ܶࡣ
rem  ������滨��/������������� -gpu auto �ĳ� -gpu swiftshader_indirect��
rem ============================================================================
setlocal enabledelayedexpansion

rem SDK λ�ã����� LOCALAPPDATA����� ANDROID_HOME����ĳЩ������CI��bash��
rem ������ʱ LOCALAPPDATA �����ǿյģ�ֱ��ƴ��õ� "\Android\Sdk"��
if not defined LOCALAPPDATA set "LOCALAPPDATA=%USERPROFILE%\AppData\Local"
set "SDK=%LOCALAPPDATA%\Android\Sdk"
if not exist "%SDK%\platform-tools\adb.exe" if defined ANDROID_HOME set "SDK=%ANDROID_HOME%"
if not exist "%SDK%\platform-tools\adb.exe" set "SDK=%USERPROFILE%\AppData\Local\Android\Sdk"
set "EMU=%SDK%\emulator\emulator.exe"
set "ADB=%SDK%\platform-tools\adb.exe"
set "APK=%~dp0..\app\build\app\outputs\flutter-apk\app-x86_64-release.apk"

set "AVD=hgdj30"
set "WINDOW="
set "FRESH="
set "INSTALL=1"

for %%a in (%*) do (
  if /i "%%a"=="tablet"    set "AVD=snevol_tablet"
  if /i "%%a"=="phone"     set "AVD=hgdj30"
  if /i "%%a"=="--headless" set "WINDOW="
  if /i "%%a"=="--window"   set "WINDOW="
  if /i "%%a"=="--fresh"    set "FRESH=-wipe-data"
  if /i "%%a"=="--no-install" set "INSTALL=0"
  if /i "%%a"=="help" goto :help
  if /i "%%a"=="--help" goto :help
)

if not exist "%EMU%" (
  echo [x] �Ҳ���ģ����: %EMU%
  echo     ��ȷ�� Android SDK װ�� %SDK%
  exit /b 1
)

echo [1/4] ���� %AVD% %WINDOW%��û�� -no-window ���Ǵ����ڣ�
start "snevol-emulator" "%EMU%" -avd %AVD% -gpu auto -no-boot-anim -no-audio %WINDOW% %FRESH%

echo [2/4] �ȴ��豸����...
"%ADB%" start-server >nul 2>&1
"%ADB%" wait-for-device

echo [3/4] �ȴ�ϵͳ������ɣ���� 4 ���ӣ�...
set /a N=0
set "BOOTFILE=%TEMP%\snevol-boot.txt"
:waitboot
"%ADB%" shell getprop sys.boot_completed > "%BOOTFILE%" 2>nul
set "BOOT="
set /p BOOT=<"%BOOTFILE%"
if "%BOOT%"=="1" goto booted
set /a N+=1
if %N% GEQ 80 (
  echo [x] ��ʱ������־: %%TEMP%%\AndroidEmulator\ ��� --fresh ����
  exit /b 1
)
rem �þ���·����Git Bash �� PATH ���Ǹ� timeout �� GNU �ģ����� /t
"%SystemRoot%\System32\timeout.exe" /t 3 /nobreak >nul
goto waitboot

:booted
echo       ϵͳ�Ѿ���
if "%INSTALL%"=="0" goto done
if not exist "%APK%" (
  echo [!] û�� APK: %APK%
  echo     �ȹ���: cd app ^&^& flutter build apk --release --target-platform android-x64
  goto done
)
echo [4/4] ��װ������ App
"%ADB%" install -r "%APK%"
"%ADB%" shell am force-stop cn.snevol.snevol >nul 2>&1
"%ADB%" shell am start -n cn.snevol.snevol/.MainActivity

:done
echo.
echo ��ɡ��������%ADB% ��������·���ã�:
echo   ����־      "%ADB%" logcat -s flutter
echo   ��ͼ        "%ADB%" exec-out screencap -p ^> shot.png
echo   ƽ�岻��AVD  "%ADB%" shell wm size 1440x2560 ^&^& "%ADB%" shell wm density 320
echo   ��ԭ        "%ADB%" shell wm size reset ^&^& "%ADB%" shell wm density reset
echo   �ص�ģ����  "%ADB%" emu kill
exit /b 0

:help
echo �÷�: scripts\android-emulator.bat [phone^|tablet] [--headless] [--fresh] [--no-install]
exit /b 0

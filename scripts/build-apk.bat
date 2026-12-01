@echo off
rem ============================================================================
rem  ���ֻ���װ��������ÿ������ ABI ������˶ԡ�
rem
rem    scripts\build-apk.bat
rem
rem  ΪʲôҪ������ű���`flutter build apk --target-platform android-x64`
rem  ��Ϊ��ģ�����죩��д��**ͬһ��Ĭ��·��**����ͨ�ð����ǳ� x86_64 ���ܹ���
rem  ���װ��ȥ����"ָ����豸 ABI ����ƥ��"�����ȹ���
rem  ��������ֻ�����֣�universal�����ܹ����� split��ÿ�ܹ�һ���������������� ABI��
rem ============================================================================
setlocal
set "SDK=%LOCALAPPDATA%\Android\Sdk"
if not defined LOCALAPPDATA set "SDK=%USERPROFILE%\AppData\Local\Android\Sdk"
if defined ANDROID_HOME if not exist "%SDK%\platform-tools\adb.exe" set "SDK=%ANDROID_HOME%"
set "AAPT=%SDK%\build-tools\34.0.0\aapt.exe"

set "海外影视A_HOME=<SDK_ROOT>/jdk"
set "FLUTTER=<SDK_ROOT>/flutter/bin/flutter.bat"
set "APP=%~dp0..\app"
set "OUT=%APP%\build\app\outputs\flutter-apk"

echo [1/3] ����ɲ��������ϴ� x64 �İ���ͨ�ð�����ȥ��
del /q "%OUT%\app-release.apk" 2>nul
del /q "%APP%\build\app\outputs\apk\release\app-release.apk" 2>nul

echo [2/3] ���� universal
pushd "%APP%"
call "%FLUTTER%" build apk --release
if errorlevel 1 goto fail

echo [3/3] ���� split-per-abi
call "%FLUTTER%" build apk --release --split-per-abi
if errorlevel 1 goto fail
popd

echo.
echo ===== ������ ABI =====
for %%f in ("%OUT%\app-release.apk" "%OUT%\app-arm64-v8a-release.apk" "%OUT%\app-armeabi-v7a-release.apk" "%OUT%\app-x86_64-release.apk") do (
  if exist "%%~f" (
    for %%s in ("%%~f") do set /a MB=%%~zs/1048576
    set "ABI="
    for /f "tokens=2 delims=:" %%a in ('""%AAPT%" dump badging "%%~f" 2^>nul ^| findstr /c:"native-code""') do set "ABI=%%a"
    echo   %%~nxf  !MB! MB  !ABI!
  )
)
echo.
echo װ�ĸ���
echo   �ֻ����������л��ͣ�  app-arm64-v8a-release.apk
echo   �� 32 λ��/���Ӻ���    app-armeabi-v7a-release.apk
echo   ģ����/���� x86 �豸  app-x86_64-release.apk
echo   ��ȷ����װ app-release.apk�����ܹ���һ��71MB��
echo.
echo �˶�����κ�ʱ�����飩��
echo   "%AAPT%" dump badging ��·�� ^| findstr native-code
exit /b 0

:fail
popd 2>nul
echo [x] ����ʧ�ܣ�������ı���
exit /b 1

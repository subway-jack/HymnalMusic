Unicode true
!include "MUI2.nsh"
!include "x64.nsh"
!define NAME "诗歌本 Music"
!define UNINSTALL "Software\Microsoft\Windows\CurrentVersion\Uninstall\HymnalMusic"
!define EDGE "Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}"

Name "${NAME}"
!define VERSION "0.1.2"
OutFile "HymnalMusic-Windows-${VERSION}-x64-Setup.exe"
InstallDir "$LOCALAPPDATA\Programs\HymnalMusic"
RequestExecutionLevel user
SetCompressor /SOLID lzma
VIProductVersion "${VERSION}.0"
VIAddVersionKey "FileDescription" "${NAME} 安装程序"
VIAddVersionKey "ProductName" "${NAME}"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "LegalCopyright" "HymnalMusic contributors"
!define MUI_ICON "music.ico"
!define MUI_UNICON "music.ico"
!define MUI_FINISHPAGE_RUN "$INSTDIR\HymnalMusic.exe"
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"

!macro CheckRunning
  ; WinSparkle starts Setup just before requesting a graceful exit.
  StrCpy $1 40
  ${Do}
    System::Call 'kernel32::OpenMutexW(i 0x100000, i 0, w "Local\HymnalMusic") p .r0'
    ${If} $0 P= 0
      ${Break}
    ${EndIf}
    System::Call 'kernel32::CloseHandle(p r0)'
    IntOp $1 $1 - 1
    ${If} $1 == 0
      MessageBox MB_ICONEXCLAMATION|MB_OK "请先退出诗歌本 Music，然后重试。" /SD IDOK
      Abort
    ${EndIf}
    Sleep 200
  ${Loop}
!macroend

Function .onInit
  ${IfNot} ${RunningX64}
    MessageBox MB_ICONSTOP|MB_OK "请使用 64 位 Windows 10 或更高版本。" /SD IDOK
    Abort
  ${EndIf}
  !insertmacro CheckRunning
FunctionEnd

Function un.onInit
  !insertmacro CheckRunning
FunctionEnd

Function CheckRuntime
  SetRegView 32
  ReadRegStr $0 HKLM "${EDGE}" "pv"
  ${If} $0 == ""
  ${OrIf} $0 == "0.0.0.0"
    ReadRegStr $0 HKCU "${EDGE}" "pv"
  ${EndIf}
  SetRegView 64
FunctionEnd

Section
  Call CheckRuntime
  ${If} $0 == ""
  ${OrIf} $0 == "0.0.0.0"
    InitPluginsDir
    SetOutPath "$PLUGINSDIR"
    File "MicrosoftEdgeWebview2Setup.exe"
    DetailPrint "正在安装 Microsoft Edge WebView2 运行时…"
    ExecWait '"$PLUGINSDIR\MicrosoftEdgeWebview2Setup.exe" /silent /install' $1
    Call CheckRuntime
    ${If} $0 == ""
    ${OrIf} $0 == "0.0.0.0"
      MessageBox MB_ICONSTOP|MB_OK "WebView2 安装失败。请检查网络，再运行安装程序。" /SD IDOK
      SetErrorLevel 2
      Abort
    ${EndIf}
  ${EndIf}
  SetOutPath "$INSTDIR"
  File /r "App\*"
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  CreateShortcut "$SMPROGRAMS\${NAME}.lnk" "$INSTDIR\HymnalMusic.exe"
  CreateShortcut "$DESKTOP\${NAME}.lnk" "$INSTDIR\HymnalMusic.exe"
  WriteRegStr HKCU "${UNINSTALL}" "DisplayName" "${NAME}"
  WriteRegStr HKCU "${UNINSTALL}" "DisplayIcon" "$INSTDIR\HymnalMusic.exe"
  WriteRegStr HKCU "${UNINSTALL}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "${UNINSTALL}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegDWORD HKCU "${UNINSTALL}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINSTALL}" "NoRepair" 1
SectionEnd

Section "Uninstall"
  SetRegView 64
  DeleteRegKey HKCU "${UNINSTALL}"
  Delete "$SMPROGRAMS\${NAME}.lnk"
  Delete "$DESKTOP\${NAME}.lnk"
  !include "remove-files.nsh"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
SectionEnd

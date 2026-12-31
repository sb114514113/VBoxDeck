!ifndef SRC_DIR
!define SRC_DIR "."
!endif
!ifndef OUT_FILE
!define OUT_FILE "VBoxDeck-Setup-r49.exe"
!endif

Unicode true
ManifestDPIAware true
RequestExecutionLevel admin
SetCompressor /SOLID lzma

!define APP_NAME "VBoxDeck"
!define APP_VERSION "r49"
!define APP_PUBLISHER "VBoxDeck"
!define APP_URL "http://127.0.0.1:18888/"

Name "${APP_NAME} ${APP_VERSION}"
OutFile "${OUT_FILE}"
InstallDir "$PROGRAMFILES64\VBoxDeck"
InstallDirRegKey HKLM "Software\VBoxDeck" "InstallDir"

!include "MUI2.nsh"
!include "nsDialogs.nsh"
!include "LogicLib.nsh"

Var Pw1
Var Pw2
Var PwEdit1
Var PwEdit2

Var UninstRemoveData
Var UninstRemoveUploads
Var UninstCheckData
Var UninstCheckUploads

!define MUI_ABORTWARNING
!define MUI_ICON "${NSISDIR}\Contrib\Graphics\Icons\modern-install.ico"
!define MUI_UNICON "${NSISDIR}\Contrib\Graphics\Icons\modern-uninstall.ico"

!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
Page custom PwPageCreate PwPageLeave
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
UninstPage custom un.UninstOptionsCreate un.UninstOptionsLeave
!insertmacro MUI_UNPAGE_INSTFILES

!insertmacro MUI_LANGUAGE "SimpChinese"

VIProductVersion "35.0.0.0"
VIAddVersionKey "ProductName" "VBoxDeck"
VIAddVersionKey "FileDescription" "VBoxDeck Windows Web Console Setup"
VIAddVersionKey "CompanyName" "VBoxDeck"
VIAddVersionKey "LegalCopyright" "VBoxDeck"
VIAddVersionKey "ProductVersion" "r49"
VIAddVersionKey "FileVersion" "r49"

Function PwPageCreate
    !insertmacro MUI_HEADER_TEXT "设置访问密码" "首次安装必须设置 VBoxDeck 网页控制台密码"
    nsDialogs::Create 1018
    Pop $0
    ${If} $0 == error
        Abort
    ${EndIf}

    ${NSD_CreateLabel} 0u 0u 100% 28u "请设置网页访问密码（至少 6 个字符）。浏览器打开控制台时必须输入该密码；密码以 PBKDF2 哈希保存，安装器不保存明文。"
    Pop $0

    ${NSD_CreateLabel} 0u 42u 100% 14u "访问密码"
    Pop $0
    ${NSD_CreatePassword} 0u 58u 100% 16u ""
    Pop $PwEdit1

    ${NSD_CreateLabel} 0u 84u 100% 14u "再次输入密码"
    Pop $0
    ${NSD_CreatePassword} 0u 100u 100% 16u ""
    Pop $PwEdit2

    ${NSD_CreateLabel} 0u 128u 100% 28u "忘记密码时，可在安装目录运行 reset-password.cmd，或重新运行安装包设置新密码。"
    Pop $0

    nsDialogs::Show
FunctionEnd

Function PwPageLeave
    ${NSD_GetText} $PwEdit1 $Pw1
    ${NSD_GetText} $PwEdit2 $Pw2

    StrLen $0 $Pw1
    ${If} $0 < 6
        MessageBox MB_OK|MB_ICONSTOP "访问密码至少需要 6 个字符。"
        Abort
    ${EndIf}

    ${If} $Pw1 != $Pw2
        MessageBox MB_OK|MB_ICONSTOP "两次输入的密码不一致，请重新输入。"
        Abort
    ${EndIf}
FunctionEnd

Function un.UninstOptionsCreate
    !insertmacro MUI_HEADER_TEXT "卸载清理选项" "选择是否删除密码、日志、防火墙规则和上传文件"

    nsDialogs::Create 1018
    Pop $0
    ${If} $0 == error
        Abort
    ${EndIf}

    ${NSD_CreateCheckbox} 0u 12u 100% 22u "删除访问密码、桥接日志、缓存文件和防火墙规则（推荐）"
    Pop $UninstCheckData
    ${NSD_SetState} $UninstCheckData ${BST_CHECKED}

    ${NSD_CreateCheckbox} 0u 42u 100% 36u "同时删除默认上传目录中的文件（D:\VBoxDeck-Uploads 或 用户目录\VBoxDeck-Uploads）。$\r$\n此操作不可恢复；自定义上传目录不会被删除。"
    Pop $UninstCheckUploads
    ${NSD_SetState} $UninstCheckUploads ${BST_UNCHECKED}

    ${NSD_CreateLabel} 0u 92u 100% 40u "卸载会停止 VBoxDeck 桥接进程并删除程序文件、快捷方式和注册表项；不会删除 VirtualBox 虚拟机、虚拟磁盘或虚拟机配置。"
    Pop $0

    nsDialogs::Show
FunctionEnd

Function un.UninstOptionsLeave
    ${NSD_GetState} $UninstCheckData $UninstRemoveData
    ${NSD_GetState} $UninstCheckUploads $UninstRemoveUploads
FunctionEnd

Section "VBoxDeck Core" SecCore
    SectionIn RO
    SetShellVarContext all
    SetOutPath "$INSTDIR"

    File "${SRC_DIR}\allow-lan-firewall.cmd"
    File "${SRC_DIR}\start-vbox-web.cmd"
    File "${SRC_DIR}\start-vbox-web-lan.cmd"
    File "${SRC_DIR}\start-vbox-web-local.cmd"
    File "${SRC_DIR}\reset-password.cmd"
    File "${SRC_DIR}\uninstall-cleanup.ps1"
    File "${SRC_DIR}\alert-voice.wav"
    File "${SRC_DIR}\vbox-bridge.ps1"
    File "${SRC_DIR}\virtualbox-console.html"
    File "${SRC_DIR}\README-Windows.md"
    File "${SRC_DIR}\IronRDP-LICENSE.txt"

    CreateDirectory "$COMMONPROGRAMDATA\VBoxDeck"

    FileOpen $0 "$PLUGINSDIR\initial-password.txt" w
    ${If} $0 == error
        MessageBox MB_OK|MB_ICONSTOP "无法创建临时密码文件，安装中止。"
        Abort
    ${EndIf}
    FileWriteUTF16LE /BOM $0 "$Pw1"
    FileClose $0

    nsExec::ExecToLog 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$INSTDIR\vbox-bridge.ps1" -SetPassword -PasswordFile "$PLUGINSDIR\initial-password.txt" -ConfigPath "$COMMONPROGRAMDATA\VBoxDeck\auth.json"'
    Pop $1
    Delete "$PLUGINSDIR\initial-password.txt"

    ${If} $1 != 0
        MessageBox MB_OK|MB_ICONSTOP "密码初始化失败（退出码 $1）。$\r$\n请确认系统自带 PowerShell 可用，或安装后运行 reset-password.cmd。"
        Abort
    ${EndIf}

    CreateDirectory "$SMPROGRAMS\VBoxDeck"
    CreateShortcut "$SMPROGRAMS\VBoxDeck\VBoxDeck.lnk" "$INSTDIR\start-vbox-web.cmd" "" "$WINDIR\System32\shell32.dll" 13
    CreateShortcut "$SMPROGRAMS\VBoxDeck\VBoxDeck（仅本机）.lnk" "$INSTDIR\start-vbox-web-local.cmd" "" "$WINDIR\System32\shell32.dll" 13
    CreateShortcut "$SMPROGRAMS\VBoxDeck\重置密码.lnk" "$INSTDIR\reset-password.cmd" "" "$WINDIR\System32\shell32.dll" 44
    CreateShortcut "$SMPROGRAMS\VBoxDeck\卸载 VBoxDeck.lnk" "$INSTDIR\uninstall.exe" "" "$WINDIR\System32\shell32.dll" 131
    CreateShortcut "$DESKTOP\VBoxDeck.lnk" "$INSTDIR\start-vbox-web.cmd" "" "$WINDIR\System32\shell32.dll" 13

    WriteRegStr HKLM "Software\VBoxDeck" "InstallDir" "$INSTDIR"
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\VBoxDeck" "DisplayName" "VBoxDeck"
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\VBoxDeck" "DisplayVersion" "r49"
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\VBoxDeck" "Publisher" "VBoxDeck"
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\VBoxDeck" "InstallLocation" "$INSTDIR"
    WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\VBoxDeck" "UninstallString" '"$INSTDIR\uninstall.exe"'
    WriteRegDWORD HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\VBoxDeck" "NoModify" 1
    WriteRegDWORD HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\VBoxDeck" "NoRepair" 1

    WriteUninstaller "$INSTDIR\uninstall.exe"
SectionEnd

Section "Uninstall"
    SetShellVarContext all

    ${If} $UninstRemoveData == ""
        StrCpy $UninstRemoveData "1"
    ${EndIf}
    ${If} $UninstRemoveUploads == ""
        StrCpy $UninstRemoveUploads "0"
    ${EndIf}

    nsExec::ExecToLog 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$INSTDIR\uninstall-cleanup.ps1" -RemoveProgramData $UninstRemoveData -RemoveUploads $UninstRemoveUploads'
    Pop $0

    Delete "$DESKTOP\VBoxDeck.lnk"
    RMDir /r "$SMPROGRAMS\VBoxDeck"

    RMDir /r "$INSTDIR"

    DeleteRegKey HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\VBoxDeck"
    DeleteRegKey HKLM "Software\VBoxDeck"

    ${If} $UninstRemoveUploads == "1"
        MessageBox MB_OK "VBoxDeck 已卸载，程序文件、快捷方式、注册表、密码/日志/防火墙规则和默认上传目录均已清理。"
    ${Else}
        MessageBox MB_OK "VBoxDeck 已卸载，程序文件、快捷方式、注册表和所选程序数据已清理。$\r$\n上传目录按选项保留；如需彻底删除，请手动删除 VBoxDeck-Uploads 目录。"
    ${EndIf}
SectionEnd

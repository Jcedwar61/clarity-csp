; Clarity setup wizard (NSIS 3, Modern UI 2). Installs for the current Windows user, no admin rights needed.
; Built by tools\installer\build-installer.ps1, which passes VERSION (1.2.3), VIVERSION (1.2.3.0), SRC (the
; repository folder) and OUT (the .exe to write).
;
; Clarity is a filter inside Assetto Corsa, so the "install folder" is the Assetto Corsa folder: the files go to
; extension\lua\pp-filters\clarity in it, and the uninstaller lives there too.
;
; Command line:
;   /S             install or uninstall without any windows
;   /D=<folder>    Assetto Corsa folder (installer only; must be the last parameter, no quotes)
;   /NOACTIVATE    don't switch the Custom Shaders Patch filter slot to Clarity
;   /REMOVESETTINGS  uninstaller only: also delete the user's Clarity settings
;   /DOCS=<folder> use this instead of Documents\Assetto Corsa (for testing)
; A silent install exits with code 2 when it can't find Assetto Corsa.
;
; The uninstaller never deletes a folder's contents wholesale: it removes Clarity's own files by name or
; extension, then each folder only if that left it empty.

Unicode true
SetCompressor /SOLID lzma
RequestExecutionLevel user
ManifestDPIAware true

!ifndef VERSION
  !error "pass /DVERSION=x.y.z"
!endif
!ifndef VIVERSION
  !error "pass /DVIVERSION=x.y.z.w"
!endif
!ifndef SRC
  !error "pass /DSRC=<repository folder>"
!endif
!ifndef OUT
  !error "pass /DOUT=<installer to write>"
!endif

!define APP "Clarity"
!ifndef UNINST_ID   ; tools\tests\test_installer.ps1 builds with its own, so it never touches a real install
  !define UNINST_ID "ClarityCSP"
!endif
!define UNINST_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\${UNINST_ID}"
!define UNINSTALLER "Uninstall Clarity.exe"
!define FILTER_DIR "extension\lua\pp-filters\clarity"
!define SLOT "SCRIPTABLE_FILTER" ; section of graphics_adjustments.ini that picks the scriptable filter

Name "${APP}"
Caption "${APP} ${VERSION} Setup"
OutFile "${OUT}"
BrandingText "Clarity ${VERSION}"
ShowInstDetails show
ShowUninstDetails show

VIProductVersion "${VIVERSION}"
VIAddVersionKey "ProductName" "Clarity"
VIAddVersionKey "FileDescription" "Clarity Setup"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "ProductVersion" "${VERSION}"
VIAddVersionKey "CompanyName" "Clarity contributors"
VIAddVersionKey "LegalCopyright" "Clarity contributors"

!include "MUI2.nsh"
!include "LogicLib.nsh"
!include "FileFunc.nsh"
!include "Sections.nsh"
!include "StrFunc.nsh"
!include "WordFunc.nsh"
${StrStr}
${StrRep}

Var Docs        ; Documents\Assetto Corsa
Var SlotIni     ; CSP's graphics_adjustments.ini in it
Var FinishText

!define MUI_ABORTWARNING

!define MUI_WELCOMEPAGE_TITLE "Welcome to Clarity ${VERSION}"
!define MUI_WELCOMEPAGE_TEXT "Clarity is a post-processing filter for Assetto Corsa with Custom Shaders Patch: \
sharper image, no colour banding, contact shadows, and optional AgX HDR tonemapping.$\r$\n$\r$\n\
Setup copies it into your Assetto Corsa folder and can switch it on for you. If you use Pure, its filters keep \
working: Clarity runs them itself.$\r$\n$\r$\nClose Assetto Corsa before you continue."
!insertmacro MUI_PAGE_WELCOME

!define MUI_COMPONENTSPAGE_SMALLDESC
!insertmacro MUI_PAGE_COMPONENTS

!define MUI_PAGE_HEADER_TEXT "Assetto Corsa folder"
!define MUI_PAGE_HEADER_SUBTEXT "Where Assetto Corsa is installed."
!define MUI_DIRECTORYPAGE_TEXT_TOP "Setup installs Clarity into the Assetto Corsa folder below (the one with acs.exe \
in it). Next stays grey until the folder holds Assetto Corsa."
!define MUI_DIRECTORYPAGE_TEXT_DESTINATION "Assetto Corsa folder"
!define MUI_PAGE_CUSTOMFUNCTION_LEAVE DirectoryLeave
!insertmacro MUI_PAGE_DIRECTORY

!insertmacro MUI_PAGE_INSTFILES

!define MUI_FINISHPAGE_TITLE "Clarity is installed"
!define MUI_FINISHPAGE_TEXT "$FinishText"
!define MUI_FINISHPAGE_LINK "Clarity on GitHub"
!define MUI_FINISHPAGE_LINK_LOCATION "https://github.com/Jcedwar61/clarity-csp"
!insertmacro MUI_PAGE_FINISH

!define MUI_COMPONENTSPAGE_TEXT_TOP "Clarity will be removed from Assetto Corsa. If it is the active filter, the \
filter you used before is switched back on."
!insertmacro MUI_UNPAGE_COMPONENTS
!insertmacro MUI_UNPAGE_INSTFILES

!insertmacro MUI_LANGUAGE "English"

; Sets $Docs and $SlotIni; /DOCS= overrides, then (uninstaller) what the installer recorded, then Documents.
!macro FindDocs RECORDED
  SetShellVarContext current
  StrCpy $Docs "${RECORDED}"
  ${GetParameters} $R0
  ClearErrors
  ${GetOptions} $R0 "/DOCS=" $R1
  ${IfNot} ${Errors}
    StrCpy $Docs $R1
  ${EndIf}
  ${If} $Docs == ""
    StrCpy $Docs "$DOCUMENTS\Assetto Corsa"
  ${EndIf}
  StrCpy $SlotIni "$Docs\cfg\extension\graphics_adjustments.ini"
!macroend

; ---------------------------------------------------------------------------------------------------------------
; Finding Assetto Corsa: the last install, then Steam's main folder, then Steam's other libraries.

Function FindAC
  ReadRegStr $0 HKCU "${UNINST_KEY}" "InstallLocation"
  ${If} $0 != ""
  ${AndIf} ${FileExists} "$0\acs.exe"
    StrCpy $INSTDIR $0
    Return
  ${EndIf}

  ReadRegStr $1 HKCU "Software\Valve\Steam" "SteamPath"
  ${If} $1 == ""
    ReadRegStr $1 HKLM "Software\Valve\Steam" "InstallPath"
  ${EndIf}
  ${If} $1 == ""
    Return
  ${EndIf}
  ${StrRep} $1 $1 "/" "\"
  ${If} ${FileExists} "$1\steamapps\common\assettocorsa\acs.exe"
    StrCpy $INSTDIR "$1\steamapps\common\assettocorsa"
    Return
  ${EndIf}

  ; libraryfolders.vdf lists every library as:   "path"   "F:\\SteamLibrary"
  ClearErrors
  FileOpen $2 "$1\steamapps\libraryfolders.vdf" r
  ${If} ${Errors}
    Return
  ${EndIf}
  ${Do}
    ClearErrors
    FileRead $2 $3
    ${If} ${Errors}
      ${ExitDo}
    ${EndIf}
    ${StrStr} $4 $3 '"path"'
    ${If} $4 != ""
      StrCpy $4 $4 "" 6     ; drop "path"
      ${StrStr} $4 $4 '"'   ; from the value's opening quote
      StrCpy $4 $4 "" 1
      ${StrStr} $5 $4 '"'   ; from its closing quote
      StrLen $6 $4
      StrLen $7 $5
      IntOp $6 $6 - $7
      StrCpy $4 $4 $6
      ${StrRep} $4 $4 "\\" "\"
      ${If} ${FileExists} "$4\steamapps\common\assettocorsa\acs.exe"
        StrCpy $INSTDIR "$4\steamapps\common\assettocorsa"
        ${ExitDo}
      ${EndIf}
    ${EndIf}
  ${Loop}
  FileClose $2
FunctionEnd

Function .onVerifyInstDir
  IfFileExists "$INSTDIR\acs.exe" +2
    Abort
FunctionEnd

Function DirectoryLeave
  ${IfNot} ${FileExists} "$INSTDIR\extension\lua\*.*"
    MessageBox MB_YESNO|MB_ICONEXCLAMATION "Custom Shaders Patch doesn't seem to be installed in this folder \
(there is no extension\lua folder).$\r$\n$\r$\nClarity only works with Custom Shaders Patch. Install it anyway?" IDYES +2
      Abort
  ${EndIf}
FunctionEnd

; ---------------------------------------------------------------------------------------------------------------
Section "Clarity filter" SecMain
  SectionIn RO
  ${IfNot} ${FileExists} "$INSTDIR\acs.exe"
    MessageBox MB_ICONSTOP "Assetto Corsa was not found in:$\r$\n$INSTDIR" /SD IDOK
    SetErrorLevel 2
    Abort
  ${EndIf}
  StrCpy $0 "$INSTDIR\${FILTER_DIR}"

  ; Clarity updates itself, so the installed copy can be newer than this installer.
  ReadINIStr $1 "$0\manifest.ini" "ABOUT" "VERSION"
  ${If} $1 != ""
    ${VersionCompare} "$1" "${VERSION}" $2
    ${If} $2 == 1
      MessageBox MB_YESNO|MB_ICONQUESTION "Clarity $1 is already installed, and it is newer than this setup (${VERSION}).$\r$\n$\r$\nReplace it with ${VERSION}?" /SD IDYES IDYES replace
        Abort "Clarity $1 was kept."
      replace:
    ${EndIf}
  ${EndIf}

  ; files a newer version no longer has must not stay behind
  Delete "$0\core\*.lua"
  Delete "$0\lib\*.lua"
  Delete "$0\shaders\*.fx"

  SetOutPath "$0"
  File "${SRC}\filter.lua"
  File "${SRC}\manifest.ini"
  File "${SRC}\settings.ini"
  File "${SRC}\README.md"
  SetOutPath "$0\core"
  File "${SRC}\core\*.lua"
  SetOutPath "$0\lib"
  File "${SRC}\lib\*.lua"
  SetOutPath "$0\shaders"
  File "${SRC}\shaders\*.fx"
  SetOutPath "$INSTDIR"

  ; What Clarity's own updater kept belongs to the copy that was just replaced: its backup would
  ; "roll back" this install to a mix of two versions. Self-test results and settings stay.
  StrCpy $5 "$Docs\cfg\extension\state\clarity"
  Delete "$5\updater.ini"
  Delete "$5\backup\core\*.lua"
  RMDir "$5\backup\core"
  Delete "$5\backup\lib\*.lua"
  RMDir "$5\backup\lib"
  Delete "$5\backup\shaders\*.fx"
  RMDir "$5\backup\shaders"
  Delete "$5\backup\filter.lua"
  Delete "$5\backup\manifest.ini"
  Delete "$5\backup\settings.ini"
  Delete "$5\backup\README.md"
  RMDir "$5\backup"

  WriteUninstaller "$0\${UNINSTALLER}"
  WriteRegStr HKCU "${UNINST_KEY}" "DisplayName" "Clarity for Assetto Corsa"
  WriteRegStr HKCU "${UNINST_KEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "${UNINST_KEY}" "Publisher" "Clarity contributors"
  WriteRegStr HKCU "${UNINST_KEY}" "URLInfoAbout" "https://github.com/Jcedwar61/clarity-csp"
  WriteRegStr HKCU "${UNINST_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "${UNINST_KEY}" "DocsFolder" "$Docs"
  WriteRegStr HKCU "${UNINST_KEY}" "DisplayIcon" "$0\${UNINSTALLER}"
  WriteRegStr HKCU "${UNINST_KEY}" "UninstallString" '"$0\${UNINSTALLER}"'
  WriteRegStr HKCU "${UNINST_KEY}" "QuietUninstallString" '"$0\${UNINSTALLER}" /S'
  WriteRegDWORD HKCU "${UNINST_KEY}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINST_KEY}" "NoRepair" 1
  ${GetSize} "$0" "/S=0K" $1 $2 $3
  IntFmt $1 "0x%08X" $1
  WriteRegDWORD HKCU "${UNINST_KEY}" "EstimatedSize" $1

  StrCpy $FinishText "Clarity is in your Assetto Corsa folder, but not switched on.$\r$\n$\r$\nTo use it: in \
Content Manager open Settings > Custom Shaders Patch > Graphics adjustments > Scriptable filters, turn on Active \
and set the filter script to clarity."
SectionEnd

Section "Turn Clarity on in Custom Shaders Patch" SecActivate
  ; Remember the filter that was active, so the uninstaller can switch it back on. Not on a reinstall,
  ; when Clarity is the active one already.
  ReadINIStr $1 "$SlotIni" "${SLOT}" "IMPLEMENTATION"
  ReadINIStr $2 "$SlotIni" "${SLOT}" "ENABLED"
  ${If} $1 != "clarity"
    WriteRegStr HKCU "${UNINST_KEY}" "PreviousFilter" "$1"
    WriteRegStr HKCU "${UNINST_KEY}" "PreviousFilterEnabled" "$2"
  ${EndIf}
  CreateDirectory "$Docs\cfg\extension"
  WriteINIStr "$SlotIni" "${SLOT}" "ENABLED" "1"
  WriteINIStr "$SlotIni" "${SLOT}" "IMPLEMENTATION" "clarity"
  DetailPrint "Clarity is now the active scriptable filter."
  StrCpy $FinishText "Clarity is installed and switched on.$\r$\n$\r$\nStart Assetto Corsa and drive. Effects come \
on one after another in the first seconds while Clarity tests them on your Custom Shaders Patch version.$\r$\n$\r$\n\
To adjust it, open the Clarity window from the apps bar in game, or its settings in Content Manager under Custom \
Shaders Patch > Graphics adjustments."
  ${If} $1 != "clarity"
  ${AndIf} $1 != ""
  ${AndIf} $2 == "1"
    StrCpy $FinishText "$FinishText$\r$\n$\r$\nIt replaces $1 as the active filter. Uninstalling Clarity switches $1 \
back on."
  ${EndIf}
SectionEnd

!insertmacro MUI_FUNCTION_DESCRIPTION_BEGIN
  !insertmacro MUI_DESCRIPTION_TEXT ${SecMain} "Clarity itself (required)."
  !insertmacro MUI_DESCRIPTION_TEXT ${SecActivate} "Makes Clarity the active scriptable filter. Pure's filters keep \
working. Untick to switch it on yourself in Content Manager."
!insertmacro MUI_FUNCTION_DESCRIPTION_END

Function .onInit
  !insertmacro FindDocs ""
  ${GetParameters} $R0
  ClearErrors
  ${GetOptions} $R0 "/NOACTIVATE" $R1
  ${IfNot} ${Errors}
    !insertmacro UnselectSection ${SecActivate}
  ${EndIf}
  ${If} $INSTDIR == ""   ; no /D=
    Call FindAC
  ${EndIf}
!ifdef FINDONLY   ; test build: write the folder that was found to this file and stop
  FileOpen $9 "${FINDONLY}" w
  FileWrite $9 "$INSTDIR"
  FileClose $9
  Quit
!endif
  ${If} ${Silent}
  ${AndIfNot} ${FileExists} "$INSTDIR\acs.exe"
    SetErrorLevel 2
    Quit
  ${EndIf}
FunctionEnd

; ---------------------------------------------------------------------------------------------------------------
; Uninstaller. $INSTDIR is the folder it sits in: <Assetto Corsa>\extension\lua\pp-filters\clarity

Section "un.Clarity filter" UnMain
  SectionIn RO
  ; Only ever touch a folder that really is Clarity's.
  ${IfNot} ${FileExists} "$INSTDIR\lib\purehost.lua"
  ${OrIfNot} ${FileExists} "$INSTDIR\manifest.ini"
    MessageBox MB_ICONSTOP "This uninstaller is not in Clarity's folder, so nothing was removed.$\r$\n$INSTDIR" /SD IDOK
    SetErrorLevel 2
    Abort
  ${EndIf}

  ; Give the filter slot back.
  ReadINIStr $1 "$SlotIni" "${SLOT}" "IMPLEMENTATION"
  ${If} $1 == "clarity"
    ReadRegStr $2 HKCU "${UNINST_KEY}" "PreviousFilter"
    ReadRegStr $3 HKCU "${UNINST_KEY}" "PreviousFilterEnabled"
    ${GetParent} "$INSTDIR" $4
    ${If} $2 != ""
    ${AndIf} ${FileExists} "$4\$2\filter.lua"
      WriteINIStr "$SlotIni" "${SLOT}" "IMPLEMENTATION" "$2"
      ${If} $3 == ""
        DeleteINIStr "$SlotIni" "${SLOT}" "ENABLED"
      ${Else}
        WriteINIStr "$SlotIni" "${SLOT}" "ENABLED" "$3"
      ${EndIf}
      DetailPrint "Scriptable filter switched back to $2."
    ${Else}
      WriteINIStr "$SlotIni" "${SLOT}" "ENABLED" "0"
      DeleteINIStr "$SlotIni" "${SLOT}" "IMPLEMENTATION"
      DetailPrint "Scriptable filters switched off."
    ${EndIf}
  ${EndIf}

  ; The file types Clarity and its updater put in each folder; a folder goes only if that emptied it.
  Delete "$INSTDIR\core\*.lua"
  RMDir "$INSTDIR\core"
  Delete "$INSTDIR\lib\*.lua"
  RMDir "$INSTDIR\lib"
  Delete "$INSTDIR\shaders\*.fx"
  RMDir "$INSTDIR\shaders"
  Delete "$INSTDIR\filter.lua"
  Delete "$INSTDIR\manifest.ini"
  Delete "$INSTDIR\settings.ini"
  Delete "$INSTDIR\README.md"
  Delete "$INSTDIR\reset_dummy.lua"
  Delete "$INSTDIR\${UNINSTALLER}"
  RMDir "$INSTDIR"

  ; Self-test results, updater bookkeeping and update backups mean nothing without the filter.
  StrCpy $5 "$Docs\cfg\extension\state\clarity"
  Delete "$5\guard.ini"
  Delete "$5\updater.ini"
  Delete "$5\backup\core\*.lua"
  RMDir "$5\backup\core"
  Delete "$5\backup\lib\*.lua"
  RMDir "$5\backup\lib"
  Delete "$5\backup\shaders\*.fx"
  RMDir "$5\backup\shaders"
  Delete "$5\backup\filter.lua"
  Delete "$5\backup\manifest.ini"
  Delete "$5\backup\settings.ini"
  Delete "$5\backup\README.md"
  RMDir "$5\backup"

  DeleteRegKey HKCU "${UNINST_KEY}"
SectionEnd

Section /o "un.My Clarity settings" UnSettings
  Delete "$Docs\cfg\extension\state\clarity\live.ini"
  Delete "$Docs\cfg\extension\state\lua\pp_filters\clarity__settings.ini"
SectionEnd

Section "-un.tidy"
  RMDir "$Docs\cfg\extension\state\clarity"
  ${If} ${SectionIsSelected} ${UnSettings}
    DetailPrint "Clarity and its settings were removed."
  ${Else}
    DetailPrint "Clarity was removed. Your settings are kept for the next install."
  ${EndIf}
SectionEnd

!insertmacro MUI_UNFUNCTION_DESCRIPTION_BEGIN
  !insertmacro MUI_DESCRIPTION_TEXT ${UnMain} "The filter, its self-test results and update backups."
  !insertmacro MUI_DESCRIPTION_TEXT ${UnSettings} "Also delete the settings you chose in Content Manager and in \
the in-game Clarity window. Leave unticked to keep them for a later install."
!insertmacro MUI_UNFUNCTION_DESCRIPTION_END

Function un.onInit
  ReadRegStr $R2 HKCU "${UNINST_KEY}" "DocsFolder"
  !insertmacro FindDocs "$R2"
  ClearErrors
  ${GetOptions} $R0 "/REMOVESETTINGS" $R1
  ${IfNot} ${Errors}
    !insertmacro SelectSection ${UnSettings}
  ${EndIf}
FunctionEnd

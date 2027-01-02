; Installer NSIS per zuer-gui (Windows). Compilabile da Linux con `makensis`.
; Non invocarlo a mano: `scripts/build-windows-installer.sh` lo compila passando
; STAGE/VERSION/OUTFILE (+ eventuali HAVE_FFMPEG/HAVE_ICON) e generando
; `associations.nsh` con le estensioni note ai decoder effettivamente inclusi.
;
; Installazione PER-UTENTE (nessun admin/UAC): file in %LOCALAPPDATA%\Programs\Zuer,
; chiavi in HKCU. Le associazioni NON rubano il default: aggiungono Zuer alla voce
; "Apri con" (OpenWithProgIds) e lo registrano tra le App predefinite (Capabilities),
; così l'utente può eleggerlo default dal pannello di Windows. Disinstallazione da
; "App e funzionalità" (voce Uninstall in HKCU).

Unicode true
!include "MUI2.nsh"
!include "FileFunc.nsh"
!include "LogicLib.nsh"

!define APP "Zuer"
!define APP_EXE "zuer-gui.exe"
!define PROGID "Zuer.Viewer"
!define PUBLISHER "Zuer"
!define UNINST_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP}"

!ifndef VERSION
  !define VERSION "0.1.0"
!endif
!ifndef STAGE
  !error "STAGE non definito: passa -DSTAGE=<dir con zuer-gui.exe e le DLL>"
!endif
!ifndef OUTFILE
  !define OUTFILE "Zuer-Setup.exe"
!endif

Name "${APP} ${VERSION}"
OutFile "${OUTFILE}"
RequestExecutionLevel user
InstallDir "$LOCALAPPDATA\Programs\${APP}"
InstallDirRegKey HKCU "Software\${APP}" "InstallDir"
SetCompressor /SOLID lzma
BrandingText "${APP} ${VERSION}"

; ── UI ──────────────────────────────────────────────────────────────────────
!ifdef HAVE_ICON
  !define MUI_ICON   "${STAGE}\zuer.ico"
  !define MUI_UNICON "${STAGE}\zuer.ico"
!endif
!define MUI_ABORTWARNING
!define MUI_FINISHPAGE_RUN "$INSTDIR\${APP_EXE}"
!define MUI_FINISHPAGE_RUN_TEXT "$(TXT_RUN)"

!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

; La prima è il ripiego quando Windows è in un'altra lingua: inglese, come nell'app.
!insertmacro MUI_LANGUAGE "English"
!insertmacro MUI_LANGUAGE "Italian"

LangString TXT_RUN ${LANG_ENGLISH} "Start ${APP}"
LangString TXT_RUN ${LANG_ITALIAN} "Avvia ${APP}"
LangString TXT_DOCUMENT ${LANG_ENGLISH} "Zuer document"
LangString TXT_DOCUMENT ${LANG_ITALIAN} "Documento Zuer"
LangString TXT_DESCRIPTION ${LANG_ENGLISH} "Universal file viewer (text, images, 3D meshes, video, archives)."
LangString TXT_DESCRIPTION ${LANG_ITALIAN} "Visualizzatore universale di file (testo, immagini, mesh 3D, video, archivi)."
LangString TXT_BROWSE ${LANG_ENGLISH} "${APP} (Browse)"
LangString TXT_BROWSE ${LANG_ITALIAN} "${APP} (Sfoglia)"
LangString TXT_BROWSE_HOME ${LANG_ENGLISH} "Browse your home folder with ${APP}"
LangString TXT_BROWSE_HOME ${LANG_ITALIAN} "Sfoglia la home con ${APP}"
LangString TXT_UNINSTALL ${LANG_ENGLISH} "Uninstall ${APP}"
LangString TXT_UNINSTALL ${LANG_ITALIAN} "Disinstalla ${APP}"

; I collegamenti col nome tradotto si tolgono in tutte le lingue: quella di Windows può
; essere cambiata dall'installazione precedente.
!macro DeleteTranslatedShortcuts
  Delete "$SMPROGRAMS\${APP}\${APP} (Browse).lnk"
  Delete "$SMPROGRAMS\${APP}\${APP} (Sfoglia).lnk"
  Delete "$SMPROGRAMS\${APP}\Uninstall ${APP}.lnk"
  Delete "$SMPROGRAMS\${APP}\Disinstalla ${APP}.lnk"
!macroend

; Estensioni note → macro RegisterAssociations / UnregisterAssociations.
!include "associations.nsh"

; ── Aggiornamento in-app (/S /UPDATE=<pid>, #90) ───────────────────────────
Var UpdatePid

; Verifica l'apertura esclusiva in scrittura di un file esistente (fino a 5
; tentativi distanziati di 300 ms per eventuali scansioni antivirus transitorie).
; In uscita: $R9 = "ok" oppure "locked".
Function CheckFileWritable
  Exch $R8 ; percorso completo del file
  Push $R7
  Push $R6
  StrCpy $R9 "ok"
  IfFileExists "$R8" 0 _cfw_done
  StrCpy $R7 0
_cfw_loop:
  ; GENERIC_WRITE (0x40000000), share=0, OPEN_EXISTING (3), NORMAL (0x80)
  System::Call 'kernel32::CreateFileW(w R8, i 0x40000000, i 0, p 0, i 3, i 0x80, p 0) p .R6'
  ${If} $R6 <> -1
    System::Call 'kernel32::CloseHandle(p R6)'
    StrCpy $R9 "ok"
    Goto _cfw_done
  ${EndIf}
  IntOp $R7 $R7 + 1
  ${If} $R7 >= 5
    StrCpy $R9 "locked"
    Goto _cfw_done
  ${EndIf}
  Sleep 300
  Goto _cfw_loop
_cfw_done:
  Pop $R6
  Pop $R7
  Pop $R8
FunctionEnd

; Controlla tutti i file corrispondenti a `$INSTDIR\<pattern>` prima di toccare
; qualsiasi file dell'installazione. Imposta $R9="locked" al primo file bloccato.
!macro CheckPatternWritable PATTERN
  Push $0
  Push $1
  ClearErrors
  FindFirst $0 $1 "$INSTDIR\${PATTERN}"
  ${DoWhile} $1 != ""
    Push "$INSTDIR\$1"
    Call CheckFileWritable
    ${If} $R9 == "locked"
      ${ExitDo}
    ${EndIf}
    FindNext $0 $1
  ${Loop}
  FindClose $0
  ClearErrors
  Pop $1
  Pop $0
!macroend

Function .onInit
  StrCpy $UpdatePid ""
  ${GetParameters} $0
  ${GetOptions} $0 "/UPDATE=" $UpdatePid
FunctionEnd

; ── Installazione ───────────────────────────────────────────────────────────
Section "Install"
  SetOutPath "$INSTDIR"

  ; Modalità aggiornamento in-app (/S /UPDATE=<pid>):
  ; 1) attende l'uscita del processo Zuer chiamante (timeout 30 s);
  ; 2) verifica che tutti i file esistenti da sostituire/rimuovere siano scrivibili
  ;    PRIMA di toccarne alcuno: se uno è bloccato esce con errore e rilancia la
  ;    versione vecchia intatta (nessuna installazione a metà).
  ${If} $UpdatePid != ""
    ; SYNCHRONIZE = 0x00100000
    System::Call 'kernel32::OpenProcess(i 0x00100000, i 0, i $UpdatePid) p .r1'
    ${If} $1 <> 0
      System::Call 'kernel32::WaitForSingleObject(p r1, i 30000) i .r2'
      System::Call 'kernel32::CloseHandle(p r1)'
      ${If} $2 <> 0
        Exec '"$INSTDIR\${APP_EXE}"'
        SetErrorLevel 2
        Abort
      ${EndIf}
    ${EndIf}
    Sleep 200

    StrCpy $R9 "ok"
    Push "$INSTDIR\${APP_EXE}"
    Call CheckFileWritable
    ${If} $R9 == "ok"
      Push "$INSTDIR\pdfium.dll"
      Call CheckFileWritable
    ${EndIf}
    ${If} $R9 == "ok"
      Push "$INSTDIR\uninstall.exe"
      Call CheckFileWritable
    ${EndIf}
    ${If} $R9 == "ok"
      !insertmacro CheckPatternWritable "decoder_*.dll"
    ${EndIf}
    ${If} $R9 == "ok"
      !insertmacro CheckPatternWritable "avformat-*.dll"
    ${EndIf}
    ${If} $R9 == "ok"
      !insertmacro CheckPatternWritable "avcodec-*.dll"
    ${EndIf}
    ${If} $R9 == "ok"
      !insertmacro CheckPatternWritable "avutil-*.dll"
    ${EndIf}
    ${If} $R9 == "ok"
      !insertmacro CheckPatternWritable "swscale-*.dll"
    ${EndIf}
    ${If} $R9 == "ok"
      !insertmacro CheckPatternWritable "swresample-*.dll"
    ${EndIf}
    ; Disco pieno: in silenzioso NSIS salterebbe i file che non riesce a scrivere.
    ${If} $R9 == "ok"
      System::Call 'kernel32::GetDiskFreeSpaceExW(w "$INSTDIR", *l .r3, p 0, p 0) i .r2'
      ${If} $2 <> 0
      ${AndIf} $3 L< 209715200 ; 200 MiB
        StrCpy $R9 "locked"
      ${EndIf}
    ${EndIf}
    ${If} $R9 == "locked"
      Exec '"$INSTDIR\${APP_EXE}"'
      SetErrorLevel 3
      Abort
    ${EndIf}
  ${EndIf}

  File "${STAGE}\zuer-gui.exe"
  ; Pulisce le DLL di versioni precedenti (plugin rimossi o FFmpeg con soname diverso)
  ; prima di estrarre quelle nuove. DOPO l'exe: a mano, con Zuer aperto, chi annulla
  ; all'avviso «file in uso» deve ritrovare l'installazione intatta.
  Delete "$INSTDIR\decoder_*.dll"
  Delete "$INSTDIR\avformat-*.dll"
  Delete "$INSTDIR\avcodec-*.dll"
  Delete "$INSTDIR\avutil-*.dll"
  Delete "$INSTDIR\swscale-*.dll"
  Delete "$INSTDIR\swresample-*.dll"
  File "${STAGE}\decoder_*.dll"
  File "${STAGE}\LICENSE.txt"
  File "${STAGE}\THIRD-PARTY-NOTICES.txt"
  ; PDFium (motore PDF, BSD/Apache): scripts/fetch-pdfium.sh.
  File "${STAGE}\pdfium.dll"
  File "${STAGE}\PDFium-LICENSE.txt"
!ifdef HAVE_FFMPEG
  ; DLL runtime FFmpeg (player video); versionate → wildcard.
  File "${STAGE}\avformat-*.dll"
  File "${STAGE}\avcodec-*.dll"
  File "${STAGE}\avutil-*.dll"
  File "${STAGE}\swscale-*.dll"
  File "${STAGE}\swresample-*.dll"
  File "${STAGE}\FFmpeg-LICENSE.txt"
  File "${STAGE}\FFmpeg-SOURCE.txt"
!endif
!ifdef HAVE_ICON
  File "${STAGE}\zuer.ico"
!endif

  ; ProgID: come Zuer apre un file (l'exe accetta il path come primo argomento).
  WriteRegStr HKCU "Software\Classes\${PROGID}" "" "$(TXT_DOCUMENT)"
!ifdef HAVE_ICON
  WriteRegStr HKCU "Software\Classes\${PROGID}\DefaultIcon" "" "$INSTDIR\zuer.ico"
!else
  WriteRegStr HKCU "Software\Classes\${PROGID}\DefaultIcon" "" "$INSTDIR\${APP_EXE},0"
!endif
  WriteRegStr HKCU "Software\Classes\${PROGID}\shell\open" "FriendlyAppName" "${APP}"
  WriteRegStr HKCU "Software\Classes\${PROGID}\shell\open\command" "" '"$INSTDIR\${APP_EXE}" "%1"'

  ; Capabilities: fa comparire Zuer nel pannello "App predefinite" di Windows.
  WriteRegStr HKCU "Software\${APP}\Capabilities" "ApplicationName" "${APP}"
  WriteRegStr HKCU "Software\${APP}\Capabilities" "ApplicationDescription" "$(TXT_DESCRIPTION)"
  WriteRegStr HKCU "Software\RegisteredApplications" "${APP}" "Software\${APP}\Capabilities"
  WriteRegStr HKCU "Software\${APP}" "InstallDir" "$INSTDIR"

  ; Registra tutte le estensioni note (OpenWithProgIds + FileAssociations).
  !insertmacro RegisterAssociations

  ; Notifica alla shell il cambio di associazioni.
  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, i 0, i 0)'

  ; Collegamenti nel menu Start.
  CreateDirectory "$SMPROGRAMS\${APP}"
  !insertmacro DeleteTranslatedShortcuts
  CreateShortcut  "$SMPROGRAMS\${APP}\${APP}.lnk" "$INSTDIR\${APP_EXE}"
  ; "Sfoglia": apre la home in Zuer (con le frecce si naviga la cartella), con
  ; hotkey GLOBALE Ctrl+Alt+Z via .lnk (Windows attiva le hotkey dei collegamenti
  ; solo in Start Menu/Desktop; Win+Z non è assegnabile a un .lnk e Ctrl+Z è
  ; l'Annulla di sistema — Ctrl+Alt+Z è la scelta sicura).
  CreateShortcut  "$SMPROGRAMS\${APP}\$(TXT_BROWSE).lnk" "$INSTDIR\${APP_EXE}" '"$PROFILE"' "" 0 SW_SHOWNORMAL "CTRL|ALT|Z" "$(TXT_BROWSE_HOME)"
  CreateShortcut  "$SMPROGRAMS\${APP}\$(TXT_UNINSTALL).lnk" "$INSTDIR\uninstall.exe"

  ; Uninstaller + voce in "App e funzionalità" (App installate).
  WriteUninstaller "$INSTDIR\uninstall.exe"
  WriteRegStr   HKCU "${UNINST_KEY}" "DisplayName"     "${APP}"
  WriteRegStr   HKCU "${UNINST_KEY}" "DisplayVersion"  "${VERSION}"
  WriteRegStr   HKCU "${UNINST_KEY}" "Publisher"       "${PUBLISHER}"
  WriteRegStr   HKCU "${UNINST_KEY}" "DisplayIcon"     "$INSTDIR\${APP_EXE}"
  WriteRegStr   HKCU "${UNINST_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr   HKCU "${UNINST_KEY}" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegStr   HKCU "${UNINST_KEY}" "QuietUninstallString" '"$INSTDIR\uninstall.exe" /S'
  WriteRegDWORD HKCU "${UNINST_KEY}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINST_KEY}" "NoRepair" 1
  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  IntFmt $0 "0x%08X" $0
  WriteRegDWORD HKCU "${UNINST_KEY}" "EstimatedSize" "$0"

  ; In modalità aggiornamento in-app (/S /UPDATE=<pid>) rilancia subito la nuova versione.
  ; Le installazioni normali (/S senza /UPDATE e GUI interattiva) non cambiano.
  ${If} $UpdatePid != ""
    Exec '"$INSTDIR\${APP_EXE}"'
  ${EndIf}
SectionEnd

; ── Disinstallazione ────────────────────────────────────────────────────────
Section "Uninstall"
  ; Associazioni prima dei file.
  !insertmacro UnregisterAssociations
  DeleteRegKey   HKCU "Software\Classes\${PROGID}"
  DeleteRegValue HKCU "Software\RegisteredApplications" "${APP}"
  DeleteRegKey   HKCU "Software\${APP}"
  DeleteRegKey   HKCU "${UNINST_KEY}"

  Delete "$INSTDIR\${APP_EXE}"
  Delete "$INSTDIR\decoder_*.dll"
  Delete "$INSTDIR\avformat-*.dll"
  Delete "$INSTDIR\avcodec-*.dll"
  Delete "$INSTDIR\avutil-*.dll"
  Delete "$INSTDIR\swscale-*.dll"
  Delete "$INSTDIR\swresample-*.dll"
  Delete "$INSTDIR\pdfium.dll"
  Delete "$INSTDIR\PDFium-LICENSE.txt"
  Delete "$INSTDIR\zuer.ico"
  Delete "$INSTDIR\LICENSE.txt"
  Delete "$INSTDIR\THIRD-PARTY-NOTICES.txt"
  Delete "$INSTDIR\FFmpeg-LICENSE.txt"
  Delete "$INSTDIR\FFmpeg-SOURCE.txt"
  Delete "$INSTDIR\uninstall.exe"
  RMDir  "$INSTDIR"

  Delete "$SMPROGRAMS\${APP}\${APP}.lnk"
  !insertmacro DeleteTranslatedShortcuts
  RMDir  "$SMPROGRAMS\${APP}"

  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, i 0, i 0)'
SectionEnd

@echo off
:: ===========================================================================
:: win2unix / w2u-abschalten.cmd - NICHT anklicken. Der Waechter
:: (rsyncd-watch.cmd) kopiert diese Datei bei der Selbstabschaltung nach
:: %ProgramData% und startet sie dort als eigene Einmal-Aufgabe
:: "win2unix-abschalten" unter SYSTEM (Issue #24).
::
:: Zu diesem Zeitpunkt ist die Firewall-Regel schon weg, die Aufgabe
:: win2unix-rsyncd wird gleich danach geloescht und rsync.exe beendet - der
:: Server ist aus. Hier geht es nur noch darum, den win2unix-Ordner zu
:: entfernen. Das ist "best effort": scheitert es, ist
:: nichts offen, es bleibt nur ein Ordner liegen. Der Vermerk in
:: %ProgramData%\win2unix-abgeschaltet.log sagt, was geschah.
::
:: Vorsicht vor dem naheliegenden "rd /s /q": wer die Dateien direkt auf den
:: Desktop oder nach C:\ entpackt hat, verloere fremde Daten. Deshalb:
::   - Schutzgitter: kein Laufwerksstamm, keine Systemordner, und
::     bin\rsync.exe UND rsyncd-loop.cmd muessen im Ordner liegen;
::   - geloescht wird nur nach Liste (was win2unix mitbringt oder anlegt),
::     danach "rd" OHNE /s - liegt Fremdes darin, bleibt der Ordner stehen.
:: Gesperrte Dateien (Cygwin-DLL, Virenscanner): bis zu 5 Versuche, 10 s
:: Abstand. Am Ende loescht der Helfer seine Aufgabe und sich selbst.
::
:: Ruecknahme: laeuft START waehrend der Wartezeit erneut (z.B. nach
:: install.ps1), loescht es w2u-abschalten.flag. Fehlt das Flag, beendet der
:: Helfer weder rsync.exe noch loescht er etwas - sonst traefe er den frisch
:: gestarteten Server. Geprueft wird bis unmittelbar vor dem ersten Loeschen;
:: danach (hoechstens ~1 min, 5 Runden) nicht mehr, weil die Runden das Flag
:: selbst mit loeschen.
::
:: Den Ordner bekommt er ueber die Beidatei w2u-abschalten.dir (eine Zeile,
:: der Pfad), nicht ueber Anfuehrungszeichen in schtasks /TR.
:: Flach (if/goto, keine (...)-Bloecke), reines ASCII, kein PowerShell.
:: ===========================================================================
set "_Pd=%ProgramData%"
if not defined _Pd set "_Pd=%SystemRoot%\Temp"
:: Weg aus dem win2unix-Ordner: ein cmd.exe, dessen Arbeitsordner er ist,
:: sperrt sein rd.
cd /d "%_Pd%"
set "_Note=%_Pd%\win2unix-abgeschaltet.log"
set "_DirFile=%_Pd%\w2u-abschalten.dir"
set "_Dir="
set "_Why="
set "_Round=0"
set "_Try=0"
if exist "%_DirFile%" set /p "_Dir=" <"%_DirFile%"

:: ---- Schutzgitter: im Zweifel nichts loeschen --------------------------------
set "_Why=kein Ordner in %_DirFile%"
if not defined _Dir goto Refuse
set "_Why=Laufwerksstamm"
if "%_Dir:~3%"=="" goto Refuse
set "_Why=Systemordner"
if /i "%_Dir%"=="%SystemRoot%" goto Refuse
if /i "%_Dir%"=="%ProgramFiles%" goto Refuse
if /i "%_Dir%"=="%USERPROFILE%" goto Refuse
if /i "%_Dir%"=="%_Pd%" goto Refuse
if /i "%_Dir%"=="%SystemDrive%\Users" goto Refuse
if /i "%_Dir%"=="%SystemDrive%\Windows" goto Refuse
set "_Why=kein win2unix-Ordner (bin\rsync.exe fehlt)"
if not exist "%_Dir%\bin\rsync.exe" goto Refuse
set "_Why=kein win2unix-Ordner (rsyncd-loop.cmd fehlt)"
if not exist "%_Dir%\rsyncd-loop.cmd" goto Refuse

:: ---- Warten, bis rsync.exe weg ist (hoechstens 2 min) ------------------------
:AwaitRsync
if not exist "%_Dir%\w2u-abschalten.flag" goto Revoked
tasklist /FI "IMAGENAME eq rsync.exe" /NH 2>nul | find /i "rsync.exe" >nul
if errorlevel 1 goto RsyncGone
if %_Try% GEQ 24 goto RsyncKill
ping -n 6 127.0.0.1 >nul
set /a _Try+=1
goto AwaitRsync

:RsyncKill
if not exist "%_Dir%\w2u-abschalten.flag" goto Revoked
taskkill /IM rsync.exe /F >nul 2>&1

:RsyncGone
:: Schleife und Waechter beenden ihr cmd.exe - deren Arbeitsordner ist der
:: win2unix-Ordner und sperrt sonst sein rd.
ping -n 16 127.0.0.1 >nul
if not exist "%_Dir%\w2u-abschalten.flag" goto Revoked

:: ---- Loeschen nach Liste, bis zu 5 Versuche -----------------------------------
:DelRound
set /a _Round+=1
rd /s /q "%_Dir%\bin" >nul 2>&1
rd /s /q "%_Dir%\etc" >nul 2>&1
for %%F in (START-RSYNC-SERVER.cmd STOP-RSYNC-SERVER.cmd rsyncd-loop.cmd rsyncd-watch.cmd w2u-abschalten.cmd install.ps1 rsyncd.head.template rsyncd.module.template rsyncd.task.template w2u-abschalten.task.template COPYING LICENSE.txt NOTICE.md VERIFICATION.txt rsyncd.conf rsyncd.lock rsyncd.pid rsyncd.log rsyncd-watch.ok) do del /f /q "%_Dir%\%%F" >nul 2>&1
del /f /q "%_Dir%\w2u-*" >nul 2>&1
rd "%_Dir%" >nul 2>&1
if not exist "%_Dir%\" goto Removed
if %_Round% LSS 5 goto DelRoundWait
goto Kept

:DelRoundWait
ping -n 11 127.0.0.1 >nul
goto DelRound

:Removed
>>"%_Note%" echo %date% %time% win2unix: Ordner "%_Dir%" entfernt (Versuch %_Round%).
goto Finish

:Kept
>>"%_Note%" echo %date% %time% win2unix: Ordner "%_Dir%" bleibt stehen - nach %_Round% Versuchen liegt darin noch:
dir /b /a "%_Dir%" >>"%_Note%" 2>&1
>>"%_Note%" echo %date% %time% win2unix: fremde oder gesperrte Dateien - von Hand pruefen und loeschen.
goto Finish

:Revoked
>>"%_Note%" echo %date% %time% win2unix: Abschaltung zurueckgenommen (w2u-abschalten.flag fehlt, START lief erneut) - "%_Dir%" bleibt, rsync.exe laeuft weiter.
goto Finish

:Refuse
>>"%_Note%" echo %date% %time% win2unix: Ordner wird NICHT geloescht (%_Why%): "%_Dir%"

:Finish
>>"%_Note%" echo %date% %time% win2unix: Helfer fertig, Aufgabe win2unix-abschalten wird entfernt.
:: Beidatei VOR der eigenen Aufgabe: beendet das Loeschen der laufenden
:: Aufgabe diesen Helfer (ungeprueft), bleibt hoechstens er selbst liegen.
del /f /q "%_DirFile%" >nul 2>&1
schtasks /Delete /TN "win2unix-abschalten" /F >nul 2>&1
:: Letzte Zeile: der Helfer loescht sich selbst. Die Meldung "Batchdatei
:: nicht gefunden" danach ist harmlos.
del /f /q "%~f0"

@echo off
:: ===========================================================================
:: win2unix / rsyncd-watch.cmd - NICHT anklicken. rsyncd-loop.cmd startet den
:: Waechter einmal im Hintergrund derselben geplanten Aufgabe.
::
:: Warum: Im Ernstfall lebte rsync.exe weiter und hielt Port 873, nahm aber
:: keine Verbindung mehr an - nicht einmal von 127.0.0.1. rsyncd-loop.cmd
:: startet nur neu, wenn rsync.exe ENDET; so stand der Transfer tagelang.
::
:: Was er tut: alle _Every Sekunden die Modulliste ueber 127.0.0.1 abfragen.
:: Gesund ist rc 0 - auch bei vollem "max connections", die Liste belegt
:: keinen Platz. Nach _MaxFail Fehlschlaegen in Folge beendet er ALLE
:: rsync.exe (Daemon samt Kindern, laufende Transfers brechen ab und werden
:: vom Linux-Ziel fortgesetzt); den Neustart macht die Schleife nach 60 s.
::
:: Flach mit "if errorlevel" und goto, ohne (...)-Bloecke: %errorlevel% und
:: %_Fail% in einem Block wuerden beim Einlesen eingesetzt, nicht beim Lauf.
:: rsyncd.pid hilft nicht: dort steht die Cygwin-PID, nicht die von Windows.
::
:: Die Probe laeuft im Hintergrund (diese Datei mit Argument "probe") und
:: meldet Erfolg per Datei. Klemmt Cygwin selbst, haengt auch sie trotz
:: --timeout - dann bleibt die Datei aus, und nach _ProbeWait Sekunden zaehlt
:: das als Fehlschlag. Haengende Proben beendet der naechste Eingriff mit.
::
:: Selbstabschaltung (Issue #24, docs/issue-24-auto-abschalten.md): kommt
:: _IdleDays Tage lang keine Verbindung von aussen (Linux listet, uebertraegt
:: oder fragt die Modulliste ab), schaltet der Waechter den Server ab: Vermerk
:: in %ProgramData%\win2unix-abgeschaltet.log und im Ereignisprotokoll,
:: Aufgabe weg, Firewall-Regel weg, rsync.exe beendet, und ein Helfer
:: (w2u-abschalten.cmd) loescht danach diesen Ordner. Wer vergisst, STOP
:: aufzurufen, laesst so kein offenes Loch auf Dauer stehen.
::
:: Frist in KALENDERTAGEN (Issue #25): Beginn der Frist ist das Aenderungsdatum
:: der Stempeldatei w2u-idle.stamp. Sie wird bei START und bei jedem Zugriff
:: von aussen neu geschrieben; "forfiles /D -N" vergleicht das Datum selbst
:: (kein Kalenderdatum in cmd, unabhaengig vom Gebietsschema, kein wmic). Zeit,
:: in der der Rechner aus ist oder schlaeft, zaehlt also mit.
:: Zusaetzlich bleibt der Laufzeitzaehler als UNTERGRENZE: abgeschaltet wird
:: nur, wenn der Stempel _IdleDays Tage alt ist UND der Waechter seit dem
:: letzten Zugriff mindestens _IdleMinDays Tage gelaufen ist - eine
:: vorgestellte Systemuhr schaltet nicht sofort ab. Fail-closed: fehlt der
:: Stempel, oder ist forfiles nicht benutzbar, gilt die Frist als abgelaufen
:: (es greift dann die Mindest-Laufzeit), statt ewig weiterzulaufen.
:: Der Zaehler: w2u-idle.txt (Zeile 1: Sekunden, Zeile 2: zuletzt gesehene Zahl
:: der Verbindungen von aussen), in JEDEM Zyklus neu gelesen - START loescht
:: ihn zum Zuruecksetzen, er uebersteht einen Neustart. Ein Zugriff ist eine neue Zeile
:: "] connect" + " from" im rsyncd.log, deren Adresse nicht Loopback ist -
:: die eigenen Proben ueber 127.0.0.1 zaehlen nicht. Eigene Logtexte dieses
:: Waechters duerfen diese Zeichenfolge NIE enthalten, sonst zaehlte er sich
:: selbst (Statik-Test S4). Ein unlesbarer, leerer oder unplausibler
:: Zaehler gilt als 0 (die Mindest-Laufzeit beginnt neu), der Stempel wird
:: davon nicht beruehrt.
:: ===========================================================================
cd /d "%~dp0"
set "_Every=300"
set "_MaxFail=3"
set "_Grace=120"
set "_ConTimeout=15"
set "_IoTimeout=30"
set "_ProbeWait=60"
set "_OkFile=rsyncd-watch.ok"
set "_Fail=0"
set "_IdleDays=30"
set "_IdleFile=w2u-idle.txt"
set "_StampFile=w2u-idle.stamp"
set "_IdleMinDays=7"
set "_IdleTmp=w2u-idle.tmp"
set "_ConnTmp=w2u-conn.tmp"
set "_StopFlag=w2u-abschalten.flag"
set "_Pd=%ProgramData%"
if not defined _Pd set "_Pd=%SystemRoot%\Temp"
set "_Note=%_Pd%\win2unix-abgeschaltet.log"
set /a _EveryPing=_Every+1
set /a _GracePing=_Grace+1
set /a _IdleMax=_IdleDays*86400
set /a _IdleCap=_IdleMax+2*_Every
set /a _IdleMin=_IdleMinDays*86400
set "_Waited=0"
if "%~1"=="probe" goto Probe

>>"rsyncd.log" echo %date% %time% [win2unix] Waechter gestartet: prueft alle %_Every% s, greift nach %_MaxFail% Fehlschlaegen ein, schaltet nach %_IdleDays% Tagen ohne Zugriff von aussen ab
ping -n %_GracePing% 127.0.0.1 >nul

:Check
:: STOP-RSYNC-SERVER.cmd loescht die Aufgabe. Ob schtasks /End auch diesen
:: Kindprozess beendet, ist nicht garantiert - ohne Aufgabe endet er selbst,
:: statt einen spaeter von Hand gestarteten Server abzuschiessen.
schtasks /Query /TN "win2unix-rsyncd" >nul 2>&1
if errorlevel 1 exit /b 0
del /q "%_OkFile%" >nul 2>&1
start "" /b cmd /c "%~f0" probe
set "_Waited=0"

:AwaitProbe
if exist "%_OkFile%" goto Healthy
if %_Waited% GEQ %_ProbeWait% goto Failed
ping -n 6 127.0.0.1 >nul
set /a _Waited+=5
goto AwaitProbe

:Healthy
del /q "%_OkFile%" >nul 2>&1
set "_Fail=0"
goto Idle

:Failed
set /a _Fail+=1
>>"rsyncd.log" echo %date% %time% [win2unix] Waechter: rsync://127.0.0.1/ antwortet nicht (Fehlversuch %_Fail% von %_MaxFail%)
if %_Fail% LSS %_MaxFail% goto Idle
>>"rsyncd.log" echo %date% %time% [win2unix] Waechter: Daemon haengt - beende alle rsync.exe, die Schleife startet ihn neu
taskkill /IM rsync.exe /F >nul 2>&1
set "_Fail=0"
:: Die Schleife wartet 60 s vor dem Neustart - erst danach wieder pruefen.
ping -n %_GracePing% 127.0.0.1 >nul

:Idle
:: Leerlauf-Frist (Issue #24). Variablen leeren, BEVOR gelesen wird: set /p
:: laesst eine Variable unveraendert, wenn die Datei fehlt oder leer ist - der
:: Wert des letzten Zyklus ueberlebte sonst das Loeschen durch START.
set "_Idle="
set "_Base="
call :CountConn
if not exist "%_IdleFile%" goto IdleReset
:: Nur Ziffern erlaubt. Geprueft wird die DATEI per findstr, nicht die
:: Variable: so wird kein fremder Inhalt je als Befehlszeile ausgewertet.
findstr /R /V /X /C:"[0123456789]*" "%_IdleFile%" >nul 2>&1
if not errorlevel 1 goto IdleBad
set /p "_Idle=" <"%_IdleFile%"
for /f "usebackq skip=1 delims=" %%L in ("%_IdleFile%") do if not defined _Base set "_Base=%%L"
if not defined _Idle goto IdleReset
:: Mehr als 9 Stellen sprengt set /a (32 bit); eine fuehrende Null hiesse
:: oktal. Beides schreibt der Waechter nie selbst - also kaputt: 0.
if not "%_Idle:~9%"=="" goto IdleReset
if not "%_Idle:~1%"=="" if "%_Idle:~0,1%"=="0" goto IdleReset
:: Nur eine Zeile (z.B. von Hand fuer die Abnahme geschrieben): Basis ist die
:: aktuelle Zahl, der Zaehler bleibt.
if not defined _Base set "_Base=%_Conn%"
if not "%_Base:~9%"=="" goto IdleReset
if not "%_Base:~1%"=="" if "%_Base:~0,1%"=="0" goto IdleReset
:: Mehr Verbindungen als beim letzten Mal: Zugriff von aussen. Weniger: das
:: Log wurde gekuerzt oder ersetzt - auch das setzt zurueck (bewusst: das tut
:: nur ein Mensch, und eine laengere Frist ist der harmlose Fehler).
if %_Conn% GTR %_Base% goto IdleAccess
if %_Conn% LSS %_Base% goto IdleAccess
:: Tatsaechliche Dauer des Zyklus: Pause plus Wartezeit auf die Probe.
set /a _Idle+=_Every+_Waited
:: Ein Zyklus kann nicht mehr hinzufuegen - groesser heisst manipuliert/kaputt.
if %_Idle% GTR %_IdleCap% goto IdleReset
goto IdleSave

:IdleAccess
:: Zugriff von aussen: die Stempeldatei neu schreiben - ihr Aenderungsdatum IST
:: der Beginn der Frist (Kalendertage, Issue #25). Gelingt das nicht, bleibt
:: der alte Stempel oder keiner: das gilt als abgelaufen (fail-closed), nach
:: der Mindest-Laufzeit schaltet der Waechter dann ab. NUR hier wird der Stempel
:: erneuert (nicht bei einem beschaedigten Zaehler, siehe :IdleBad).
call :TouchStamp
goto IdleReset

:IdleBad
:: Sichtbar machen, warum die Frist neu beginnt - typisch: von Hand mit
:: "echo 2591900 > w2u-idle.txt" (Leerzeichen am Ende) oder per PowerShell
:: (UTF-16) geschrieben. Richtig in cmd: >w2u-idle.txt echo 2591900
>>"rsyncd.log" echo %date% %time% [win2unix] Waechter: %_IdleFile% enthaelt nicht nur Ziffern - Leerlauf-Frist beginnt neu

:IdleReset
set "_Idle=0"

:IdleSave
:: Erst Zwischendatei, dann move: nach einem Stromausfall liegt kein halber
:: Stand da (und fiele sonst unter "unlesbar -> 0").
>"%_IdleTmp%" echo %_Idle%
>>"%_IdleTmp%" echo %_Conn%
move /y "%_IdleTmp%" "%_IdleFile%" >nul 2>&1
:: Zwei Bedingungen, beide noetig (Issue #25): die Mindest-Laufzeit (Zaehler,
:: Untergrenze gegen eine vorgestellte Systemuhr) UND der Kalender (Stempel
:: aelter als _IdleDays Tage). Erst die billige, dann forfiles.
if %_Idle% LSS %_IdleMin% goto Wait
call :CalExpired
if not defined _Expired goto Wait
:: Frist abgelaufen. Unmittelbar davor noch einmal zaehlen: startet gerade
:: jetzt ein Transfer, wird NICHT abgeschaltet.
set "_Seen=%_Conn%"
call :CountConn
if "%_Conn%"=="%_Seen%" goto Shutdown
call :TouchStamp
>"%_IdleTmp%" echo 0
>>"%_IdleTmp%" echo %_Conn%
move /y "%_IdleTmp%" "%_IdleFile%" >nul 2>&1

:Wait
ping -n %_EveryPing% 127.0.0.1 >nul
goto Check

:Shutdown
:: Reihenfolge (Review): erst alles, was der Waechter SELBST tun muss, dann
:: die eigene Aufgabe loeschen. Ob schtasks /Delete auf die laufende Aufgabe
:: ihren Prozessbaum mitbeendet, ist ungeprueft (kein Windows zum Testen) -
:: endete der Waechter dort, ist trotzdem schon alles erledigt:
:: Vermerk, Flag (die Schleife startet rsync.exe dann nicht neu), Firewall-
:: Regel weg, Helfer kopieren, als EIGENE Einmal-Aufgabe anlegen und starten
:: (die Aufgabenplanung kann Kindprozesse einer endenden Aufgabe mitbeenden,
:: start /b ueberlebte das wohl nicht), dann Aufgabe loeschen (ohne /End -
:: das traefe sicher den eigenen Prozessbaum) und rsync.exe beenden. Der
:: Helfer wartet selbst, bis rsync.exe weg ist.
>>"%_Note%" echo %date% %time% win2unix: rsync-Server in "%CD%" abgeschaltet - %_IdleDays% Tage ohne Zugriff von aussen (Leerlauf %_Idle% s). Aufgabe, Firewall-Regel und rsync.exe werden entfernt, der Ordner wird geloescht.
eventcreate /L APPLICATION /T INFORMATION /SO win2unix /ID 24 /D "win2unix: rsync-Server in %CD% nach %_IdleDays% Tagen ohne Zugriff von aussen abgeschaltet, Ordner wird geloescht. Vermerk: %_Note%" >nul 2>&1
>>"rsyncd.log" echo %date% %time% [win2unix] Waechter: %_IdleDays% Tage ohne Zugriff von aussen - schalte den Server ab
>"%_StopFlag%" echo abschalten
netsh advfirewall firewall delete rule name="win2unix rsync" >nul 2>&1
if errorlevel 1 >>"%_Note%" echo %date% %time% win2unix: Firewall-Regel "win2unix rsync" liess sich nicht loeschen (oder fehlte)
copy /y "w2u-abschalten.cmd" "%_Pd%\w2u-abschalten.cmd" >nul 2>&1
:: "cd" ohne Argument gibt den Ordner aus - anders als "echo %CD%" auch dann
:: vollstaendig, wenn der Pfad ein & enthaelt.
>"%_Pd%\w2u-abschalten.dir" cd
:: Zuerst die Aufgabe aus der XML, die START vorbereitet hat (Akku-Bedingungen
:: aus - ein schlichtes /Create startet auf einem Laptop im Akkubetrieb still
:: nicht). Fehlt sie (aelteres START) oder scheitert sie: schlichtes /Create.
schtasks /Create /TN "win2unix-abschalten" /XML "%~dp0w2u-abschalten.xml" /F >nul 2>&1
if not errorlevel 1 goto ShutdownRun
schtasks /Create /TN "win2unix-abschalten" /SC ONCE /ST 00:00 /RU SYSTEM /RL HIGHEST /TR "%_Pd%\w2u-abschalten.cmd" /F >nul 2>&1
if errorlevel 1 goto ShutdownFallback

:ShutdownRun
schtasks /Run /TN "win2unix-abschalten" >nul 2>&1
if errorlevel 1 goto ShutdownFallback
>>"%_Note%" echo %date% %time% win2unix: Helfer zum Loeschen des Ordners als Aufgabe win2unix-abschalten gestartet
goto ShutdownDel

:ShutdownFallback
>>"%_Note%" echo %date% %time% win2unix: Helfer ohne eigene Aufgabe gestartet (schtasks scheiterte)
start "" cmd /c "%_Pd%\w2u-abschalten.cmd"

:ShutdownDel
schtasks /Delete /TN "win2unix-rsyncd" /F >nul 2>&1
if errorlevel 1 >>"%_Note%" echo %date% %time% win2unix: Aufgabe win2unix-rsyncd liess sich nicht loeschen
taskkill /IM rsync.exe /F >nul 2>&1
exit /b 0

:Probe
:: Hintergrund-Probe: nur exakt rc 0 ist gesund ("if errorlevel 1" waere bei
:: einem negativen Code falsch). Die Frist zaehlt der Waechter, nicht sie.
bin\rsync.exe --contimeout=%_ConTimeout% --timeout=%_IoTimeout% rsync://127.0.0.1/ >nul 2>&1
if not "%errorlevel%"=="0" exit /b 1
>"%_OkFile%" echo ok
exit /b 0

:TouchStamp
:: Stempel neu schreiben = Frist beginnt jetzt (Datum macht das Dateisystem,
:: kein Kalenderdatum in cmd).
>"%_StampFile%" echo stamp
exit /b 0

:CalExpired
:: _Expired gesetzt = Stempel ist _IdleDays Kalendertage oder aelter ODER die
:: Zeitquelle ist nicht lesbar. forfiles /D -N trifft Dateien, deren
:: Aenderungsdatum N Tage oder mehr zurueckliegt (N als Zahl, unabhaengig vom
:: Gebietsschema). forfiles meldet "nicht gefunden" und "kann ich nicht" beide
:: mit rc 1; deshalb zuerst ohne /D: scheitert schon das (kein Stempel, kein
:: forfiles, keine Rechte), ist die Zeitquelle unbrauchbar und es gilt als
:: abgelaufen - fail-closed, abschalten statt ewig weiterlaufen.
set "_Expired="
forfiles /P . /M "%_StampFile%" >nul 2>&1
if errorlevel 1 set "_Expired=1"
if defined _Expired exit /b 0
forfiles /P . /M "%_StampFile%" /D -%_IdleDays% >nul 2>&1
if not errorlevel 1 set "_Expired=1"
exit /b 0

:CountConn
:: Zahl der Verbindungen von aussen im rsyncd.log nach _Conn. Je Loopback-
:: Muster ein eigenes findstr /V (vorsorglich: mehrere /C: in EINEM findstr
:: sollen bei unterschiedlich langen Mustern Treffer verfehlen koennen - hier
:: nicht gemessen, es gibt kein Windows zum Testen). Gezaehlt wird ueber
:: eine Datei statt for /f: keine ^|-Maskierung. Fehlt das Log: 0.
set "_Conn=0"
del /q "%_ConnTmp%" >nul 2>&1
findstr /L /C:"] connect from " "rsyncd.log" 2>nul | findstr /V /L /I /C:"(127.0.0.1)" | findstr /V /L /I /C:"(::1)" | findstr /V /L /I /C:"(::ffff:127.0.0.1)" | find /c /v "" >"%_ConnTmp%"
if exist "%_ConnTmp%" set /p "_Conn=" <"%_ConnTmp%"
del /q "%_ConnTmp%" >nul 2>&1
if not defined _Conn set "_Conn=0"
exit /b 0

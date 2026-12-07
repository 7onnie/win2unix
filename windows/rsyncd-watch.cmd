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
set /a _EveryPing=_Every+1
set /a _GracePing=_Grace+1
if "%~1"=="probe" goto Probe

>>"rsyncd.log" echo %date% %time% [win2unix] Waechter gestartet: prueft alle %_Every% s, greift nach %_MaxFail% Fehlschlaegen ein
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
goto Wait

:Failed
set /a _Fail+=1
>>"rsyncd.log" echo %date% %time% [win2unix] Waechter: rsync://127.0.0.1/ antwortet nicht (Fehlversuch %_Fail% von %_MaxFail%)
if %_Fail% LSS %_MaxFail% goto Wait
>>"rsyncd.log" echo %date% %time% [win2unix] Waechter: Daemon haengt - beende alle rsync.exe, die Schleife startet ihn neu
taskkill /IM rsync.exe /F >nul 2>&1
set "_Fail=0"
:: Die Schleife wartet 60 s vor dem Neustart - erst danach wieder pruefen.
ping -n %_GracePing% 127.0.0.1 >nul

:Wait
ping -n %_EveryPing% 127.0.0.1 >nul
goto Check

:Probe
:: Hintergrund-Probe: nur exakt rc 0 ist gesund ("if errorlevel 1" waere bei
:: einem negativen Code falsch). Die Frist zaehlt der Waechter, nicht sie.
bin\rsync.exe --contimeout=%_ConTimeout% --timeout=%_IoTimeout% rsync://127.0.0.1/ >nul 2>&1
if not "%errorlevel%"=="0" exit /b 1
>"%_OkFile%" echo ok
exit /b 0

#!/usr/bin/env bash
# Issue #24: die Windows-Quelle schaltet sich nach _IdleDays Tagen ohne Zugriff
# von aussen selbst ab (Aufgabe, Firewall-Regel, rsync.exe, Ordner).
#
# Es gibt hier kein Windows und kein wine - der cmd-Kontrollfluss wird am Text
# festgenagelt (S1-S17 der Spec docs/issue-24-auto-abschalten.md). Ausfuehrbar
# geprueft wird, was sich aus den ausgelieferten Dateien ziehen laesst:
#   M2  die Filtermuster des Waechters gegen synthetische Logzeilen
#   M3  die Loeschliste des Helfers gegen alle Dateien des Bundles
#   M11 die Zaehlerentscheidung als bash-Nachbildung, deren Vergleiche
#       statisch gegen die .cmd abgeglichen werden
# Alle Zeilenpruefungen laufen auf einer Kopie OHNE CR: auf CRLF-Dateien
# passt ein Muster mit '$' sonst nie, und eine Pruefung "kommt nicht vor"
# waere still immer gruen.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"

_Win="$_Root/windows"
_Tmp="$(mktemp -d)"
trap 'rm -rf "$_Tmp"' EXIT

# CR-freie Kopien, ohne ::-Kommentarzeilen (die duerfen alles erwaehnen)
for _F in rsyncd-watch.cmd rsyncd-loop.cmd w2u-abschalten.cmd START-RSYNC-SERVER.cmd STOP-RSYNC-SERVER.cmd; do
    if [ -f "$_Win/$_F" ]; then
        tr -d '\r' < "$_Win/$_F" | sed 's/^[[:space:]]*::.*$//' > "$_Tmp/$_F"
    else
        : > "$_Tmp/$_F"
    fi
done
_W="$_Tmp/rsyncd-watch.cmd"
_L="$_Tmp/rsyncd-loop.cmd"
_H="$_Tmp/w2u-abschalten.cmd"
_S="$_Tmp/START-RSYNC-SERVER.cmd"
_P="$_Tmp/STOP-RSYNC-SERVER.cmd"

# Erste Zeilennummer, deren Zeile die Zeichenkette ENTHAELT (fest, kein Regex).
# Ab Zeile $3 (Vorgabe 1). Leer, wenn es sie nicht gibt.
# Die Nadel geht per ENVIRON hinein, nicht per -v: awk -v wertet Backslashes
# aus, aus "bin\rsync.exe" wuerde "bin<CR>sync.exe".
ln_of() {
    W24_N="$2" awk -v _From="${3:-1}" 'NR >= _From && index($0, ENVIRON["W24_N"]) > 0 { print NR; exit }' "$1"
}
# Letzte Zeilennummer mit der Zeichenkette.
ln_last() {
    W24_N="$2" awk 'index($0, ENVIRON["W24_N"]) > 0 { _L = NR } END { if (_L) print _L }' "$1"
}
has() {
    if grep -qF -- "$2" "$1" 2>/dev/null; then
        printf 'ja'
    else
        printf 'nein'
    fi
}
# a < b < c ..., alle Zahlen vorhanden. Eine fehlende Zeile ist ROT, nicht
# eine leere Zahl, die den Vergleich durchrutscht.
ordered() {
    local _Prev="" _X
    for _X in "$@"; do
        case "$_X" in
            ''|*[!0-9]*) printf 'nein'; return 0 ;;
        esac
        if [ -n "$_Prev" ] && [ "$_X" -le "$_Prev" ]; then
            printf 'nein'
            return 0
        fi
        _Prev="$_X"
    done
    printf 'ja'
}

[ -f "$_Win/w2u-abschalten.cmd" ] && _Has=ja || _Has=nein
t_assert_eq "ja" "$_Has" "windows/w2u-abschalten.cmd existiert (Helfer zum Loeschen des Ordners)"

# ---- S1: Frist als Variable ----------------------------------------------------
t_assert_eq "1" "$(tr -d '\r' < "$_Win/rsyncd-watch.cmd" | grep -c 'set "_IdleDays=')" "S1 _IdleDays steht genau einmal im Waechter (auch nicht in Kommentaren - START liest die Zahl dort aus)"
t_assert_eq "ja" "$(grep -qx 'set "_IdleDays=30"' "$_W" && echo ja || echo nein)" "S1 set \"_IdleDays=30\" nicht eingerueckt"
t_assert_eq "ja" "$(has "$_W" 'set /a _IdleMax=_IdleDays*86400')" "Grenze in Sekunden aus _IdleDays"
t_assert_eq "ja" "$(has "$_W" 'set "_IdleFile=w2u-idle.txt"')" "Zaehlerdatei w2u-idle.txt"

# ---- S2 + Persistenz: Zaehler je Zyklus aus der Datei, Ergebnis in die Datei ----
_Check="$(ln_of "$_W" ':Check')"
_End="$(ln_last "$_W" 'goto Check')"
_Clear="$(ln_of "$_W" 'set "_Idle="' "${_Check:-1}")"
_Read="$(ln_of "$_W" 'set /p "_Idle=" <"%_IdleFile%"' "${_Check:-1}")"
_Write="$(ln_of "$_W" 'move /y "%_IdleTmp%" "%_IdleFile%"' "${_Check:-1}")"
t_assert_eq "ja" "$(ordered "$_Check" "$_Clear" "$_Read" "$_End")" "S2 Zaehler wird INNERHALB der Schleife gelesen, nach dem Leeren der Variablen"
# Geschrieben werden muss VOR der Entscheidung "unter der Grenze -> warten" -
# sonst landet der fortgeschriebene Stand nur im Speicher und geht verloren.
_Lim0="$(ln_of "$_W" 'if %_Idle% LSS %_IdleMin% goto Wait')"
t_assert_eq "ja" "$(ordered "$_Check" "$_Read" "$_Write" "$_Lim0" "$_End")" "Persistenz: Zaehler wird je Zyklus in die Datei geschrieben, vor dem Warten"
_First="$(ln_of "$_W" '%_IdleFile%')"
t_assert_eq "ja" "$(ordered "$_Check" "$_First")" "S2 kein Lesen der Zaehlerdatei vor :Check (Wert im Speicher ueberschriebe den Reset durch START)"
t_assert_eq "ja" "$(has "$_W" '>"%_IdleTmp%" echo %_Idle%')" "Zaehler erst in Zwischendatei, dann move"
t_assert_eq "ja" "$(has "$_W" 'findstr /R /V /X /C:"[0123456789]*" "%_IdleFile%"')" "nicht-numerischer Inhalt der Zaehlerdatei wird erkannt"
_Bad="$(ln_of "$_W" ':IdleBad')"
_BadLog="$(ln_of "$_W" 'enthaelt nicht nur Ziffern' "${_Bad:-1}")"
_Rst="$(ln_of "$_W" ':IdleReset')"
t_assert_eq "ja" "$(ordered "$_Bad" "$_BadLog" "$_Rst")" "unlesbarer Zaehler wird im rsyncd.log vermerkt, dann 0"
t_assert_eq "ja" "$(has "$_W" 'if not defined _Base set "_Base=%_Conn%"')" "fehlende zweite Zeile: Basis = aktuelle Zahl, Zaehler bleibt (Abnahme schreibt nur eine Zeile)"

# ---- S3 / M2: Filter fuer Zugriffe von aussen -------------------------------------
_FLine="$(grep -F '/C:"] connect from "' "$_W" | head -n 1)"
t_assert_contains "$_FLine" '/C:"(127.0.0.1)"' "S3 Filter schliesst (127.0.0.1) aus"
t_assert_contains "$_FLine" '/C:"(::1)"' "S3 Filter schliesst (::1) aus"
t_assert_contains "$_FLine" '/C:"(::ffff:127.0.0.1)"' "S3 Filter schliesst (::ffff:127.0.0.1) aus"
t_assert_contains "$_FLine" 'find /c /v ""' "S3 Filter zaehlt die Zeilen"

# Wendet die Filterzeile des AUSGELIEFERTEN Waechters auf eine Logdatei an:
# jedes findstr-Glied wird ein grep -F (mit /V: -v, mit /I: -i), find /c zaehlt.
. "$_Here/lib/waechter_filter.sh" 2>/dev/null || true
if command -v wf_count >/dev/null 2>&1; then
    cat > "$_Tmp/log" <<'EOF'
2026/12/18 14:19:36 [43661] connect from localhost (127.0.0.1)
2026/12/18 14:19:36 [43661] module-list request from localhost (127.0.0.1)
2026/12/18 14:19:37 [43662] connect from localhost (::1)
2026/12/18 14:19:38 [43663] connect from UNKNOWN (::ffff:127.0.0.1)
2026/12/18 14:19:39 [43664] connect from UNKNOWN (192.168.2.104)
2026/12/18 14:19:39 [43664] rsync on c/ from UNKNOWN (192.168.2.104)
2026/12/18 14:19:40 [43665] connect from tomedo.fritz.box (10.2.16.104)
2026/12/18 14:19:41 [43666] connect from UNKNOWN (fe80::1)
18.12.2026 14:20:00,12 [win2unix] Waechter: rsync://127.0.0.1/ antwortet nicht (Fehlversuch 1 von 3)
EOF
    printf '2026/12/18 14:19:42 [43667] connect from UNKNOWN (192.168.2.105)\r\n' >> "$_Tmp/log"
    t_assert_eq "4" "$(wf_count "$_W" "$_Tmp/log")" "M2 genau die vier Verbindungen von aussen zaehlen (LAN v4, Name, IPv6, CRLF)"
    grep -v '192\.\|10\.2\.\|fe80' "$_Tmp/log" > "$_Tmp/log.lo"
    t_assert_eq "0" "$(wf_count "$_W" "$_Tmp/log.lo")" "M2 nur Loopback (127.0.0.1, ::1, ::ffff:127.0.0.1) und Waechterzeilen: 0"
    t_assert_eq "0" "$(wf_count "$_W" "$_Tmp/fehlt.log")" "M2 fehlendes Log: 0"
else
    t_assert_eq "ja" "nein" "M2 tests/lib/waechter_filter.sh vorhanden"
fi

# ---- S4: der Waechter zaehlt sich nicht selbst -------------------------------------
_Self=0
for _F in "$_W" "$_L" "$_H"; do
    _N="$(grep -i 'echo' "$_F" | grep -c 'connect from')" || _N=0
    _Self=$((_Self + _N))
done
t_assert_eq "0" "$_Self" "S4 kein eigener Logtext enthaelt 'connect from'"

# ---- S5 / M11: Entscheidung -----------------------------------------------------
t_assert_eq "ja" "$(has "$_W" 'set /a _IdleCap=_IdleMax+2*_Every')" "S5 Plausibilitaetsgrenze = Frist + zwei Zyklen"
# Die Vergleiche der .cmd, Zeile fuer Zeile. Genau diese Operatoren bildet
# w24_decide unten nach; aendert sich einer, wird dieser Block rot.
t_assert_eq "ja" "$(has "$_W" 'set /a _Idle+=_Every+_Waited')" "M11 gleich -> Zyklusdauer dazu"
t_assert_eq "ja" "$(has "$_W" 'if %_Idle% GTR %_IdleCap% goto IdleReset')" "M11 unplausibel grosser Zaehler -> 0"
t_assert_eq "ja" "$(has "$_W" 'if %_Idle% LSS %_IdleMin% goto Wait')" "M11 unter der Mindest-Laufzeit -> weiter warten"
t_assert_eq "ja" "$(has "$_W" 'set /a _IdleMin=_IdleMinDays*86400')" "Issue #25: Mindest-Laufzeit aus _IdleMinDays"
t_assert_eq "ja" "$(grep -qx 'set "_IdleMinDays=7"' "$_W" && echo ja || echo nein)" "Issue #25: Mindest-Laufzeit 7 Tage (Untergrenze gegen vorgestellte Uhr)"
t_assert_eq "ja" "$(has "$_W" 'if %_Conn% GTR %_Base% goto IdleAccess')" "Issue #25: mehr Verbindungen -> Zugriff (Stempel neu)"
t_assert_eq "ja" "$(has "$_W" 'if %_Conn% LSS %_Base% goto IdleAccess')" "Issue #25: weniger Verbindungen -> Zugriff (Stempel neu)"
t_assert_eq "ja" "$(has "$_W" 'if not "%_Idle:~9%"=="" goto IdleReset')" "M11 mehr als 9 Stellen -> 0 (32 bit)"
t_assert_eq "ja" "$(has "$_W" 'if "%_Idle:~0,1%"=="0" goto IdleReset')" "M11 fuehrende Null (oktal in set /a) -> 0"

# bash-Nachbildung von :Idle. Eingabe: Dateiinhalt (Zeilen mit \n), aktuelle
# Zahl, Wartezeit der Probe. Ausgabe: "<idle> <basis> <aktion>".
# $4 = Alter des Stempels in Tagen, "fehlt" (kein Stempel / forfiles unbrauchbar
# -> fail-closed: gilt als abgelaufen) oder leer = 0 (frisch). Ein Zugriff
# (Verbindungszahl aendert sich) schreibt den Stempel neu: Alter 0.
w24_decide() {
    local _Content="$1" _Conn="$2" _Waited="$3" _Age="${4:-0}" _Every=300 _Days=30 _MinDays=7
    local _Max=$((_Days * 86400)) _Min=$((_MinDays * 86400)) _Cap _Idle="" _Base="" _Reset=nein _L1 _L2 _Access=nein _Exp=nein
    _Cap=$((_Max + 2 * _Every))
    if [ "$_Content" = "<fehlt>" ]; then
        _Reset=ja
    elif printf '%s' "$_Content" | grep -qv '^[0-9]*$'; then
        _Reset=ja
    else
        _L1="$(printf '%s\n' "$_Content" | sed -n 1p)"
        _L2="$(printf '%s\n' "$_Content" | sed -n 2p)"
        _Idle="$_L1"
        _Base="$_L2"
        [ -n "$_Idle" ] || _Reset=ja
        [ "${#_Idle}" -le 9 ] || _Reset=ja
        case "$_Idle" in 0?*) _Reset=ja ;; esac
        [ -n "$_Base" ] || _Base="$_Conn"
        [ "${#_Base}" -le 9 ] || _Reset=ja
        case "$_Base" in 0?*) _Reset=ja ;; esac
    fi
    if [ "$_Reset" = "nein" ]; then
        if [ "$_Conn" -gt "$_Base" ] || [ "$_Conn" -lt "$_Base" ]; then
            _Reset=ja
            _Access=ja
        fi
    fi
    if [ "$_Reset" = "nein" ]; then
        _Idle=$((_Idle + _Every + _Waited))
        [ "$_Idle" -gt "$_Cap" ] && _Reset=ja
    fi
    [ "$_Reset" = "ja" ] && _Idle=0
    [ "$_Access" = "ja" ] && _Age=0
    if [ "$_Age" = "fehlt" ] || [ "$_Age" -ge "$_Days" ]; then
        _Exp=ja
    fi
    if [ "$_Idle" -ge "$_Min" ] && [ "$_Exp" = "ja" ]; then
        printf '%s %s abschalten\n' "$_Idle" "$_Conn"
    else
        printf '%s %s warten\n' "$_Idle" "$_Conn"
    fi
}
t_assert_eq "605 4 warten" "$(w24_decide "$(printf '300\n4')" 4 5)" "M11 gleich -> +Zyklus"
t_assert_eq "0 5 warten" "$(w24_decide "$(printf '300000\n4')" 5 5)" "M11 groesser -> 0"
t_assert_eq "0 2 warten" "$(w24_decide "$(printf '300000\n4')" 2 5)" "M11 kleiner -> 0 und neue Basis"
t_assert_eq "0 4 warten" "$(w24_decide "" 4 5)" "M11 Datei leer -> 0"
t_assert_eq "0 4 warten" "$(w24_decide "<fehlt>" 4 5)" "M11 Datei fehlt (START hat sie geloescht) -> 0"
t_assert_eq "0 4 warten" "$(w24_decide "abc" 4 5)" "M11 Datei 'abc' -> 0"
t_assert_eq "0 4 warten" "$(w24_decide "$(printf '12a\n4')" 4 5)" "M11 Datei '12a' -> 0"
t_assert_eq "0 4 warten" "$(w24_decide "$(printf '0300\n4')" 4 5)" "M11 fuehrende Null -> 0"
t_assert_eq "0 4 warten" "$(w24_decide "$(printf '9999999\n4')" 4 5)" "M11 Zaehler 9 999 999 -> 0"
t_assert_eq "0 4 warten" "$(w24_decide "$(printf '1234567890\n4')" 4 5)" "M11 zehn Stellen -> 0"
t_assert_eq "2592005 4 abschalten" "$(w24_decide "$(printf '2591700\n4')" 4 5 31)" "M11 Kalender 31 Tage + Zaehler 2 591 700 + Zyklus -> abschalten"
t_assert_eq "2592205 4 abschalten" "$(w24_decide "2591900" 4 5 31)" "M11 Abnahme: nur Zeile 1 (2591900) -> Basis = aktuell, abschalten"
t_assert_eq "0 4 warten" "$(w24_decide "$(printf '2591900\n3')" 4 5 31)" "M11 Zugriff im letzten Zyklus -> kein Abschalten (Stempel neu)"

# ---- Issue #25: Frist in Kalendertagen --------------------------------------------
# Rechner war zwischendurch aus: der Zaehler (Laufzeit) ist klein, der Kalender abgelaufen.
t_assert_eq "604805 4 abschalten" "$(w24_decide "$(printf '604500\n4')" 4 5 45)" "K1 Stempel 45 Tage alt, Laufzeit knapp ueber 7 Tagen (PC nachts aus) -> abschalten"
t_assert_eq "604805 4 abschalten" "$(w24_decide "$(printf '604500\n4')" 4 5 30)" "K2 Stempel genau 30 Tage alt (forfiles /D -30 trifft) -> abschalten"
t_assert_eq "604805 4 warten" "$(w24_decide "$(printf '604500\n4')" 4 5 29)" "K3 Stempel 29 Tage alt -> warten, auch bei langer Laufzeit"
t_assert_eq "2592005 4 warten" "$(w24_decide "$(printf '2591700\n4')" 4 5 10)" "K3b Stempel 10 Tage alt, Zaehler ueber 30 Tagen -> Kalender gewinnt, warten"
t_assert_eq "305 4 warten" "$(w24_decide "$(printf '0\n4')" 4 5 400)" "K4 Systemuhr vorgestellt (Stempel 400 Tage alt), Laufzeit 0 -> nicht sofort abschalten"
t_assert_eq "605 4 warten" "$(w24_decide "$(printf '300\n4')" 4 5 400)" "K4b Uhr vorgestellt, kaum Laufzeit -> warten (Untergrenze)"
t_assert_eq "604805 4 abschalten" "$(w24_decide "$(printf '604500\n4')" 4 5 400)" "K4c Uhr vorgestellt, aber 7 Tage echte Laufzeit seit dem letzten Zugriff -> abschalten"
t_assert_eq "604805 4 abschalten" "$(w24_decide "$(printf '604500\n4')" 4 5 fehlt)" "K5 Stempel fehlt/unlesbar + Mindest-Laufzeit -> abschalten (fail-closed)"
t_assert_eq "605 4 warten" "$(w24_decide "$(printf '300\n4')" 4 5 fehlt)" "K5b Stempel fehlt, Laufzeit zu klein -> warten (Untergrenze, keine Sofort-Abschaltung)"
t_assert_eq "0 5 warten" "$(w24_decide "$(printf '604500\n4')" 5 5 45)" "K6 Zugriff von aussen -> Zaehler 0 und Stempel neu, trotz altem Stempel kein Abschalten"

# ---- S6: zweite Zaehlung unmittelbar vor dem Abschalten ------------------------------
_Lim="$(ln_of "$_W" 'if %_Idle% LSS %_IdleMin% goto Wait')"
_Cal="$(ln_of "$_W" 'call :CalExpired' "${_Lim:-1}")"
_CalGo="$(ln_of "$_W" 'if not defined _Expired goto Wait' "${_Lim:-1}")"
_Re="$(ln_of "$_W" 'call :CountConn' "${_Lim:-1}")"
t_assert_eq "ja" "$(ordered "$_Lim" "$_Cal" "$_CalGo" "$_Re")" "Issue #25: erst Mindest-Laufzeit, dann Kalender (forfiles), dann zweite Zaehlung"
_Go="$(ln_of "$_W" 'if "%_Conn%"=="%_Seen%" goto Shutdown')"
t_assert_eq "ja" "$(ordered "$_Lim" "$_Re" "$_Go")" "S6 vor dem Abschalten wird noch einmal gezaehlt (Rennen Transfer in letzter Minute)"

# ---- S7-S9, S11: Abschalten im Waechter ---------------------------------------------
_Sd="$(ln_of "$_W" ':Shutdown')"
_Note="$(ln_of "$_W" '>>"%_Note%" echo' "${_Sd:-1}")"
_Ev="$(ln_of "$_W" 'eventcreate /L APPLICATION' "${_Sd:-1}")"
_Flag="$(ln_of "$_W" '>"%_StopFlag%" echo' "${_Sd:-1}")"
_Del="$(ln_of "$_W" 'schtasks /Delete /TN "win2unix-rsyncd" /F' "${_Sd:-1}")"
_Fw="$(ln_of "$_W" 'netsh advfirewall firewall delete rule name="win2unix rsync"' "${_Sd:-1}")"
_Hlp="$(ln_of "$_W" 'schtasks /Create /TN "win2unix-abschalten" /SC ONCE' "${_Sd:-1}")"
_Kill="$(ln_of "$_W" 'taskkill /IM rsync.exe /F' "${_Sd:-1}")"
_Cp="$(ln_of "$_W" 'copy /y "w2u-abschalten.cmd"' "${_Sd:-1}")"
_HlpX="$(ln_of "$_W" 'schtasks /Create /TN "win2unix-abschalten" /XML' "${_Sd:-1}")"
_Run="$(ln_of "$_W" 'schtasks /Run /TN "win2unix-abschalten"' "${_Sd:-1}")"
# Review: ob schtasks /Delete auf die LAUFENDE Aufgabe ihren Prozessbaum
# beendet, ist ungeprueft. Deshalb kommt alles, was der Waechter selbst tun
# muss (Firewall weg, Helfer anlegen UND starten), VOR dem Loeschen der Aufgabe.
t_assert_eq "ja" "$(ordered "$_Note" "$_Flag" "$_Fw" "$_Cp" "$_HlpX" "$_Hlp" "$_Run" "$_Del" "$_Kill")" "S7 Reihenfolge: Vermerk < Flag < Firewall weg < Helfer kopieren < Helfer anlegen (XML, dann schlicht) < Helfer starten < Aufgabe weg < rsync.exe beenden"
t_assert_eq "ja" "$(ordered "$_Sd" "$_Ev")" "Vermerk zusaetzlich im Ereignisprotokoll"
t_assert_eq "ja" "$(has "$_W" 'set "_Note=%_Pd%\win2unix-abgeschaltet.log"')" "Vermerk liegt ausserhalb des Ordners (ProgramData)"
t_assert_eq "nein" "$(has "$_W" 'schtasks /End')" "S8 kein schtasks /End im Waechter (traefe den eigenen Prozessbaum)"
_FwStart="$(grep -o 'firewall add rule name="[^"]*"' "$_S" | head -n 1 | sed 's/.*name=//')"
_FwWatch="$(grep -o 'firewall delete rule name="[^"]*"' "$_W" | head -n 1 | sed 's/.*name=//')"
t_assert_eq "\"win2unix rsync\"" "$_FwWatch" "S9 Waechter entfernt die Firewall-Regel"
t_assert_eq "$_FwStart" "$_FwWatch" "S9 Regelname im Waechter == Regelname in START"
t_assert_eq "ja" "$(has "$_W" 'schtasks /Create /TN "win2unix-abschalten" /SC ONCE /ST 00:00 /RU SYSTEM /RL HIGHEST /TR "%_Pd%\w2u-abschalten.cmd" /F')" "S11 Helfer als eigene Einmal-Aufgabe unter SYSTEM"
t_assert_eq "ja" "$(has "$_W" 'schtasks /Run /TN "win2unix-abschalten"')" "S11 Einmal-Aufgabe wird per /Run ausgeloest"
# Review: schlichtes schtasks /Create setzt "nur mit Netzteil starten" und
# "bei Akku beenden" - auf einem Laptop startete der Helfer dann still nicht.
# START legt dafuer w2u-abschalten.xml an (Akku-Bedingungen aus); der
# Waechter nimmt sie, und nur wenn das scheitert, das schlichte /Create.
t_assert_eq "ja" "$(has "$_W" 'schtasks /Create /TN "win2unix-abschalten" /XML "%~dp0w2u-abschalten.xml" /F')" "Helfer-Aufgabe zuerst aus der XML von START"
_XOk="$(ln_of "$_W" 'if not errorlevel 1 goto ShutdownRun' "${_HlpX:-1}")"
t_assert_eq "ja" "$(ordered "$_HlpX" "$_XOk" "$_Hlp")" "XML angelegt -> direkt starten, sonst Rueckfall auf schlichtes /Create"
_HTpl="$_Win/w2u-abschalten.task.template"
if [ -f "$_HTpl" ]; then
    _HT="$(tr -d '\r' < "$_HTpl")"
else
    _HT=""
fi
t_assert_contains "$_HT" "<DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>" "Helfer-Vorlage: startet auch im Akkubetrieb"
t_assert_contains "$_HT" "<StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>" "Helfer-Vorlage: wird bei Akku nicht beendet"
t_assert_contains "$_HT" "<UserId>S-1-5-18</UserId>" "Helfer-Vorlage: SYSTEM"
t_assert_contains "$_HT" "<Command>%SystemRoot%\System32\cmd.exe</Command>" "Helfer-Vorlage: cmd.exe wie die Hauptaufgabe"
t_assert_contains "$_HT" '<Arguments>/c "@HELPER@"</Arguments>' "Helfer-Vorlage: Pfad des Helfers als Platzhalter (keine Umgebungsvariable im XML)"
t_assert_eq "0" "$(printf '%s\n' "$_HT" | grep -c '<Triggers>')" "Helfer-Vorlage: kein Ausloeser, nur /Run"
# Wohlgeformt nach dem Einsetzen (wie START: XML-escaped, hier ein Pfad mit &).
# Die Deklaration sagt UTF-16, weil START so schreibt - fuer xmllint auf UTF-8.
if command -v xmllint >/dev/null 2>&1; then
    printf '%s\n' "$_HT" | sed -e 's/encoding="UTF-16"/encoding="UTF-8"/' \
        -e 's/@HELPER@/C:\\Daten \&amp; Co\\w2u-abschalten.cmd/' > "$_Tmp/helper.xml"
    _Wf="$(xmllint --noout "$_Tmp/helper.xml" 2>&1 && echo ok)"
    t_assert_eq "ok" "$_Wf" "Helfer-Vorlage ist nach dem Einsetzen wohlgeformtes XML"
    _Arg="$(xmllint --xpath 'string(//*[local-name()="Arguments"])' "$_Tmp/helper.xml" 2>/dev/null)"
    t_assert_eq '/c "C:\Daten & Co\w2u-abschalten.cmd"' "$_Arg" "Helfer-Vorlage: Argument nach dem Einsetzen"
fi
t_assert_eq "ja" "$(has "$_S" "rsyncd-watch.cmd" )" "START kennt den Waechter"
t_assert_eq "ja" "$(has "$_S" "ReadAllText('%~dp0w2u-abschalten.task.template') -replace '@HELPER@'")" "START fuellt die Helfer-Vorlage"
t_assert_eq "ja" "$(has "$_S" "WriteAllText('%~dp0w2u-abschalten.xml', \$t, [Text.Encoding]::Unicode)")" "START schreibt w2u-abschalten.xml als UTF-16"
_SXDel="$(ln_last "$_S" 'del /q "w2u-abschalten.xml"')"
_SXMk="$(ln_last "$_S" "WriteAllText('%~dp0w2u-abschalten.xml'")"
t_assert_eq "ja" "$(ordered "$_SXDel" "$_SXMk")" "START laesst w2u-abschalten.xml nach dem Anlegen liegen (der Waechter braucht sie Wochen spaeter)"
t_assert_eq "nein" "$(has "$_W" '/SD ')" "S11 kein /SD (Datumsformat haengt vom Gebietsschema ab)"
t_assert_eq "0" "$(grep -c 'start "" /b.*abschalten' "$_W")" "S11 kein start /b fuer den Helfer (Job-Objekt der Aufgabe)"
t_assert_eq "ja" "$(has "$_W" 'start "" cmd /c "%_Pd%\w2u-abschalten.cmd"')" "S11 Rueckfall ohne /b, wenn schtasks /Create scheitert"
t_assert_eq "ja" "$(has "$_W" 'copy /y "w2u-abschalten.cmd" "%_Pd%\w2u-abschalten.cmd"')" "Helfer wird nach ProgramData kopiert (der Ordner verschwindet)"
t_assert_eq "ja" "$(has "$_W" '>"%_Pd%\w2u-abschalten.dir" cd')" "Ordnerpfad per Beidatei (cd, auch mit & im Pfad), nicht per /TR-Quoting"

# ---- S10: Schleife endet auf das Flag -------------------------------------------
_Rs="$(ln_of "$_L" 'bin\rsync.exe --daemon')"
_Fl="$(ln_of "$_L" 'if exist "w2u-abschalten.flag" exit /b 0' "${_Rs:-1}")"
_Gl="$(ln_last "$_L" 'goto Loop')"
t_assert_eq "ja" "$(ordered "$_Rs" "$_Fl" "$_Gl")" "S10 Schleife: nach dem Ende von rsync.exe Flag pruefen, statt neu zu starten"
_LoopTop="$(ln_of "$_L" ':Loop')"
_FlTop="$(ln_of "$_L" 'if exist "w2u-abschalten.flag" exit /b 0' "${_LoopTop:-1}")"
t_assert_eq "ja" "$(ordered "$_LoopTop" "$_FlTop" "$_Rs")" "Schleife: auch vor jedem (Neu-)Start von rsync.exe"

# ---- S12-S14: Helfer ------------------------------------------------------------
_Cd="$(ln_of "$_H" 'cd /d "%_Pd%"')"
_G1="$(ln_of "$_H" 'if "%_Dir:~3%"=="" goto Refuse')"
_G2="$(ln_of "$_H" 'if /i "%_Dir%"=="%SystemRoot%" goto Refuse')"
_G3="$(ln_of "$_H" 'if not exist "%_Dir%\bin\rsync.exe" goto Refuse')"
_G4="$(ln_of "$_H" 'if not exist "%_Dir%\rsyncd-loop.cmd" goto Refuse')"
_G5="$(ln_of "$_H" 'if not defined _Dir goto Refuse')"
_FirstDel="$(awk '/^(del|rd|rmdir|for .* do del)/ && index($0, "%_Dir%") > 0 { print NR; exit }' "$_H")"
t_assert_eq "ja" "$(ordered "$_Cd" "$_FirstDel")" "S13 cd /d ProgramData vor dem Loeschen (eigener Arbeitsordner sperrt sonst)"
for _G in "$_G5" "$_G1" "$_G2" "$_G3" "$_G4"; do
    t_assert_eq "ja" "$(ordered "$_G" "$_FirstDel")" "S12 Schutzgitter (Zeile ${_G:-fehlt}) steht vor dem ersten Loeschen"
done
for _Sys in '%ProgramFiles%' '%USERPROFILE%' '%_Pd%'; do
    t_assert_eq "ja" "$(has "$_H" "if /i \"%_Dir%\"==\"$_Sys\" goto Refuse")" "S12 Schutzgitter: nicht $_Sys"
done
_RdS="$(grep -iE '^(rd|rmdir) +/s' "$_H" | grep -viE '"%_Dir%\\(bin|etc)"' | grep -c .)" || _RdS=0
t_assert_eq "0" "$_RdS" "S12 rd /s nur auf bin und etc, nie auf den Installationsordner"
t_assert_eq "ja" "$(grep -qx 'rd "%_Dir%" >nul 2>&1' "$_H" && echo ja || echo nein)" "S12 Ordner selbst nur per rd OHNE /s (Fremdes bleibt)"
t_assert_eq "ja" "$(has "$_H" 'if %_Round% LSS 5 goto DelRound')" "S13 bis zu 5 Loeschversuche"
t_assert_eq "ja" "$(has "$_H" 'ping -n 11 127.0.0.1')" "S13 10 s zwischen den Versuchen"
t_assert_eq "ja" "$(has "$_H" 'tasklist /FI "IMAGENAME eq rsync.exe"')" "Helfer wartet, bis rsync.exe weg ist"
_HNote="$(ln_last "$_H" '>>"%_Note%" echo')"
_HDelT="$(ln_last "$_H" 'schtasks /Delete /TN "win2unix-abschalten" /F')"
_HSelf="$(grep -n . "$_H" | tail -n 1 | cut -d: -f1)"
t_assert_eq "ja" "$(ordered "$_HNote" "$_HDelT" "$_HSelf")" "S14 Vermerk < eigene Aufgabe loeschen < sich selbst loeschen"
t_assert_eq 'del /f /q "%~f0"' "$(grep . "$_H" | tail -n 1)" "S14 letzte Zeile loescht den Helfer selbst"
t_assert_eq "ja" "$(has "$_H" 'del /f /q "%_DirFile%"')" "Helfer raeumt die Beidatei weg"
_HDir="$(ln_last "$_H" 'del /f /q "%_DirFile%"')"
t_assert_eq "ja" "$(ordered "$_HDir" "$_HDelT")" "Beidatei weg, BEVOR die eigene (laufende) Aufgabe geloescht wird"

# Review: laeuft START erneut, waehrend der Helfer wartet, darf er den neuen
# Server weder beenden noch dessen Ordner loeschen. START loescht das Flag -
# fehlt es, bricht der Helfer ab.
_Await="$(ln_of "$_H" ':AwaitRsync')"
_Tl="$(ln_of "$_H" 'tasklist /FI "IMAGENAME eq rsync.exe"' "${_Await:-1}")"
_FlA="$(ln_of "$_H" 'if not exist "%_Dir%\w2u-abschalten.flag" goto Revoked' "${_Await:-1}")"
t_assert_eq "ja" "$(ordered "$_Await" "$_FlA" "$_Tl")" "Helfer prueft das Flag in jeder Warterunde"
_RK="$(ln_of "$_H" ':RsyncKill')"
_FlK="$(ln_of "$_H" 'if not exist "%_Dir%\w2u-abschalten.flag" goto Revoked' "${_RK:-1}")"
_TK="$(ln_of "$_H" 'taskkill /IM rsync.exe /F' "${_RK:-1}")"
t_assert_eq "ja" "$(ordered "$_RK" "$_FlK" "$_TK")" "Helfer prueft das Flag vor taskkill"
_RG="$(ln_of "$_H" ':RsyncGone')"
_FlG="$(ln_of "$_H" 'if not exist "%_Dir%\w2u-abschalten.flag" goto Revoked' "${_RG:-1}")"
t_assert_eq "ja" "$(ordered "$_RG" "$_FlG" "$_FirstDel")" "Helfer prueft das Flag unmittelbar vor dem ersten Loeschen"
_Rv="$(ln_of "$_H" ':Revoked')"
_RvN="$(ln_of "$_H" 'Abschaltung zurueckgenommen' "${_Rv:-1}")"
t_assert_eq "ja" "$(ordered "$_Rv" "$_RvN" "$_HDelT")" "zurueckgenommen: Vermerk, dann nur noch eigene Aufgabe aufraeumen"

# ---- M3: Loeschliste deckt das ganze Bundle ab ----------------------------------
# Muster des Helfers: Namen aus der for-Liste, Ordner aus rd /s, Wildcards aus del.
_Pat="$_Tmp/patterns"
{
    sed -n 's/^for %%F in (\(.*\)) do del \/f \/q "%_Dir%\\%%F".*$/\1/p' "$_H" | tr ' ' '\n'
    sed -n 's/^rd \/s \/q "%_Dir%\\\([^"]*\)".*$/\1\//p' "$_H"
    sed -n 's/^del \/f \/q "%_Dir%\\\([^"]*\)".*$/\1/p' "$_H"
} | grep . > "$_Pat"
covered() {
    local _Name="$1" _P
    while IFS= read -r _P; do
        # shellcheck disable=SC2254
        case "$_Name" in
            $_P) return 0 ;;
        esac
    done < "$_Pat"
    return 1
}
_Miss=""
_Count=0
for _E in "$_Win"/*; do
    _B="${_E##*/}"
    [ -d "$_E" ] && _B="$_B/"
    _Count=$((_Count + 1))
    covered "$_B" || _Miss="$_Miss $_B"
done
# Laufzeitdateien: jeder w2u-/rsyncd-Dateiname, den die .cmd-Dateien oder das
# Head-Template erwaehnen, plus die festen aus der Spec.
_Run="$(cat "$_Win"/*.cmd "$_Win/rsyncd.head.template" | tr -d '\r' \
    | grep -oE '(w2u|rsyncd)[A-Za-z0-9._-]*\.(txt|tmp|flag|xml|log|ok|conf|lock|pid|dir)' | sort -u)"
for _B in $_Run rsyncd.conf rsyncd.lock rsyncd.pid rsyncd.log rsyncd-watch.ok w2u-idle.txt w2u-abschalten.flag; do
    _Count=$((_Count + 1))
    covered "$_B" || _Miss="$_Miss $_B"
done
t_assert_eq "" "${_Miss# }" "M3 jede ausgelieferte Datei und jede Laufzeitdatei steht in der Loeschliste ($_Count geprueft)"
_Rd="$(grep -c '^rd /s /q "%_Dir%\\bin"' "$_H")" || _Rd=0
t_assert_eq "1" "$_Rd" "M3 bin wird geloescht"

# ---- S15/S16: START -------------------------------------------------------------
_SExit="$(ln_of "$_S" 'exit /b 0')"
_SIdle="$(ln_of "$_S" 'del /q "w2u-idle.txt"')"
_SFlag="$(ln_of "$_S" 'del /q "w2u-abschalten.flag"')"
_SPort="$(ln_of "$_S" 'call :PortHolder')"
t_assert_eq "ja" "$(ordered "$_SIdle" "$_SPort" "$_SExit")" "S15 START setzt die Frist zurueck, bevor der Zweig 'laeuft bereits' endet"
t_assert_eq "ja" "$(ordered "$_SFlag" "$_SPort" "$_SExit")" "S15 START loescht ein liegengebliebenes Abschalt-Flag in jedem Zweig"
t_assert_eq "ja" "$(has "$_S" "ReadAllText('%~dp0rsyncd-watch.cmd'), 'set ._IdleDays=([1-9][0-9]{0,3}).'")" "S16 START liest _IdleDays aus dem Waechter (eine Quelle fuer die Zahl)"
t_assert_eq "ja" "$(has "$_S" "-replace '@IDLEDAYS@', '!_IdleDays!'")" "S16 START setzt den Marker ein"
t_assert_eq "ja" "$(has "$_S" "-replace ' \\[w2u-idle=d\\]', ''")" "S16 ohne Wert kein Marker (kein Platzhalter-Rest)"
_Tpl="$(tr -d '\r' < "$_Win/rsyncd.module.template")"
t_assert_contains "$_Tpl" "    comment = @LABEL@ [w2u-idle=@IDLEDAYS@d]" "Modul-Template traegt den Marker"
t_assert_eq "1" "$(printf '%s\n' "$_Tpl" | grep -c '@IDLEDAYS@')" "Platzhalter nur in der comment-Zeile (sonst ersetzte er sich im Kommentar)"

# ---- Issue #25: Frist in Kalendertagen --------------------------------------------
# Das muss dort stehen, wo der Mensch die Frist liest: START-Fenster und README.
t_assert_eq "ja" "$(has "$_S" 'Gemeint sind Kalendertage')" "START-Fenster: Frist in Kalendertagen"
t_assert_eq "nein" "$(has "$_S" 'zaehlt nicht mit')" "START-Fenster: kein Rest von 'ausgeschaltete Zeit zaehlt nicht'"
t_assert_eq "ja" "$(has "$_Root/README.md" '**Kalendertage**')" "README: Frist zaehlt Kalendertage"
t_assert_eq "0" "$(grep -c 'Laufzeit des Rechners' "$_Root/README.md")" "README: kein Rest von 'Laufzeit des Rechners'"
t_assert_eq "ja" "$(has "$_W" 'set "_StampFile=w2u-idle.stamp"')" "Stempeldatei w2u-idle.stamp"
t_assert_eq "ja" "$(has "$_W" 'forfiles /P . /M "%_StampFile%" /D -%_IdleDays%')" "Kalenderpruefung per forfiles /D -_IdleDays (gebietsschema-unabhaengig)"
t_assert_eq "ja" "$(has "$_W" '>"%_StampFile%" echo stamp')" "Stempel wird per Umleitung neu geschrieben (Aenderungsdatum = Fristbeginn)"
# fail-closed: erst forfiles OHNE /D (Stempel vorhanden, forfiles benutzbar?),
# scheitert das -> abgelaufen. Danach erst die Datumspruefung.
_CE="$(ln_of "$_W" ':CalExpired')"
_CE1="$(ln_of "$_W" 'forfiles /P . /M "%_StampFile%" >nul 2>&1' "${_CE:-1}")"
_CE2="$(ln_of "$_W" 'if errorlevel 1 set "_Expired=1"' "${_CE:-1}")"
_CE3="$(ln_of "$_W" 'forfiles /P . /M "%_StampFile%" /D -%_IdleDays%' "${_CE:-1}")"
_CE4="$(ln_of "$_W" 'if not errorlevel 1 set "_Expired=1"' "${_CE3:-1}")"
t_assert_eq "ja" "$(ordered "$_CE" "$_CE1" "$_CE2" "$_CE3" "$_CE4")" "fail-closed: fehlender/unbenutzbarer Stempel -> abgelaufen, vor der Datumspruefung"
# Der Zugriff schreibt den Stempel; ein beschaedigter Zaehler nicht.
_Ia="$(ln_of "$_W" ':IdleAccess')"
_It="$(ln_of "$_W" 'call :TouchStamp' "${_Ia:-1}")"
_Ig="$(ln_of "$_W" 'goto IdleReset' "${_It:-1}")"
_IdleBadL="$(ln_of "$_W" ':IdleBad')"
_Ir="$(ln_of "$_W" ':IdleReset' "${_Ia:-1}")"
t_assert_eq "ja" "$(ordered "$_Ia" "$_It" "$_Ig" "$_IdleBadL" "$_Ir")" "Zugriff: Stempel neu, goto :IdleReset - :IdleBad faellt NICHT in :IdleAccess durch (Stempel bleibt bei beschaedigtem Zaehler)"
t_assert_eq "ja" "$(has "$_S" '>"w2u-idle.stamp" echo stamp')" "START schreibt den Stempel (Fristbeginn)"
_SSt="$(ln_of "$_S" '>"w2u-idle.stamp" echo stamp')"
_SExit2="$(ln_of "$_S" 'exit /b 0')"
_SPort2="$(ln_of "$_S" 'call :PortHolder')"
t_assert_eq "ja" "$(ordered "$_SSt" "$_SPort2" "$_SExit2")" "START schreibt den Stempel, bevor der Zweig 'laeuft bereits' endet"

# ---- STOP ---------------------------------------------------------------------
t_assert_eq "ja" "$(has "$_P" 'del /q "w2u-idle.txt"')" "STOP raeumt den Zaehler weg"
t_assert_eq "ja" "$(has "$_P" 'del /q "w2u-idle.stamp"')" "STOP raeumt den Stempel weg"
t_assert_eq "ja" "$(has "$_P" 'del /q "w2u-abschalten.flag"')" "STOP raeumt das Flag weg"
t_assert_eq "nein" "$(has "$_P" 'delete rule')" "STOP laesst die Firewall-Regel weiter stehen (nicht Teil von #24)"

# ---- S17: cmd-Fallen ----------------------------------------------------------
for _F in rsyncd-watch.cmd rsyncd-loop.cmd w2u-abschalten.cmd START-RSYNC-SERVER.cmd STOP-RSYNC-SERVER.cmd; do
    _Lf="$(LC_ALL=C grep -c $'[^\r]$' "$_Win/$_F" 2>/dev/null)" || _Lf=0
    _Empty="$(LC_ALL=C grep -c '^$' "$_Win/$_F" 2>/dev/null)" || _Empty=0
    t_assert_eq "0 0" "$_Lf $_Empty" "S17 $_F: jede Zeile endet mit CRLF"
    _NonAscii="$(LC_ALL=C grep -c $'[\x80-\xff]' "$_Win/$_F" 2>/dev/null)" || _NonAscii=0
    t_assert_eq "0" "$_NonAscii" "S17 $_F: nur ASCII"
done
for _F in "$_W" "$_H" "$_L"; do
    _Blk="$(grep -c '($' "$_F")" || _Blk=0
    t_assert_eq "0" "$_Blk" "S17 ${_F##*/}: keine (...)-Bloecke"
    _Ps="$(grep -ci 'powershell' "$_F")" || _Ps=0
    t_assert_eq "0" "$_Ps" "S17 ${_F##*/}: kein PowerShell"
done

t_summary

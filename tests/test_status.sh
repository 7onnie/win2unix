#!/usr/bin/env bash
# --status-file und Exit-Code 3 (Issue #9). Die Statusdatei ist die einzige
# Quelle, aus der die TUI Phase, Fortschritt und Urteil eines Dienstes liest.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"
. "$_Here/lib/daemon.sh"

_TmpRoot="$(mktemp -d)"
export TMPDIR="$_TmpRoot"
trap 'd_stop; rm -rf "$_TmpRoot"' EXIT

sval() {
    sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -n 1
}

# ---- Exit 3: Einrichtungsfehler beim Parsen ---------------------------------
_Out="$(bash "$_Root/pull.sh" "kein-rsync-url" "$_TmpRoot" 2>&1)"; _Rc=$?
t_assert_rc 3 "$_Rc" "falsche Quell-URL: Exit 3 (Einrichtungsfehler, kein Neustart)"
_Out="$(bash "$_Root/pull.sh" --jobs abc "rsync://10.0.0.1/e/x" "$_TmpRoot" 2>&1)"; _Rc=$?
t_assert_rc 3 "$_Rc" "ungueltiges --jobs: Exit 3"
_Out="$(bash "$_Root/pull.sh" --verify-only --no-verify "rsync://10.0.0.1/e/x" "$_TmpRoot" 2>&1)"; _Rc=$?
t_assert_rc 3 "$_Rc" "abgelehnte Optionskombination: Exit 3"

if ! d_available; then
    t_skip "kein daemon-faehiges rsync"
    t_summary
fi
_Src="$_TmpRoot/src"
mkdir -p "$_Src/A/B/NAME"
_I=1
while [ "$_I" -le 12 ]; do
    mkdir -p "$_Src/A/B/NAME/$_I"
    echo "datei $_I" > "$_Src/A/B/NAME/$_I/f.txt"
    _I=$((_I + 1))
done
if ! d_start "$_Src"; then
    t_skip "Daemon nicht startbar"
    t_summary
fi

# ---- PASS-Lauf ----------------------------------------------------------------
_Z="$_TmpRoot/z1"
mkdir -p "$_Z"
_St="$_TmpRoot/st1"
export W2U_STATUS_TRACE="$_TmpRoot/trace1"
_Out="$(bash "$_Root/pull.sh" --jobs 2 --status-file "$_St" "$D_Url/A/B/NAME" "$_Z" 2>&1)"; _Rc=$?
unset W2U_STATUS_TRACE
t_assert_rc 0 "$_Rc" "PASS-Lauf: rc 0"
t_assert_eq "done" "$(sval "$_St" phase)" "Endphase done"
t_assert_eq "PASS" "$(sval "$_St" result)" "result=PASS"
_Rep="$(sval "$_St" report)"
[ -f "$_Rep" ] && _Has=ja || _Has=nein
t_assert_eq "ja" "$_Has" "report zeigt auf den gespeicherten Bericht"
_Tot="$(sval "$_St" chunks_total)"
_Done="$(sval "$_St" chunks_done)"
[ -n "$_Tot" ] && [ "$_Tot" -gt 0 ] 2>/dev/null && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "chunks_total ist gesetzt"
t_assert_eq "$_Tot" "$_Done" "chunks_done = chunks_total am Ende"
t_assert_eq "2" "$(sval "$_St" parallel)" "parallel = gewaehlte Parallelitaet"
case "$(sval "$_St" updated)" in
    ''|*[!0-9]*) _Ok=nein ;;
    *) _Ok=ja ;;
esac
t_assert_eq "ja" "$_Ok" "updated ist ein Zeitstempel"
_Seq="$(tr '\n' ' ' < "$_TmpRoot/trace1")"
t_assert_eq "preflight decompose parallel sweep verify done " "$_Seq" "Phasen in der richtigen Reihenfolge"
_Tmps="$(ls -A "$_TmpRoot" | grep -c '^st1\.tmp')" || _Tmps=0
t_assert_eq "0" "$_Tmps" "keine liegengebliebenen Zwischendateien der Statusdatei"

# ---- Abbruch: Quelle nicht erreichbar -------------------------------------------
_St="$_TmpRoot/st2"
_Out="$(bash "$_Root/pull.sh" --status-file "$_St" "rsync://127.0.0.1:1/x/y" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "Quelle nicht erreichbar: Exit 1 (voruebergehend, neu versuchen)"
t_assert_eq "" "$(sval "$_St" result)" "kein Urteil bei Abbruch"
t_assert_contains "$(sval "$_St" message)" "nicht erreichbar" "message nennt den Abbruchgrund"
t_assert_eq "preflight" "$(sval "$_St" phase)" "Phase bleibt, wo es abbrach"

# ---- FAIL-Urteil ----------------------------------------------------------------
# Am Ziel liegt eine Datei, die es in der Quelle nicht gibt: Dateizahl weicht ab.
_Z="$_TmpRoot/z3"
mkdir -p "$_Z/NAME"
echo fremd > "$_Z/NAME/fremd.txt"
_St="$_TmpRoot/st3"
_Out="$(bash "$_Root/pull.sh" --jobs 2 --status-file "$_St" "$D_Url/A/B/NAME" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "FAIL-Urteil: Exit 1"
t_assert_eq "FAIL" "$(sval "$_St" result)" "result=FAIL"
t_assert_eq "done" "$(sval "$_St" phase)" "Endphase done auch bei FAIL"

# ---- du durch den Symlink der Zwischenordner-Phase ---------------------------
# Der Herzschlag laeuft in einer Subshell, die vor w2u_stage_in startet - er
# sieht _WorkRoot nicht und misst <ziel>/NAME, waehrend dort der Symlink steht.
# Gemessen auf dem Zielrechner: kb_dst=4 bei 33 GB im Zwischenordner.
W2U_LIB_ONLY=1 . "$_Root/pull.sh"
mkdir -p "$_TmpRoot/kb/echt"
dd if=/dev/zero of="$_TmpRoot/kb/echt/f" bs=1024 count=2048 2>/dev/null
ln -s echt "$_TmpRoot/kb/link"
_DstRoot="$_TmpRoot/kb/link"
_WorkRoot=""
_Kb="$(w2u_dst_kb)"
[ -n "$_Kb" ] && [ "$_Kb" -ge 2000 ] && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "w2u_dst_kb misst durch einen Symlink am Ziel (bekam ${_Kb:-leer} KB)"

# ---- Restzeit: Schaetzung aus einem gleitenden Fenster ----------------------
# w2u_eta T_alt D_alt T_jetzt D_jetzt Gesamt -> Sekunden oder leer.
t_assert_eq "600" "$(w2u_eta 0 0 600 10 20)" "10 Chunks in 600 s, 10 offen: 600 s"
t_assert_eq "" "$(w2u_eta 0 5 600 5 20)" "kein Fortschritt im Fenster: keine Schaetzung"
t_assert_eq "" "$(w2u_eta 600 5 600 6 20)" "keine Zeit vergangen: keine Schaetzung"
t_assert_eq "0" "$(w2u_eta 0 0 600 20 20)" "alles fertig: 0"
t_assert_eq "" "$(w2u_eta 0 0 600 3 '')" "Gesamtzahl unbekannt: keine Schaetzung"

# w2u_eta_sample haelt das Fenster (60 min) in _EtaT/_EtaD und setzt _Eta.
# Schaetzung erst, wenn das Fenster 10 min umspannt (Aufwaermen); ohne
# Fortschritt ueber diese Spanne: "stockt".
_EtaKey=""
_EtaT=()
_EtaD=()
w2u_eta_sample "parallel|100" 1000 10
t_assert_eq "" "$_Eta" "erste Probe: noch keine Schaetzung"
w2u_eta_sample "parallel|100" 1300 16
t_assert_eq "" "$_Eta" "Fenster erst 5 min: noch keine Schaetzung (Aufwaermen)"
w2u_eta_sample "parallel|100" 1600 22
t_assert_eq "3900" "$_Eta" "12 Chunks in 600 s, 78 offen: 3900 s"
w2u_eta_sample "parallel|100" 9000 40
t_assert_eq "1" "${#_EtaT[@]}" "Proben aelter als 60 min fallen heraus (nur die neue bleibt)"
w2u_eta_sample "parallel|100" 9600 40
t_assert_eq "stockt" "$_Eta" "10 min ohne Fortschritt: stockt"
w2u_eta_sample "parallel|100" 9900 46
t_assert_eq "8100" "$_Eta" "Fenster ab der aeltesten Probe: 6 Chunks in 900 s, 54 offen"

# Nach einem Neustart: schon kopierte Chunks rauschen durch (50 in 30 s), danach
# echtes Tempo (1 Chunk je 120 s). Das volle Fenster waere viel zu optimistisch;
# die Schaetzung nimmt das Langsamere aus vollem Fenster und letzten 10 Minuten.
_EtaKey=""
_EtaT=()
_EtaD=()
w2u_eta_sample "parallel|200" 0 0
w2u_eta_sample "parallel|200" 30 50
_T=150
_D=50
while [ "$_T" -le 1230 ]; do
    _D=$((_D + 1))
    w2u_eta_sample "parallel|200" "$_T" "$_D"
    _T=$((_T + 120))
done
[ -n "$_Eta" ] && [ "$_Eta" -ge 15000 ] && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "Stoss nach Neustart: Schaetzung folgt dem echten Tempo (bekam ${_Eta:-leer} s, echt ~17000)"

_EtaKey=""
_EtaT=()
_EtaD=()
w2u_eta_sample "parallel|100" 9000 40

# Waehrend des Listings im Vorlauf ist die Gesamtzahl noch unbekannt: keine
# Schaetzung, NICHT "stockt" (gefunden auf dem Zielrechner).
_EtaKey=""
_EtaT=()
_EtaD=()
w2u_eta_sample "neu-zuerst|" 0 0
w2u_eta_sample "neu-zuerst|" 700 0
t_assert_eq "" "$_Eta" "Gesamtzahl unbekannt (Listing laeuft): keine Schaetzung statt stockt"
w2u_eta_sample "neu-zuerst|0" 1400 0
t_assert_eq "" "$_Eta" "Gesamtzahl 0: keine Schaetzung"

# Alles fertig, Phase laeuft noch (du, Zurueckbenennen): 0, nicht "stockt".
_EtaKey=""
_EtaT=()
_EtaD=()
w2u_eta_sample "parallel|10" 0 10
w2u_eta_sample "parallel|10" 700 10
t_assert_eq "0" "$_Eta" "alle Chunks fertig: Restzeit 0, nicht stockt"

_EtaKey=""
_EtaT=()
_EtaD=()
w2u_eta_sample "parallel|100" 9000 40
w2u_eta_sample "neu-zuerst|7" 9930 1
t_assert_eq "1" "${#_EtaT[@]}" "Phasenwechsel leert das Fenster"
t_assert_eq "" "$_Eta" "nach Phasenwechsel: keine Schaetzung"
w2u_eta_sample "neu-zuerst|7" 9960 0
t_assert_eq "1" "${#_EtaT[@]}" "Zaehler faellt (neuer Lauf): Fenster neu"

# ---- Zwei Schreiber gleichzeitig (Hauptprozess + Herzschlag) -----------------
# Gefunden ueber einen wackelnden Test: unter bash 3.2 (macOS) fehlt BASHPID,
# beide Schreiber benutzten dieselbe Zwischendatei, heraus kam
# "parallelphase=parallel". Dazu verlor das Lesen-Aendern-Schreiben Schluessel.
_St="$_TmpRoot/race"
: > "$_St"
_RaceOut="$(/bin/bash -c '
    W2U_LIB_ONLY=1 . "$1"
    _StatusFile="$2"
    ( _I=0; while [ "$_I" -lt 150 ]; do w2u_status "a=$_I" "x=1"; _I=$((_I + 1)); done ) &
    ( _I=0; while [ "$_I" -lt 150 ]; do w2u_status "b=$_I" "y=1"; _I=$((_I + 1)); done ) &
    wait
' _ "$_Root/pull.sh" "$_St" 2>&1)"
t_assert_eq "149 149 1 1" "$(sval "$_St" a) $(sval "$_St" b) $(sval "$_St" x) $(sval "$_St" y)" "zwei gleichzeitige Schreiber: kein Schluessel geht verloren"
_Bad="$(grep -vc '^[a-z_]*=' "$_St")" || _Bad=0
t_assert_eq "0" "$_Bad" "zwei gleichzeitige Schreiber: jede Zeile ist key=value"
t_assert_eq "1" "$(grep -c '^a=' "$_St")" "zwei gleichzeitige Schreiber: kein Schluessel doppelt"

# ---- Statusdatei fuer alle lesbar --------------------------------------------
# Der Dienst schreibt als root, die TUI liest als Bediener. mktemp legt 0600
# an - in 0.3.2 sah die TUI deshalb nur "-" (gefunden auf dem Zielrechner).
_Mode="$(stat -c %a "$_St" 2>/dev/null || stat -f %Lp "$_St" 2>/dev/null)"
case "$_Mode" in
    ?[4-7][4-7]) _Ok=ja ;;
    *) _Ok=nein ;;
esac
t_assert_eq "ja" "$_Ok" "Statusdatei ist fuer Gruppe und andere lesbar (Modus $_Mode)"

# ---- Herzschlag sieht chunks_done WAEHREND der Phase ---------------------------
# Review-Fund: die Subshell startete vor dem Setzen von _ResultFile und meldete
# fuer immer chunks_done=0. Langsames rsync fuer die Chunks, Herzschlag 1 s.
cat > "$_TmpRoot/slow" <<EOF
#!/bin/bash
case " \$* " in
    *" --files-from="*) sleep 2 ;;
esac
exec "$D_Bin" "\$@"
EOF
chmod +x "$_TmpRoot/slow"
_Z="$_TmpRoot/z9"
mkdir -p "$_Z"
_St="$_TmpRoot/st9"
W2U_HEARTBEAT_SECS=1 bash "$_Root/pull.sh" --rsync "$_TmpRoot/slow" --jobs 1 --status-file "$_St" "$D_Url/A/B/NAME" "$_Z" > "$_TmpRoot/out9" 2>&1 &
_Pid=$!
_Mid=""
_W=0
while kill -0 "$_Pid" 2>/dev/null && [ "$_W" -lt 120 ]; do
    if [ "$(sval "$_St" phase)" = "parallel" ]; then
        _D="$(sval "$_St" chunks_done)"
        _T="$(sval "$_St" chunks_total)"
        if [ -n "$_D" ] && [ -n "$_T" ] && [ "$_D" -gt 0 ] 2>/dev/null && [ "$_D" -lt "$_T" ]; then
            _Mid="$_D/$_T"
            break
        fi
    fi
    sleep 0.5
    _W=$((_W + 1))
done
wait "$_Pid"
[ -n "$_Mid" ] && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "chunks_done steigt waehrend der parallelen Phase (gesehen: ${_Mid:-nie})"
if [ "$_Ok" = "nein" ]; then
    echo "--- Diagnose: Status und Ausgabe ---" >&2
    cat "$_St" >&2
    tail -n 15 "$_TmpRoot/out9" >&2
fi

t_summary

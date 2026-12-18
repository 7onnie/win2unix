#!/usr/bin/env bash
# Issue #24, Linux-Seite: die Windows-Quelle schaltet sich nach N Tagen ohne
# Zugriff selbst ab. N steht als Marker "[w2u-idle=Nd]" im Modul-Kommentar der
# Modulliste (rsync rsync://host/). pull.sh liest ihn am Laufbeginn und vor dem
# Bericht, schreibt src_idle_days/src_seen in den Status und druckt im Bericht
# "Quelle aus : fruehestens <src_seen + N Tage>". Ohne Marker (alte Windows-
# Version) und bei jedem Fehler der Abfrage: nichts, und PASS bleibt PASS.
#   M5 w2u_parse_idle   M6 w2u_close_date   M7 Lauf mit Marker
#   M8 Lauf ohne Marker M9 Abfrage scheitert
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

# ---- M5: Parser -----------------------------------------------------------------
_Lib="$(W2U_LIB_ONLY=1 bash -c '. "$1/pull.sh"; type w2u_parse_idle >/dev/null 2>&1 && type w2u_close_date >/dev/null 2>&1 && echo ja' _ "$_Root" 2>/dev/null)"
t_assert_eq "ja" "$_Lib" "pull.sh hat w2u_parse_idle und w2u_close_date"
pi() {
    printf "$1" | W2U_LIB_ONLY=1 bash -c '. "$1/pull.sh"; w2u_parse_idle' _ "$_Root" 2>/dev/null
}
t_assert_eq "30" "$(pi 'c              \tSystem (100 GB) [w2u-idle=30d]\n')" "M5 Marker -> 30"
t_assert_eq "" "$(pi 'c              \tSystem (100 GB)\n')" "M5 ohne Marker -> leer"
t_assert_eq "" "$(pi 'c              \tSystem (100 GB) [w2u-idle=0d]\n')" "M5 0 Tage -> leer"
t_assert_eq "" "$(pi 'c              \tSystem (100 GB) [w2u-idle=030d]\n')" "M5 fuehrende Null -> leer"
t_assert_eq "" "$(pi 'c              \tSystem (100 GB) [w2u-idle=99999d]\n')" "M5 fuenf Stellen -> leer"
t_assert_eq "" "$(pi 'c              \tSystem (100 GB) [w2u-idle=abcd]\n')" "M5 keine Zahl -> leer"
t_assert_eq "9999" "$(pi 'c              \tX [w2u-idle=9999d]\n')" "M5 vier Stellen -> 9999"
t_assert_eq "30" "$(pi 'c              \tSystem [w2u-idle=30d]\nd              \tDaten [w2u-idle=45d]\n')" "M5 zwei Module -> erste Zahl"
t_assert_eq "30" "$(pi 'c              \tSystem [w2u-idle=30d]\r\nd              \tDaten [w2u-idle=30d]\r\n')" "M5 CRLF-Zeilen -> 30"
t_assert_eq "" "$(pi '')" "M5 leere Eingabe -> leer"

# ---- M6: Datum ------------------------------------------------------------------
cd_() {
    W2U_LIB_ONLY=1 bash -c '. "$1/pull.sh"; w2u_close_date "$2" "$3"' _ "$_Root" "$@" 2>/dev/null
}
# 1766059200 = 18.12.2025 12:00 UTC; + 30 Tage = 17.01.2026 12:00 UTC
t_assert_eq "17.01.2026" "$(TZ=UTC cd_ 1766059200 30)" "M6 18.12.2025 + 30 Tage = 17.01.2026 (UTC)"
t_assert_eq "17.01.2026" "$(TZ=Europe/Berlin cd_ 1766059200 30)" "M6 dasselbe in Europe/Berlin"
t_assert_eq "" "$(cd_ '' 30)" "M6 ohne Zeitpunkt -> leer"
t_assert_eq "" "$(cd_ 1766059200 '')" "M6 ohne Tage -> leer"
t_assert_eq "" "$(cd_ abc 30)" "M6 Zeitpunkt keine Zahl -> leer"
# GNU-Zweig (date -d @s) und BSD-Zweig (date -r s): je ein date, das nur die
# eine Form kann, vorn im PATH.
_Gnu="$(command -v gdate 2>/dev/null || true)"
if [ -z "$_Gnu" ] && date -d @0 +%Y >/dev/null 2>&1; then
    _Gnu="$(command -v date)"
fi
if [ -n "$_Gnu" ]; then
    mkdir -p "$_TmpRoot/gnu"
    printf '#!/bin/sh\ncase "$1" in -r) exit 1 ;; esac\nexec "%s" "$@"\n' "$_Gnu" > "$_TmpRoot/gnu/date"
    chmod +x "$_TmpRoot/gnu/date"
    t_assert_eq "17.01.2026" "$(PATH="$_TmpRoot/gnu:$PATH" TZ=UTC cd_ 1766059200 30)" "M6 GNU date"
else
    t_skip "kein GNU date"
fi
_Bsd=""
if /bin/date -r 0 +%Y >/dev/null 2>&1; then
    _Bsd=/bin/date
fi
if [ -n "$_Bsd" ]; then
    mkdir -p "$_TmpRoot/bsd"
    printf '#!/bin/sh\ncase "$1" in -d) exit 1 ;; esac\nexec "%s" "$@"\n' "$_Bsd" > "$_TmpRoot/bsd/date"
    chmod +x "$_TmpRoot/bsd/date"
    t_assert_eq "17.01.2026" "$(PATH="$_TmpRoot/bsd:$PATH" TZ=UTC cd_ 1766059200 30)" "M6 BSD date"
else
    t_skip "kein BSD date"
fi

# ---- M7-M9: Laeufe gegen einen echten Daemon -------------------------------------
if ! d_available; then
    t_skip "kein daemon-faehiges rsync"
    t_summary
fi
_Src="$_TmpRoot/src"
mkdir -p "$_Src/A/NAME"
_I=1
while [ "$_I" -le 6 ]; do
    mkdir -p "$_Src/A/NAME/$_I"
    echo "datei $_I" > "$_Src/A/NAME/$_I/f.txt"
    _I=$((_I + 1))
done

# Bericht aus der Statusdatei
rep() {
    cat "$(sval "$1" report)" 2>/dev/null
}

# M7: mit Marker
D_Comment="Testlaufwerk [w2u-idle=30d]"
if ! d_start "$_Src"; then
    t_skip "Daemon nicht startbar"
    t_summary
fi
_Z="$_TmpRoot/z7"
mkdir -p "$_Z"
_St="$_TmpRoot/st7"
_T0="$(date +%s)"
_Out="$(bash "$_Root/pull.sh" --jobs 2 --status-file "$_St" "$D_Url/A/NAME" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "M7 Lauf mit Marker: rc 0"
t_assert_eq "PASS" "$(sval "$_St" result)" "M7 result=PASS"
t_assert_eq "30" "$(sval "$_St" src_idle_days)" "M7 Status: src_idle_days=30"
_Seen="$(sval "$_St" src_seen)"
case "$_Seen" in
    ''|*[!0-9]*) _Ok=nein ;;
    *) [ "$_Seen" -ge "$_T0" ] && _Ok=ja || _Ok=nein ;;
esac
t_assert_eq "ja" "$_Ok" "M7 Status: src_seen ist ein Zeitstempel aus diesem Lauf"
_Want="$(date -d "@$((_Seen + 30 * 86400))" +%d.%m.%Y 2>/dev/null || date -r "$((_Seen + 30 * 86400))" +%d.%m.%Y 2>/dev/null)"
_Rep="$(rep "$_St")"
t_assert_contains "$_Rep" " Quelle aus      : fruehestens $_Want (Windows schaltet sich nach 30 Tagen ohne Zugriff selbst ab und loescht win2unix)" "M7 Bericht nennt das Abschaltdatum"
t_assert_contains "$_Out" "Quelle aus      : fruehestens $_Want" "M7 Zeile steht auch in der Ausgabe"
t_assert_contains "$_Rep" "ERGEBNIS: PASS" "M7 Bericht bleibt PASS"
d_stop

# M8: ohne Marker (alte Windows-Version)
D_Comment=""
if ! d_start "$_Src"; then
    t_skip "Daemon nicht startbar"
    t_summary
fi
_Z="$_TmpRoot/z8"
mkdir -p "$_Z"
_St="$_TmpRoot/st8"
_Out="$(bash "$_Root/pull.sh" --jobs 2 --status-file "$_St" "$D_Url/A/NAME" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "M8 Lauf ohne Marker: rc 0"
t_assert_eq "PASS" "$(sval "$_St" result)" "M8 result=PASS"
t_assert_eq "" "$(sval "$_St" src_idle_days)" "M8 Status: src_idle_days leer"
_Rep="$(rep "$_St")"
case "$_Rep" in
    *"Quelle aus"*) _Has=ja ;;
    *) _Has=nein ;;
esac
t_assert_eq "nein" "$_Has" "M8 Bericht ohne Zeile 'Quelle aus' (wie vor #24)"
t_assert_contains "$_Rep" "ERGEBNIS: PASS" "M8 Bericht PASS"

# M9: Abfrage der Modulliste scheitert. Ein rsync-Vorschalter laesst genau die
# Modulliste (URL ohne Modul, rsync://host:port/) scheitern, alles andere
# reicht er durch. Variante a: jede Abfrage scheitert. Variante b: nur die
# zweite (vor dem Bericht) - der Wert vom Laufbeginn bleibt.
d_stop
D_Comment="Testlaufwerk [w2u-idle=30d]"
if ! d_start "$_Src"; then
    t_skip "Daemon nicht startbar"
    t_summary
fi
_Wrap="$_TmpRoot/rsync-wrap"
cat > "$_Wrap" <<EOF
#!/bin/sh
_Last=""
for _A in "\$@"; do _Last="\$_A"; done
case "\$_Last" in
    rsync://*/*/*) ;;
    rsync://*/)
        _N=\$(cat "$_TmpRoot/root-calls" 2>/dev/null || echo 0)
        _N=\$((_N + 1))
        echo "\$_N" > "$_TmpRoot/root-calls"
        if [ "\$_N" -gt "\$(cat "$_TmpRoot/root-ok" 2>/dev/null || echo 0)" ]; then
            echo "rsync: failed to connect (Vorschalter)" >&2
            exit 10
        fi
        ;;
esac
exec "$D_Bin" "\$@"
EOF
chmod +x "$_Wrap"

echo 0 > "$_TmpRoot/root-ok"
rm -f "$_TmpRoot/root-calls"
_Z="$_TmpRoot/z9a"
mkdir -p "$_Z"
_St="$_TmpRoot/st9a"
_Out="$(bash "$_Root/pull.sh" --rsync "$_Wrap" --jobs 2 --status-file "$_St" "$D_Url/A/NAME" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "M9a Modulliste scheitert immer: rc 0"
t_assert_eq "PASS" "$(sval "$_St" result)" "M9a result=PASS"
_Calls="$(cat "$_TmpRoot/root-calls" 2>/dev/null || echo 0)"
t_assert_eq "2" "$_Calls" "M9a Modulliste wurde zweimal abgefragt (Laufbeginn, vor dem Bericht)"
t_assert_eq "" "$(sval "$_St" src_seen)" "M9a Status: kein src_seen"
_Rep="$(rep "$_St")"
case "$_Rep" in
    *"Quelle aus"*) _Has=ja ;;
    *) _Has=nein ;;
esac
t_assert_eq "nein" "$_Has" "M9a Bericht ohne 'Quelle aus'"
t_assert_contains "$_Rep" "ERGEBNIS: PASS" "M9a Bericht PASS"

echo 1 > "$_TmpRoot/root-ok"
rm -f "$_TmpRoot/root-calls"
_Z="$_TmpRoot/z9b"
mkdir -p "$_Z"
_St="$_TmpRoot/st9b"
_Out="$(bash "$_Root/pull.sh" --rsync "$_Wrap" --jobs 2 --status-file "$_St" "$D_Url/A/NAME" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "M9b nur die Abfrage vor dem Bericht scheitert: rc 0"
t_assert_eq "PASS" "$(sval "$_St" result)" "M9b result=PASS"
t_assert_eq "30" "$(sval "$_St" src_idle_days)" "M9b Wert vom Laufbeginn bleibt"
t_assert_contains "$(rep "$_St")" "Quelle aus      : fruehestens" "M9b Bericht nennt das Datum vom Laufbeginn"

t_summary

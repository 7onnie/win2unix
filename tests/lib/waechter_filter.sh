#!/usr/bin/env bash
# Wendet die Zaehl-Pipeline des AUSGELIEFERTEN Waechters (windows/rsyncd-watch.cmd,
# Issue #24) auf eine Logdatei an - ohne Windows. Gesucht wird die Zeile mit
# /C:"] connect from ", zerlegt an "|":
#   findstr ... /C:"x"        -> nur Zeilen mit x behalten  (grep -F)
#   findstr /V ... /C:"x"     -> Zeilen mit x verwerfen     (grep -vF)
#   /I                        -> ohne Gross/klein           (grep -i)
#   mehrere /C: in einem Glied -> irgendeines davon
#   find /c /v ""             -> Zeilen zaehlen
# Das Muster kommt so aus der Datei, die auf Windows laeuft - wer dort ein
# Loopback-Muster streicht, macht die Tests mit echten Logzeilen rot.
#
# wf_count <rsyncd-watch.cmd> <logdatei>  -> Zahl auf stdout (fehlendes Log: 0)

wf_count() {
    local _Cmd="$1" _Log="$2" _Line _Seg _Work _Next _Pat _Flags _N
    _Line="$(tr -d '\r' < "$_Cmd" | grep -v '^[[:space:]]*::' | grep -F '/C:"] connect from "' | head -n 1)"
    if [ -z "$_Line" ]; then
        printf 'keine-filterzeile\n'
        return 1
    fi
    _Work="$(mktemp)"
    _Next="$(mktemp)"
    if [ -f "$_Log" ]; then
        tr -d '\r' < "$_Log" > "$_Work"
    else
        : > "$_Work"
    fi
    while IFS= read -r _Seg; do
        case "$_Seg" in
            *findstr*)
                _Flags="-F"
                case "$_Seg" in
                    *" /I "*|*" /i "*) _Flags="$_Flags -i" ;;
                esac
                case "$_Seg" in
                    *" /V "*|*" /v "*) _Flags="$_Flags -v" ;;
                esac
                # Alle /C:"..." des Glieds als Musterdatei (grep -f: irgendeines)
                printf '%s\n' "$_Seg" | grep -o '/C:"[^"]*"' | sed 's|^/C:"||; s|"$||' > "$_Next.pat"
                # shellcheck disable=SC2086
                grep $_Flags -f "$_Next.pat" "$_Work" > "$_Next" || true
                mv "$_Next" "$_Work"
                rm -f "$_Next.pat"
                ;;
            *'find /c /v ""'*)
                _N="$(grep -c '' "$_Work")" || _N=0
                printf '%s\n' "$_N"
                ;;
        esac
    done < <(printf '%s\n' "$_Line" | tr '|' '\n')
    rm -f "$_Work" "$_Next" "$_Next.pat"
    return 0
}

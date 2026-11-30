# ===========================================================================
# win2unix / install.ps1 - Einzeiler-Installation auf dem Windows-Rechner
#
# Aufruf in einer PowerShell ALS ADMINISTRATOR (eine Zeile):
#   [Net.ServicePointManager]::SecurityProtocol='Tls12'; irm https://raw.githubusercontent.com/7onnie/win2unix/main/windows/install.ps1 | iex
#
# Laedt das Repo als ZIP von GitHub, legt den Ordner windows\ nach C:\win2unix
# und startet START-RSYNC-SERVER.cmd (Dienst, Firewall, Energieschema). Laeuft
# der Server schon, wird nichts ersetzt - nur START zeigt den Stand an.
#
# Alles in einem Skriptblock und ohne "exit": unter "irm | iex" schloesse ein
# exit das PowerShell-Fenster des Anwenders. Nur ASCII: irm liefert den Text
# ohne verlaessliche Kodierung.
# ===========================================================================
& {
    $_ZipUrl   = 'https://github.com/7onnie/win2unix/archive/refs/heads/main.zip'
    $_InstDir  = 'C:\win2unix'
    $_ZipSub   = 'win2unix-main\windows'

    $ErrorActionPreference = 'Stop'
    # Ohne das ist Invoke-WebRequest unter PowerShell 5 um Groessenordnungen
    # langsamer (der Fortschrittsbalken wird je Paket neu gezeichnet).
    $ProgressPreference = 'SilentlyContinue'
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {
    }

    Write-Host ''
    Write-Host ' === win2unix - Installation ===' -ForegroundColor Cyan
    Write-Host ''

    $_Id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $_IsAdmin = (New-Object Security.Principal.WindowsPrincipal($_Id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $_IsAdmin) {
        Write-Host ' [!] Diese PowerShell hat keine Administrator-Rechte.' -ForegroundColor Yellow
        Write-Host '     Startmenue -> "PowerShell" rechts anklicken -> "Als Administrator ausfuehren",'
        Write-Host '     dann die Zeile erneut einfuegen.'
        Write-Host ''
        return
    }

    # Laeuft der Server schon (eigene Aufgabe aktiv oder rsync.exe aktiv),
    # sind rsync.exe und die Cygwin-DLLs gesperrt - ersetzen ginge nur halb.
    # (Kein "schtasks ... 2>$null": unter Windows PowerShell 5.1 mit
    # ErrorActionPreference=Stop wird umgeleitetes stderr eines Programms zum
    # Abbruch. Der laufende Prozess ist ohnehin das, was zaehlt.)
    $_Running = $false
    if (Get-Process -Name rsync -ErrorAction SilentlyContinue) {
        $_Running = $true
    }

    if ($_Running -and (Test-Path (Join-Path $_InstDir 'START-RSYNC-SERVER.cmd'))) {
        Write-Host " [i] Der rsync-Server laeuft bereits - $_InstDir bleibt unveraendert." -ForegroundColor Yellow
        Write-Host '     Neu installieren: erst STOP-RSYNC-SERVER.cmd, dann diese Zeile erneut.'
    } elseif ($_Running) {
        Write-Host ' [!] Es laeuft bereits ein rsync.exe (nicht aus C:\win2unix).' -ForegroundColor Yellow
        Write-Host '     Den alten Server beenden (Fenster schliessen oder STOP-RSYNC-SERVER.cmd'
        Write-Host '     im alten Ordner), dann diese Zeile erneut einfuegen.'
        Write-Host ''
        return
    } else {
        $_Tmp = Join-Path $env:TEMP ('win2unix-' + [guid]::NewGuid().ToString('N'))
        $_Zip = "$_Tmp.zip"
        try {
            Write-Host " [+] Lade $_ZipUrl ..."
            Invoke-WebRequest -Uri $_ZipUrl -OutFile $_Zip -UseBasicParsing
            Write-Host ' [+] Entpacke ...'
            New-Item -ItemType Directory -Path $_Tmp -Force | Out-Null
            if (Get-Command Expand-Archive -ErrorAction SilentlyContinue) {
                Expand-Archive -Path $_Zip -DestinationPath $_Tmp -Force
            } else {
                # PowerShell 4 und aelter: kein Expand-Archive.
                $_Shell = New-Object -ComObject Shell.Application
                $_Shell.Namespace($_Tmp).CopyHere($_Shell.Namespace($_Zip).Items(), 0x14)
            }
            $_Src = Join-Path $_Tmp $_ZipSub
            if (-not (Test-Path (Join-Path $_Src 'START-RSYNC-SERVER.cmd'))) {
                throw "im ZIP fehlt $_ZipSub\START-RSYNC-SERVER.cmd"
            }
            New-Item -ItemType Directory -Path $_InstDir -Force | Out-Null
            Copy-Item -Path (Join-Path $_Src '*') -Destination $_InstDir -Recurse -Force
            Write-Host " [+] Installiert nach $_InstDir" -ForegroundColor Green
        } catch {
            Write-Host " [!] Installation fehlgeschlagen: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host '     Ohne Internet: den Ordner windows\ aus dem Repo per USB-Stick kopieren'
            Write-Host '     und darin START-RSYNC-SERVER.cmd doppelklicken.'
            Write-Host ''
            return
        } finally {
            Remove-Item -Path $_Zip -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $_Tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    $ErrorActionPreference = 'Continue'
    Write-Host ' [+] Starte START-RSYNC-SERVER.cmd ...'
    Write-Host ''
    # "elevated": diese Sitzung ist schon Administrator, START soll nicht noch
    # einmal per UAC ein zweites Fenster oeffnen.
    & cmd.exe /c "`"$_InstDir\START-RSYNC-SERVER.cmd`" elevated"
}

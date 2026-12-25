#!/usr/bin/env bash
#
# claude-cli-controller
# Startet, überwacht und verwaltet mehrere Claude Code CLI Sessions in tmux.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CLAUDE_CTRL_CONFIG:-$SCRIPT_DIR/config/sessions.conf}"
STATE_DIR="${CLAUDE_CTRL_STATE_DIR:-$HOME/.local/state/claude-cli-controller}"
LOG_DIR="$STATE_DIR/logs"
TMUX_SOCK="$STATE_DIR/tmux.sock"
CLAUDE_BIN="${CLAUDE_BIN:-claude}"
SUPERVISE_INTERVAL="${CLAUDE_CTRL_INTERVAL:-15}"
PROJECTS_BASE_DIR="${CLAUDE_CTRL_PROJECTS_DIR:-$HOME/projects}"
CLAUDE_JSON="${CLAUDE_CTRL_CLAUDE_JSON:-$HOME/.claude.json}"
AUTO_TRUST="${CLAUDE_CTRL_AUTO_TRUST:-1}"
REMOTE_CONTROL="${CLAUDE_CTRL_REMOTE_CONTROL:-1}"

BACKOFF_DIR="$STATE_DIR/backoff"
# Backoff-Zeiten in Sekunden je Fehlversuch (Index = fail_count-1), letzter
# Wert wird bei weiteren Versuchen wiederholt (Deckel bei 15min).
BACKOFF_SCHEDULE=(15 30 60 120 300 900)
FAILED_THRESHOLD=5

mkdir -p "$STATE_DIR" "$LOG_DIR" "$BACKOFF_DIR"
# Logs enthalten die komplette Terminal-Ausgabe jeder Session (potenziell
# Secrets). "chmod" statt nur "mkdir -m", damit auch bereits vorhandene
# Verzeichnisse aus älteren Versionen nachträglich abgesichert werden -
# ein Verzeichnis-Recht von 700 reicht aus, um andere lokale User vom
# Zugriff auf die Dateien darin auszuschliessen, unabhängig von deren
# eigenem Modus.
chmod 700 "$STATE_DIR" "$LOG_DIR" "$BACKOFF_DIR" 2>/dev/null || true

tmux_() { tmux -S "$TMUX_SOCK" "$@"; }

# Nach stderr statt stdout: mehrere Funktionen (build_cmd, resolve_target,
# config_get_workdir) werden per "$(...)" aufgerufen, deren stdout also als
# Rückgabewert interpretiert wird - eine log-Zeile auf stdout würde dort
# den eigentlichen Rückgabewert verunreinigen. journalctl/systemctl
# erfassen stderr genauso wie stdout, im Terminal ist ebenfalls kein
# Unterschied sichtbar.
log() { printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" >&2; }

# Reines Bash-Trimming (kein "echo | xargs"): xargs interpretiert
# Anführungszeichen selbst und bricht bei Werten wie "O'Briens-Projekt"
# mit "unmatched quote" ab, was unter set -e das ganze Skript beendet.
trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# Nur unproblematische Zeichen erlauben (Buchstaben inkl. Umlaute per
# [:alpha:]/UTF-8-Locale, Ziffern, Leerzeichen, Bindestrich, Unterstrich).
# Blockiert insbesondere Anführungszeichen, Semikolon, $, Backtick,
# Backslash, /, |, &, <, >, (, ), {, }, # und ".". $name landet sonst
# ungefiltert in tmux-Kommandos (pipe-pane läuft über eine Shell) und im
# Default-Pfad $PROJECTS_BASE_DIR/$name — Shell-Injection
# (per PoC bestätigt; zündet verzögert, sobald die betroffene Session/Pane
# endet).
# Zusätzlich mindestens ein Buchstabe Pflicht: verhindert rein numerische
# Namen wie "2024", die "resolve_target" sonst immer als Listenindex statt
# als Namen interpretiert und dadurch nie per Namen ansprechbar wären.
valid_name() {
    local n="$1"
    [[ "$n" =~ ^[[:alpha:][:digit:]_-][[:alpha:][:digit:]\ _-]{0,63}$ ]] || return 1
    [[ "$n" =~ [[:alpha:]] ]]
}

# Config-Felder sind Semikolon-getrennt und zeilenbasiert: ein ";" oder
# Zeilenumbruch im Wert würde die Zeile in sessions.conf stillschweigend
# verschieben bzw. aufspalten. Für workdir/resume/extra_args beim Schreiben
# über "new"/"edit" prüfen.
valid_field() {
    [[ "$2" != *[';'$'\n'$'\r']* ]] || {
        log ERROR "Ungültiger Wert für $1: Semikolon und Zeilenumbruch sind in sessions.conf-Feldern nicht erlaubt"
        return 1
    }
}

# Backoff-Zustand pro Session: "$BACKOFF_DIR/<name>" enthält
# "fail_count;last_attempt_epoch". Verhindert, dass eine dauerhaft
# fehlschlagende Session (z.B. "--continue" ohne vorhandene Konversation,
# siehe docs/SESSIONS.md) den Supervisor in eine ungebremste
# Neustart-Schleife alle $SUPERVISE_INTERVAL Sekunden zwingt.
backoff_file() { printf '%s/%s' "$BACKOFF_DIR" "$(printf '%s' "$1" | tr '/ ' '__')"; }
backoff_read() { local f; f="$(backoff_file "$1")"; [[ -f "$f" ]] && cat "$f" || echo "0;0"; }
backoff_write() { printf '%s;%s\n' "$2" "$3" > "$(backoff_file "$1")"; }
backoff_clear() { rm -f "$(backoff_file "$1")"; }
backoff_delay_for() {
    local idx=$(( $1 - 1 ))
    (( idx < 0 )) && idx=0
    (( idx >= ${#BACKOFF_SCHEDULE[@]} )) && idx=$((${#BACKOFF_SCHEDULE[@]} - 1))
    echo "${BACKOFF_SCHEDULE[$idx]}"
}

ensure_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        mkdir -p "$(dirname "$CONFIG_FILE")"
        cat > "$CONFIG_FILE" <<'HEADER'
# claude-cli-controller: Session-Definitionen
#
# Format (Semikolon-getrennt, kein Semikolon in den Feldern selbst):
#   name;workdir;resume;extra_args;status
#
#   name        eindeutiger tmux-Session-Name: Buchstaben (inkl. Umlaute),
#               Ziffern, Leerzeichen, "-", "_", max. 64 Zeichen, mindestens
#               ein Buchstabe
#   workdir     Arbeitsverzeichnis für "claude" (leer = $HOME)
#   resume      leer = neue Session; "last"/"continue" = --continue;
#               <session-uuid> = --resume <session-uuid> (andere Werte
#               werden verworfen, die Session startet dann ohne --resume)
#   extra_args  zusätzliche CLI-Flags, z.B. --permission-mode acceptEdits
#   status      "active" (Standard, leer = active) oder "archived"
#               (wird bei start/supervise übersprungen)
#
# Normalerweise über ./controller.sh new/archive/unarchive/edit pflegen.
# Zeilen mit "#" und leere Zeilen werden ignoriert.
HEADER
        log INFO "Neue Config angelegt: $CONFIG_FILE"
    fi
}

require_config() {
    [[ -f "$CONFIG_FILE" ]] || { log ERROR "Config nicht gefunden: $CONFIG_FILE (siehe: controller.sh new)"; exit 1; }
}

# Liest CONFIG_FILE EINMAL pro Skriptaufruf in parallele Arrays ein, statt
# dass jede der Lookup-Funktionen unten (früher: each_session,
# session_defined, resolve_target, config_get_workdir, cmd_list) die Datei
# separat öffnet und die Semikolon-Zeilen erneut parst. Ungültige Namen
# werden hier zentral einmal gefiltert+geloggt statt in jeder Funktion
# einzeln (zentrales Parsing, Duplikat-Erkennung). Schreibzugriffe laufen
# über config_rewrite (zeilenbasiert, erhält Kommentare/Formatierung exakt)
# und setzen SESSIONS_LOADED=0, damit ein nachfolgender Aufruf hier neu
# einliest.
SESSION_NAMES=(); SESSION_WORKDIRS=(); SESSION_RESUMES=(); SESSION_EXTRAS=(); SESSION_STATUSES=()
SESSIONS_LOADED=0

# sessions.conf ist effektiv Shell-Code (resume/extra_args landen
# unquotiert im Kommandostring, siehe docs/SESSIONS.md) - warnen, falls
# andere lokale User sie beschreiben können.
check_config_perms() {
    local perms; perms="$(stat -c '%a' "$CONFIG_FILE" 2>/dev/null)" || return 0
    local group_digit="${perms: -2:1}" other_digit="${perms: -1}"
    if (( (10#$group_digit & 2) || (10#$other_digit & 2) )); then
        log WARN "$CONFIG_FILE ist für andere lokale User beschreibbar (Rechte: $perms) - resume/extra_args werden als Shell-Code ausgeführt. Empfehlung: chmod 600 $CONFIG_FILE"
    fi
}

load_sessions() {
    (( SESSIONS_LOADED )) && return 0
    SESSIONS_LOADED=1
    SESSION_NAMES=(); SESSION_WORKDIRS=(); SESSION_RESUMES=(); SESSION_EXTRAS=(); SESSION_STATUSES=()
    [[ -f "$CONFIG_FILE" ]] || return 0
    check_config_perms
    local name workdir resume extra status existing
    while IFS=';' read -r name workdir resume extra status || [[ -n "$name" ]]; do
        [[ -z "$name" || "$name" =~ ^[[:space:]]*# ]] && continue
        name="$(trim "$name")"
        workdir="$(trim "${workdir:-}")"
        resume="$(trim "${resume:-}")"
        extra="$(trim "${extra:-}")"
        status="$(trim "${status:-}")"
        [[ -z "$status" ]] && status="active"
        if ! valid_name "$name"; then
            log ERROR "[$name] ungültiger Session-Name in $CONFIG_FILE (nur Buchstaben/Ziffern/Leerzeichen/-/_, mind. 1 Buchstabe), Zeile wird übersprungen"
            continue
        fi
        for existing in "${SESSION_NAMES[@]}"; do
            if [[ "$existing" == "$name" ]]; then
                log WARN "[$name] mehrfach in $CONFIG_FILE definiert - weitere Definition wird ignoriert, erste gilt"
                continue 2
            fi
        done
        SESSION_NAMES+=("$name")
        SESSION_WORKDIRS+=("$workdir")
        SESSION_RESUMES+=("$resume")
        SESSION_EXTRAS+=("$extra")
        SESSION_STATUSES+=("$status")
    done < "$CONFIG_FILE"
}

# Ruft $1 (callback) je Session mit name workdir resume extra status auf.
each_session() {
    local callback="$1" i
    if [[ ! -f "$CONFIG_FILE" ]]; then
        log WARN "Config nicht gefunden: $CONFIG_FILE — noch keine Sessions konfiguriert (siehe: controller.sh new)"
        return 0
    fi
    load_sessions
    for (( i=0; i<${#SESSION_NAMES[@]}; i++ )); do
        # "|| true": ein Fehler in einer einzelnen Session (z.B. fehlendes
        # workdir in start_one) darf unter set -e nicht die Verarbeitung
        # aller weiteren Sessions abbrechen. start_one loggt den Fehler
        # bereits selbst, bevor es return 1 liefert.
        "$callback" "${SESSION_NAMES[$i]}" "${SESSION_WORKDIRS[$i]}" "${SESSION_RESUMES[$i]}" "${SESSION_EXTRAS[$i]}" "${SESSION_STATUSES[$i]}" || true
    done
}

session_exists() { tmux_ has-session -t "=$1" 2>/dev/null; }

session_defined() {
    local target="$1" i
    load_sessions
    for (( i=0; i<${#SESSION_NAMES[@]}; i++ )); do
        [[ "${SESSION_NAMES[$i]}" == "$target" ]] && return 0
    done
    return 1
}

# Gibt zu einer Nummer (aus "list") den zugehörigen Session-Namen aus,
# oder den Namen unverändert zurück falls kein reiner Zahlenwert übergeben wurde.
resolve_target() {
    local arg="$1"
    if [[ "$arg" =~ ^[0-9]+$ ]]; then
        require_config
        load_sessions
        local idx=$((arg - 1))
        if (( idx < 0 || idx >= ${#SESSION_NAMES[@]} )); then
            log ERROR "Keine Session mit Nummer $arg (siehe: controller.sh list)"
            exit 1
        fi
        echo "${SESSION_NAMES[$idx]}"
    else
        echo "$arg"
    fi
}

# Gibt das Workdir-Feld der Session $1 aus sessions.conf zurück (leer,
# falls nicht gefunden).
config_get_workdir() {
    local target="$1" i
    load_sessions
    for (( i=0; i<${#SESSION_NAMES[@]}; i++ )); do
        [[ "${SESSION_NAMES[$i]}" == "$target" ]] && { echo "${SESSION_WORKDIRS[$i]}"; return 0; }
    done
}

# Gemeinsamer Kern aller Schreibzugriffe auf sessions.conf: schreibt die
# Datei zeilenweise neu (Kommentare/Leerzeilen/Formatierung bleiben exakt
# erhalten) und ändert nur die Zeile der Session $1. $2 = Operation:
#   status <neu>                          Status-Feld setzen
#   remove                                Zeile entfernen
#   rename <neu>                          Name-Feld setzen
#   edit <set_w> <w> <set_r> <r> <set_e> <e>
#                                         workdir/resume/extra_args setzen
#                                         (set_*: 0/1 = Feld überschreiben)
config_rewrite() {
    local target="$1" op="$2"
    shift 2
    require_config
    local tmpfile
    tmpfile="$(mktemp "${CONFIG_FILE}.XXXXXX")"
    local line name workdir resume extra status found=0
    while IFS='' read -r line || [[ -n "$line" ]]; do
        if [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]]; then
            printf '%s\n' "$line" >> "$tmpfile"
            continue
        fi
        IFS=';' read -r name workdir resume extra status <<< "$line"
        if [[ "$(trim "$name")" != "$target" ]]; then
            printf '%s\n' "$line" >> "$tmpfile"
            continue
        fi
        found=1
        name="$(trim "$name")"; workdir="$(trim "${workdir:-}")"
        resume="$(trim "${resume:-}")"; extra="$(trim "${extra:-}")"; status="$(trim "${status:-}")"
        case "$op" in
            remove) continue ;;
            status) status="$1" ;;
            rename) name="$1" ;;
            edit)
                (( $1 )) && workdir="$2"
                (( $3 )) && resume="$4"
                (( $5 )) && extra="$6"
                ;;
        esac
        printf '%s;%s;%s;%s;%s\n' "$name" "$workdir" "$resume" "$extra" "$status" >> "$tmpfile"
    done < "$CONFIG_FILE"
    if [[ "$found" -eq 0 ]]; then
        rm -f "$tmpfile"
        log ERROR "[$target] nicht in $CONFIG_FILE gefunden"
        exit 1
    fi
    mv "$tmpfile" "$CONFIG_FILE"
    SESSIONS_LOADED=0
}

# Schreibt für die Session $1 den Status-Wert $2 in die Config zurück.
config_set_status() { config_rewrite "$1" status "$2"; }

# Entfernt die Zeile der Session $1 komplett (Gegenstück zu config_set_status).
config_remove_entry() { config_rewrite "$1" remove; }

# Benennt die Session $1 zu $2 um. Für "rename".
config_rename_entry() { config_rewrite "$1" rename "$2"; }

# Ändert gezielt workdir/resume/extra_args der Session $1, je nachdem
# welches der set_*-Flags (0/1) gesetzt ist. Für "edit".
config_edit_entry() { config_rewrite "$1" edit "$2" "$3" "$4" "$5" "$6" "$7"; }

# Schreibt hasTrustDialogAccepted=true für das Verzeichnis $1 in
# ~/.claude.json (Rückgabe 0 bei Erfolg). Dateirechte der Datei bleiben
# erhalten (sie enthält Konto-Informationen, typischerweise Modus 600).
write_trust() {
    local dir="$1"
    CLAUDE_CTRL_TRUST_DIR="$dir" CLAUDE_CTRL_TRUST_FILE="$CLAUDE_JSON" python3 <<'PYEOF'
import json, os, shutil

path = os.environ["CLAUDE_CTRL_TRUST_FILE"]
target = os.environ["CLAUDE_CTRL_TRUST_DIR"]

with open(path) as f:
    data = json.load(f)

projects = data.setdefault("projects", {})
entry = projects.setdefault(target, {})
entry.setdefault("allowedTools", [])
entry["hasTrustDialogAccepted"] = True

tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
shutil.copymode(path, tmp)
os.replace(tmp, path)
PYEOF
}

# Markiert $1 in ~/.claude.json als vertrauenswürdig, damit "claude" beim
# ersten Start in einer unbeaufsichtigten tmux-Session nicht auf die
# interaktive Trust-Abfrage wartet. Automatisch nur für Projekte, die über
# "controller.sh new" selbst angelegt wurden (abschaltbar über
# CLAUDE_CTRL_AUTO_TRUST=0); für bestehende Verzeichnisse gibt es den
# expliziten Befehl "controller.sh trust".
trust_project_dir() {
    local dir="$1"
    [[ "$AUTO_TRUST" == "1" ]] || return 0
    if [[ ! -f "$CLAUDE_JSON" ]]; then
        log WARN "$CLAUDE_JSON nicht gefunden, überspringe Auto-Trust für $dir"
        return 0
    fi
    if ! write_trust "$dir"; then
        log WARN "[$dir] konnte nicht automatisch als vertrauenswürdig markiert werden"
        return 0
    fi
    log INFO "[$dir] als vertrauenswürdig markiert (hasTrustDialogAccepted=true)"
}

build_cmd() {
    local name="$1" resume="$2" extra="$3"
    local cmd="$CLAUDE_BIN"
    case "$resume" in
        "") ;;
        last|continue) cmd="$cmd --continue" ;;
        # Nur "last"/"continue" oder eine Session-UUID (Format wie von
        # "claude" selbst vergeben, z.B. 16999acc-1280-4d8f-b168-...)
        # zulassen und sauber quoten - für diesen Wert ist nie Shell-
        # Syntax nötig, ein unquotierter, unvalidierter Wert wäre sonst
        # ein weiterer Injection-Pfad neben dem bereits validierten $name.
        [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]-[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]-[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]-[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]-[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
            cmd="$cmd --resume $(printf '%q' "$resume")" ;;
        *)
            log ERROR "[$name] ungültiger resume-Wert '$resume' in $CONFIG_FILE (erlaubt: leer, 'last', 'continue' oder eine Session-UUID) - Session startet ohne --resume"
            ;;
    esac
    [[ "$REMOTE_CONTROL" == "1" ]] && cmd="$cmd --remote-control $(printf '%q' "$name")"
    [[ -n "$extra" ]] && cmd="$cmd $extra"
    echo "$cmd"
}

start_one() {
    local name="$1" workdir="$2" resume="$3" extra="$4" status="${5:-active}"
    if [[ "$status" == "archived" ]]; then
        backoff_clear "$name"
        # Nur warnen, KEIN aktiver Stopp: eine Session, die z.B. durch
        # manuelles Editieren von sessions.conf (statt über "archive",
        # das explizit stoppt) als archived markiert wurde, aber noch
        # läuft, bleibt bewusst unangetastet - ein automatischer Zwangs-
        # Stopp würde bei jedem Tick (SUPERVISE_INTERVAL) auch eine gerade
        # aktiv genutzte Session treffen können, z.B. durch einen bloßen
        # Tippfehler beim Editieren. Sessions werden nur über
        # explizite Aktionen gestoppt, nie automatisch im Hintergrund.
        if session_exists "$name"; then
            log WARN "[$name] ist als 'archived' markiert, läuft aber noch - kein automatischer Stopp. Zum Stoppen: controller.sh archive $name"
        fi
        return 0
    fi
    if session_exists "$name"; then
        backoff_clear "$name"
        log INFO "[$name] läuft bereits, überspringe"
        return 0
    fi

    local fail_count last_attempt now
    IFS=';' read -r fail_count last_attempt <<< "$(backoff_read "$name")"
    now=$(date +%s)
    if (( fail_count > 0 )); then
        local delay; delay="$(backoff_delay_for "$fail_count")"
        if (( now - last_attempt < delay )); then
            # Noch in der Backoff-Pause: diesen Tick still übergehen,
            # kein Log-Spam alle $SUPERVISE_INTERVAL Sekunden.
            return 0
        fi
    fi

    if [[ -n "$workdir" && ! -d "$workdir" ]]; then
        log ERROR "[$name] Arbeitsverzeichnis fehlt: $workdir"
        backoff_write "$name" "$((fail_count + 1))" "$now"
        return 1
    fi
    local cmd attempt=$((fail_count + 1))
    cmd="$(build_cmd "$name" "$resume" "$extra")"
    if (( attempt >= FAILED_THRESHOLD )); then
        log WARN "[$name] Versuch $attempt in Folge (Backoff aktiv, letzter Fehlversuch vor $((now - last_attempt))s)"
    fi
    log INFO "[$name] starte: $cmd (cwd=${workdir:-$HOME})"
    backoff_write "$name" "$attempt" "$now"
    tmux_ new-session -d -s "$name" -c "${workdir:-$HOME}" "$cmd"
    # Kein "-t =$name" hier: tmux' exaktes Match bricht bei pipe-pane
    # (anders als bei has-session) mit "can't find pane", sobald $name ein
    # Leerzeichen enthält (getestet mit tmux 3.4) — real vorkommende
    # Namen wie "CamDisplay Schützen" würden sonst nie geloggt. Die
    # eigentliche Injection wird bereits durch valid_name() verhindert;
    # printf %q auf den Logpfad bleibt als zusätzliche Absicherung.
    # "|| true": fängt eine bereits beendete Pane ab (z.B. ein extrem
    # schnell fehlschlagendes "claude --continue", oder in Tests ein
    # Dummy-Binary wie /bin/true) - ohne diesen Guard würde ein
    # fehlschlagendes Log-Setup den gesamten "new"/"start"-Aufruf per
    # set -e abbrechen, obwohl die Session selbst erfolgreich erstellt
    # wurde. Aufgefallen beim Schreiben der bats-Tests.
    tmux_ pipe-pane -t "$name" -o "cat >> $(printf '%q' "$LOG_DIR/$name.log")" || true
}

stop_one() {
    local name="$1"
    if ! session_exists "$name"; then
        log INFO "[$name] läuft nicht"
        return 0
    fi
    log INFO "[$name] stoppe (2x C-c, dann kill falls nötig)"
    # Claude Code braucht zwei C-c IM SELBEN kurzen Zeitfenster zum Beenden:
    # der erste zeigt nur "Press Ctrl-C again to exit" und setzt sich bei
    # zu großem Abstand zurück. Verifiziert (tmux 3.4):
    # 0.3s Abstand reicht sicher, >1.5s Abstand reicht NICHT.
    tmux_ send-keys -t "$name" C-c || true
    sleep 0.3
    tmux_ send-keys -t "$name" C-c || true
    sleep 2
    if session_exists "$name"; then
        tmux_ kill-session -t "$name" || true
    fi
}

status_one() {
    local name="$1" workdir="$2" resume="$3" extra="$4" status="$5"
    local running="stopped"
    session_exists "$name" && running="running"
    printf '  [%-8s] [%-8s] %-20s %s%s\n' "$status" "$running" "$name" "$workdir" "$(backoff_note "$name" "$running")"
}

# Hängt bei wiederholt fehlschlagenden Sessions einen Hinweis an (siehe
# start_one/backoff_*), sonst leer.
backoff_note() {
    local name="$1" running="$2"
    [[ "$running" == "stopped" ]] || return 0
    local fail_count last_attempt
    IFS=';' read -r fail_count last_attempt <<< "$(backoff_read "$name")"
    (( fail_count >= FAILED_THRESHOLD )) || return 0
    printf '  [failed: %s Versuche, zuletzt vor %ss]' "$fail_count" "$(( $(date +%s) - last_attempt ))"
}

# Schreibt einen lesbaren Klartext-Schnappschuss des aktuellen Pane-Inhalts
# nach "$LOG_DIR/<name>.snapshot.txt" (überschrieben, kein Anhängen).
# Ergänzt die vollständige, aber ANSI-verseuchte pipe-pane-Mitschrift in
# "<name>.log" um eine schnell lesbare Momentaufnahme für Menschen - ersetzt
# sie bewusst NICHT: periodische Snapshots könnten Ausgaben zwischen zwei
# Intervallen verpassen (Scrollback-Limit), was für Fehlerdiagnose (z.B.
# Backoff: "warum scheitert die Session wiederholt?") die falsche Wahl
# wäre. Wird vom Supervisor-Loop alle SUPERVISE_INTERVAL Sekunden für
# jede laufende Session aufgerufen.
snapshot_one() {
    local name="$1"
    session_exists "$name" || return 0
    tmux_ capture-pane -p -t "$name" > "$LOG_DIR/$name.snapshot.txt" 2>/dev/null || true
}

cmd_start_all() { each_session start_one; }

# Stoppt alle Sessions PARALLEL (SIGINT an alle gleichzeitig, dann ein
# gemeinsames, zeitlich begrenztes Warten) statt seriell mit "sleep 2" pro
# Session wie stop_one — bei vielen Sessions sonst zu langsam für
# TimeoutStopSec der systemd-Unit, und der einzige Stop-Pfad (siehe
# cmd_supervise-Trap, ExecStop wurde bewusst aus der Unit entfernt) muss
# in jedem Fall darunter bleiben.
cmd_stop_all() {
    load_sessions
    local i names=()
    for (( i=0; i<${#SESSION_NAMES[@]}; i++ )); do
        if session_exists "${SESSION_NAMES[$i]}"; then
            log INFO "[${SESSION_NAMES[$i]}] stoppe (2x C-c)"
            tmux_ send-keys -t "${SESSION_NAMES[$i]}" C-c || true
            names+=("${SESSION_NAMES[$i]}")
        fi
    done
    (( ${#names[@]} == 0 )) && return 0

    # Zweites C-c für alle im selben kurzen Zeitfenster (siehe stop_one) -
    # EIN gemeinsames sleep statt pro Session, damit alle innerhalb
    # des ~1s-Fensters bleiben, das Claude Code für den zweiten Ctrl-C
    # erwartet.
    sleep 0.3
    local name
    for name in "${names[@]}"; do
        tmux_ send-keys -t "$name" C-c || true
    done

    local waited=0 max_wait=10 still_running
    while (( waited < max_wait )); do
        still_running=0
        for name in "${names[@]}"; do
            session_exists "$name" && still_running=1
        done
        (( still_running == 0 )) && break
        sleep 1
        waited=$((waited + 1))
    done

    for name in "${names[@]}"; do
        if session_exists "$name"; then
            log INFO "[$name] reagiert nicht, kill-session"
            tmux_ kill-session -t "$name" || true
        fi
    done
}

cmd_status_all() { echo "Claude CLI Sessions ($TMUX_SOCK):"; each_session status_one; }
cmd_restart_all() { cmd_stop_all; sleep 1; cmd_start_all; }

# Maschinenlesbare Variante von "status" für Monitoring (z.B. Home-
# Assistant Command-Line-Sensor). fail_count/last_attempt_epoch sind die
# vom Backoff getrackten Werte (siehe backoff_*) - "fail_count" zählt
# Fehlversuche IN FOLGE seit dem letzten Erfolg, nicht die Lifetime-Anzahl
# an Neustarts, um hier keine Zahl vorzutäuschen, die tatsächlich nicht
# getrackt wird.
cmd_status_json() {
    load_sessions
    local i name status running fail_count last_attempt
    {
        for (( i=0; i<${#SESSION_NAMES[@]}; i++ )); do
            name="${SESSION_NAMES[$i]}"
            status="${SESSION_STATUSES[$i]}"
            running="stopped"
            session_exists "$name" && running="running"
            IFS=';' read -r fail_count last_attempt <<< "$(backoff_read "$name")"
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$status" "$running" "${SESSION_WORKDIRS[$i]}" "$fail_count" "$last_attempt"
        done
    } | python3 -c '
import json, sys
out = []
for line in sys.stdin:
    line = line.rstrip("\n")
    if not line:
        continue
    name, status, running, workdir, fail_count, last_attempt = line.split("\t")
    fail_count = int(fail_count)
    out.append({
        "name": name,
        "status": status,
        "running": running == "running",
        "workdir": workdir,
        "fail_count": fail_count,
        "last_attempt_epoch": int(last_attempt) if fail_count > 0 else None,
    })
print(json.dumps(out, indent=2))
'
}

# Nummerierte Übersicht aller konfigurierten Sessions (auch archivierte),
# als Basis für "controller.sh archive/unarchive <nr>".
cmd_list() {
    require_config
    load_sessions
    printf '%-3s %-9s %-9s %-20s %s\n' "Nr" "Status" "Läuft" "Name" "Workdir"
    local i running
    for (( i=0; i<${#SESSION_NAMES[@]}; i++ )); do
        running="stopped"
        session_exists "${SESSION_NAMES[$i]}" && running="running"
        printf '%-3s %-9s %-9s %-20s %s%s\n' "$((i+1))" "${SESSION_STATUSES[$i]}" "$running" "${SESSION_NAMES[$i]}" "${SESSION_WORKDIRS[$i]}" "$(backoff_note "${SESSION_NAMES[$i]}" "$running")"
    done
}

# Legt ein neues Projekt an: Verzeichnis erstellen, in sessions.conf
# eintragen und sofort starten.
cmd_new() {
    local name="${1:?Aufruf: controller.sh new <name> [workdir] [resume] [extra_args]}"
    local workdir="${2:-$PROJECTS_BASE_DIR/$name}"
    local resume="${3-last}"
    local extra="${4:-}"

    ensure_config
    if ! valid_name "$name"; then
        log ERROR "[$name] ungültiger Session-Name (nur Buchstaben/Ziffern/Leerzeichen/-/_ erlaubt, max. 64 Zeichen)"
        exit 1
    fi
    valid_field workdir "$workdir" && valid_field resume "$resume" && valid_field extra_args "$extra" || exit 1
    if session_defined "$name"; then
        log ERROR "[$name] existiert bereits in $CONFIG_FILE"
        exit 1
    fi

    # Nur neu angelegte Verzeichnisse automatisch trusten (siehe
    # trust_project_dir) — ein bereits vorhandenes Verzeichnis (z.B. ein
    # fremdes Repo als explizites $workdir) soll den Trust-Dialog nicht
    # stillschweigend umgehen.
    local created_workdir=0
    [[ -e "$workdir" ]] || created_workdir=1
    mkdir -p "$workdir"
    log INFO "[$name] Verzeichnis angelegt: $workdir"

    printf '%s;%s;%s;%s;active\n' "$name" "$workdir" "$resume" "$extra" >> "$CONFIG_FILE"
    log INFO "[$name] in $CONFIG_FILE eingetragen"

    if (( created_workdir )); then
        trust_project_dir "$workdir"
    else
        log WARN "[$name] Verzeichnis existierte bereits, Auto-Trust übersprungen — Trust-Dialog ggf. manuell in 'controller.sh attach $name' bestätigen"
    fi
    # Erststart: "$workdir" wurde soeben angelegt, es gibt also garantiert
    # noch keine Konversation. "claude --continue" bricht in diesem Fall
    # mit "No conversation found to continue" ab statt neu zu starten -
    # daher hier immer ohne resume starten. Ab dem zweiten Start (Restart/
    # Reboot) greift dann der in sessions.conf hinterlegte $resume-Wert.
    start_one "$name" "$workdir" "" "$extra" "active"
}

# Stoppt eine Session und markiert sie als archiviert, sodass start/supervise
# sie künftig überspringen (Eintrag bleibt zur Historie erhalten).
cmd_archive() {
    local target="${1:?Aufruf: controller.sh archive <nr|name> (siehe: controller.sh list)}"
    local name; name="$(resolve_target "$target")"
    session_defined "$name" || { log ERROR "[$name] nicht in $CONFIG_FILE gefunden"; exit 1; }
    stop_one "$name"
    config_set_status "$name" "archived"
    log INFO "[$name] archiviert (gestoppt, wird bei start/supervise übersprungen)"
}

# Macht eine archivierte Session wieder startbar (startet sie nicht automatisch).
cmd_unarchive() {
    local target="${1:?Aufruf: controller.sh unarchive <nr|name> (siehe: controller.sh list)}"
    local name; name="$(resolve_target "$target")"
    session_defined "$name" || { log ERROR "[$name] nicht in $CONFIG_FILE gefunden"; exit 1; }
    config_set_status "$name" "active"
    log INFO "[$name] reaktiviert (mit 'controller.sh start' wieder starten)"
}

# Entfernt eine Session vollständig aus sessions.conf (Gegenstück zu
# "archive", das den Eintrag zur Historie behält). Stoppt die Session
# vorher, falls sie noch läuft. Das Arbeitsverzeichnis bleibt standardmäßig
# erhalten (nur der Controller-Eintrag verschwindet) - erst mit
# --purge-workdir wird es zusätzlich unwiderruflich gelöscht.
cmd_delete() {
    local usage="Aufruf: controller.sh delete <nr|name> [--purge-workdir [--force]]"
    local target="${1:?$usage}"
    shift
    local purge="" force=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --purge-workdir) purge="--purge-workdir" ;;
            --force)         force="--force" ;;
            *) log ERROR "Unbekannte Option: $1 ($usage)"; exit 1 ;;
        esac
        shift
    done
    if [[ -n "$force" && -z "$purge" ]]; then
        log ERROR "--force ist nur zusammen mit --purge-workdir sinnvoll ($usage)"
        exit 1
    fi
    local name; name="$(resolve_target "$target")"
    session_defined "$name" || { log ERROR "[$name] nicht in $CONFIG_FILE gefunden"; exit 1; }

    local workdir
    workdir="$(config_get_workdir "$name")"

    stop_one "$name"
    config_remove_entry "$name"
    log INFO "[$name] aus $CONFIG_FILE entfernt"

    if [[ "$purge" == "--purge-workdir" ]]; then
        # Leitplanken gegen einen Tippfehler in sessions.conf's workdir-Feld
        # (z.B. workdir=/home/user statt .../home/user/x), der sonst
        # unwiderruflich per "rm -rf" ausgeführt würde.
        local real_workdir=""
        [[ -n "$workdir" ]] && real_workdir="$(realpath -- "$workdir" 2>/dev/null || true)"
        if [[ -z "$real_workdir" || ! -d "$real_workdir" ]]; then
            log WARN "[$name] Workdir existiert nicht (mehr), nichts zu löschen: ${workdir:-<leer>}"
        else
            local real_base real_home
            real_base="$(realpath -- "$PROJECTS_BASE_DIR" 2>/dev/null || echo "$PROJECTS_BASE_DIR")"
            real_home="$(realpath -- "$HOME" 2>/dev/null || echo "$HOME")"
            # Auch übergeordnete Verzeichnisse (z.B. /home) ablehnen: "rm -rf"
            # würde $HOME bzw. alle Projekte mitlöschen. Der angehängte "/"
            # deckt Gleichheit ab, ohne /home/user mit /home/user2 zu verwechseln.
            if [[ "$real_workdir" == "/" || "$real_home/" == "$real_workdir/"* || "$real_base/" == "$real_workdir/"* ]]; then
                log ERROR "[$name] '$real_workdir' ist oder enthält /, \$HOME oder das Projektverzeichnis - Löschen abgelehnt (auch mit --force)."
                exit 1
            fi
            if [[ "$real_workdir" != "$real_base"/* && "$force" != "--force" ]]; then
                log ERROR "[$name] '$real_workdir' liegt außerhalb von PROJECTS_BASE_DIR ('$real_base') - zur Sicherheit abgelehnt. Zum Erzwingen: controller.sh delete $target --purge-workdir --force"
                exit 1
            fi
            rm -rf -- "$real_workdir"
            log INFO "[$name] Arbeitsverzeichnis gelöscht: $real_workdir"
        fi
    elif [[ -n "$workdir" ]]; then
        log INFO "[$name] Arbeitsverzeichnis bleibt erhalten: $workdir (mit --purge-workdir zusätzlich löschen)"
    fi
}

# Benennt eine Session um: Config-Eintrag, laufende tmux-Session (falls
# aktiv) und die Log-/Snapshot-Dateien.
cmd_rename() {
    local target="${1:?Aufruf: controller.sh rename <nr|name> <neuer-name>}"
    local new_name="${2:?Aufruf: controller.sh rename <nr|name> <neuer-name>}"
    local name; name="$(resolve_target "$target")"
    session_defined "$name" || { log ERROR "[$name] nicht in $CONFIG_FILE gefunden"; exit 1; }
    if ! valid_name "$new_name"; then
        log ERROR "[$new_name] ungültiger Session-Name (nur Buchstaben/Ziffern/Leerzeichen/-/_, mind. 1 Buchstabe, max. 64 Zeichen)"
        exit 1
    fi
    if [[ "$new_name" == "$name" ]]; then
        log INFO "[$name] Name unverändert"
        return 0
    fi
    session_defined "$new_name" && { log ERROR "[$new_name] existiert bereits in $CONFIG_FILE"; exit 1; }

    if session_exists "$name"; then
        # Laufenden Log-Pipe erst sauber schliessen (ohne "-o": schliesst
        # bestehenden Pipe statt einen zweiten zu öffnen), sonst würde die
        # laufende "cat"-Instanz stur weiter unter dem ALTEN Dateinamen
        # schreiben (offener Dateideskriptor überlebt auch das "mv" unten,
        # aber ohne Pfad wäre der Inhalt danach nicht mehr auffindbar).
        tmux_ pipe-pane -t "$name" || true
        tmux_ rename-session -t "$name" "$new_name"
    fi
    config_rename_entry "$name" "$new_name"
    log INFO "[$name] umbenannt zu [$new_name] in $CONFIG_FILE"

    [[ -f "$LOG_DIR/$name.log" ]] && mv -- "$LOG_DIR/$name.log" "$LOG_DIR/$new_name.log"
    [[ -f "$LOG_DIR/$name.snapshot.txt" ]] && mv -- "$LOG_DIR/$name.snapshot.txt" "$LOG_DIR/$new_name.snapshot.txt"
    backoff_clear "$name"

    if session_exists "$new_name"; then
        tmux_ pipe-pane -t "$new_name" -o "cat >> $(printf '%q' "$LOG_DIR/$new_name.log")" || true
    fi
}

# Ändert workdir/resume/extra_args einer bestehenden Session gezielt,
# ohne die restliche Zeile in sessions.conf anzufassen. Wirkt erst beim
# nächsten Start dieser Session (analog zu "unarchive": kein impliziter
# Neustart, um eine laufende Session nicht überraschend zu beenden).
cmd_edit() {
    local target="${1:?Aufruf: controller.sh edit <nr|name> [--workdir <pfad>] [--resume <last|continue|id|''>] [--extra-args <flags>]}"
    shift
    local name; name="$(resolve_target "$target")"
    session_defined "$name" || { log ERROR "[$name] nicht in $CONFIG_FILE gefunden"; exit 1; }

    local new_workdir="" new_resume="" new_extra="" set_workdir=0 set_resume=0 set_extra=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --workdir)    new_workdir="${2:?--workdir braucht einen Wert}"; set_workdir=1; shift 2 ;;
            --resume)     new_resume="${2-}"; set_resume=1; shift 2 ;;
            --extra-args) new_extra="${2-}"; set_extra=1; shift 2 ;;
            *) log ERROR "Unbekannte Option: $1 (erlaubt: --workdir, --resume, --extra-args)"; exit 1 ;;
        esac
    done
    if (( ! set_workdir && ! set_resume && ! set_extra )); then
        log ERROR "Nichts zu ändern angegeben (siehe: controller.sh edit <nr|name> --workdir/--resume/--extra-args <wert>)"
        exit 1
    fi
    valid_field workdir "$new_workdir" && valid_field resume "$new_resume" && valid_field extra_args "$new_extra" || exit 1
    config_edit_entry "$name" "$set_workdir" "$new_workdir" "$set_resume" "$new_resume" "$set_extra" "$new_extra"
    log INFO "[$name] Config aktualisiert (wirkt erst beim nächsten Start dieser Session)"
}

# Markiert das Arbeitsverzeichnis einer bestehenden Session ausdrücklich als
# vertrauenswürdig (Ersatz für das manuelle Python-Snippet aus
# docs/TROUBLESHOOTING.md). Anders als der Auto-Trust von "new" gilt das für
# beliebige, vom Nutzer benannte Verzeichnisse - daher nur auf expliziten
# Befehl und unabhängig von CLAUDE_CTRL_AUTO_TRUST. Wirkt auf eine bereits am
# Trust-Dialog hängende Session erst nach deren Neustart.
cmd_trust() {
    local target="${1:?Aufruf: controller.sh trust <nr|name>}"
    local name; name="$(resolve_target "$target")"
    session_defined "$name" || { log ERROR "[$name] nicht in $CONFIG_FILE gefunden"; exit 1; }
    local workdir; workdir="$(config_get_workdir "$name")"
    if [[ -z "$workdir" ]]; then
        log ERROR "[$name] hat kein workdir in $CONFIG_FILE (Standard wäre \$HOME) - bitte erst setzen: controller.sh edit $target --workdir <pfad>"
        exit 1
    fi
    if [[ ! -d "$workdir" ]]; then
        log ERROR "[$name] Arbeitsverzeichnis fehlt: $workdir"
        exit 1
    fi
    if [[ ! -f "$CLAUDE_JSON" ]]; then
        log ERROR "$CLAUDE_JSON nicht gefunden - 'claude' einmal als dieser User starten/einloggen"
        exit 1
    fi
    local real_workdir; real_workdir="$(realpath -- "$workdir")"
    write_trust "$real_workdir" || { log ERROR "[$name] konnte $real_workdir nicht in $CLAUDE_JSON eintragen"; exit 1; }
    log INFO "[$name] $real_workdir als vertrauenswürdig markiert (hasTrustDialogAccepted=true)"
    if session_exists "$name"; then
        log INFO "[$name] läuft bereits - Änderung greift erst nach einem Neustart dieser Session"
    fi
}

cmd_attach() {
    local target="${1:?Aufruf: controller.sh attach <nr|name>}"
    local name; name="$(resolve_target "$target")"
    session_exists "$name" || { log ERROR "[$name] läuft nicht"; exit 1; }
    exec tmux -S "$TMUX_SOCK" attach -t "$name"
}

cmd_supervise() {
    log INFO "Supervisor gestartet (Intervall: ${SUPERVISE_INTERVAL}s)"
    # Trap VOR dem ersten Start setzen, damit auch ein TERM/INT während
    # des (bei vielen Sessions länger dauernden) Starts sauber stoppt.
    trap 'log INFO "Supervisor beendet, stoppe Sessions"; cmd_stop_all; exit 0' TERM INT
    cmd_start_all
    while true; do
        # "sleep X" allein blockiert die Trap-Verarbeitung in Bash bis zu X
        # Sekunden (Signal wird erst NACH dem Ende des Foreground-Kommandos
        # behandelt) — "sleep X & wait $!" reagiert dagegen sofort auf
        # TERM/INT, da wait beim Signal unterbrochen wird. Empirisch
        # bestätigt.
        sleep "$SUPERVISE_INTERVAL" & wait $!
        # sessions.conf pro Tick neu einlesen, sonst arbeitet der Supervisor
        # dauerhaft mit dem Stand vom Start (archive/new/unarchive wirkten nicht).
        SESSIONS_LOADED=0
        each_session start_one
        each_session snapshot_one
    done
}

# Sichert sessions.conf, ~/.claude.json und ~/.claude/ (Session-Transkripte,
# Settings, Trust-Zustand) als tar.gz - für eine schnelle Wiederherstellung
# nach einem Container-Neuaufbau.
cmd_backup() {
    local dest="${1:-$STATE_DIR/backups/claude-backup-$(date +%Y%m%d-%H%M%S).tar.gz}"
    mkdir -p "$(dirname "$dest")"
    local sources=()
    [[ -f "$CONFIG_FILE" ]] && sources+=("$CONFIG_FILE")
    [[ -f "$CLAUDE_JSON" ]] && sources+=("$CLAUDE_JSON")
    [[ -d "$HOME/.claude" ]] && sources+=("$HOME/.claude")
    if (( ${#sources[@]} == 0 )); then
        log ERROR "Nichts zu sichern gefunden (weder $CONFIG_FILE, $CLAUDE_JSON noch $HOME/.claude vorhanden)"
        exit 1
    fi
    log INFO "Sichere: ${sources[*]}"
    tar -czf "$dest" "${sources[@]}"
    log INFO "Backup geschrieben: $dest ($(du -h "$dest" 2>/dev/null | cut -f1))"
}

# Gegenstück zu "backup": stellt sessions.conf, ~/.claude.json und
# ~/.claude/ aus einer zuvor erstellten tar.gz wieder her. Ueberschreibt
# den aktuellen Stand - analog zum --force-Muster von "delete
# --purge-workdir" bewusst nicht interaktiv, sondern per explizitem Flag,
# damit es scriptbar bleibt und zum Rest des Tools passt.
cmd_restore() {
    local archive="${1:?Aufruf: controller.sh restore <backup-datei.tar.gz> --force}"
    local force="${2:-}"
    [[ -f "$archive" ]] || { log ERROR "Backup-Datei nicht gefunden: $archive"; exit 1; }
    if [[ "$force" != "--force" ]]; then
        log ERROR "Restore überschreibt $CONFIG_FILE, $CLAUDE_JSON und $HOME/.claude - zur Sicherheit ist --force nötig: controller.sh restore $archive --force"
        log ERROR "Laufende Sessions vorher stoppen (controller.sh stop), sonst evtl. inkonsistenter Zustand."
        exit 1
    fi
    tar -xzf "$archive" -C /
    log INFO "Restore aus $archive abgeschlossen."
}

usage() {
    cat <<EOF
Aufruf: $0 <befehl> [argumente]

Sessions verwalten:
  start                  Alle aktiven Sessions starten (idempotent, überspringt archivierte)
  stop                   Alle Sessions stoppen
  restart                Stop + Start
  status [--json]        Status aller Sessions anzeigen (--json: maschinenlesbar, z.B. für Monitoring)
  list                   Nummerierte Übersicht aller Sessions (für archive/unarchive/attach)
  attach <nr|name>       An eine laufende Session anhängen (Ctrl-b d zum Lösen)
  supervise              Sessions starten und dauerhaft überwachen (für systemd)

Projekte verwalten:
  new <name> [workdir] [resume] [extra_args]
                         Neues Projekt anlegen: Verzeichnis erstellen (Default:
                         $PROJECTS_BASE_DIR/<name>), in sessions.conf eintragen, starten
  archive <nr|name>      Session stoppen und archivieren (kein Autostart mehr)
  unarchive <nr|name>    Archivierte Session wieder aktivieren (Start separat nötig)
  rename <nr|name> <neuer-name>
                         Session umbenennen (Config, laufende tmux-Session, Log-Dateien)
  edit <nr|name> [--workdir <pfad>] [--resume <wert>] [--extra-args <flags>]
                         Workdir/Resume/Extra-Args gezielt ändern, wirkt erst beim
                         nächsten Start dieser Session
  trust <nr|name>        Workdir der Session in ~/.claude.json als vertrauenswürdig markieren
                         (für bestehende Verzeichnisse; "new" macht das für neue selbst)
  delete <nr|name> [--purge-workdir [--force]]
                         Session stoppen und Eintrag komplett aus sessions.conf
                         entfernen (nicht nur archivieren). Arbeitsverzeichnis
                         bleibt standardmäßig erhalten, --purge-workdir löscht
                         es zusätzlich unwiderruflich. Liegt das Workdir
                         außerhalb von PROJECTS_BASE_DIR, ist zusätzlich
                         --force nötig (Schutz vor Tippfehlern); "/", $HOME,
                         das Projektverzeichnis und alles darüber werden
                         immer verweigert.

Backup:
  backup [ziel.tar.gz]   Sichert $CONFIG_FILE, $CLAUDE_JSON und ~/.claude/
                         (Default-Ziel: $STATE_DIR/backups/claude-backup-<datum>.tar.gz)
  restore <datei.tar.gz> --force
                         Stellt ein Backup wieder her (überschreibt aktuellen Stand)

Config: $CONFIG_FILE
State:  $STATE_DIR
EOF
}

main() {
    local command="${1:-}"
    shift || true
    case "$command" in
        start)      cmd_start_all ;;
        stop)       cmd_stop_all ;;
        restart)    cmd_restart_all ;;
        status)
            if [[ "${1:-}" == "--json" ]]; then
                cmd_status_json
            else
                cmd_status_all
            fi
            ;;
        list)       cmd_list ;;
        attach)     cmd_attach "${1:-}" ;;
        supervise)  cmd_supervise ;;
        new)        cmd_new "$@" ;;
        archive)    cmd_archive "${1:-}" ;;
        unarchive)  cmd_unarchive "${1:-}" ;;
        rename)     cmd_rename "${1:-}" "${2:-}" ;;
        edit)       cmd_edit "$@" ;;
        trust)      cmd_trust "${1:-}" ;;
        delete)     cmd_delete "$@" ;;
        backup)     cmd_backup "${1:-}" ;;
        restore)    cmd_restore "${1:-}" "${2:-}" ;;
        *)          usage; exit 1 ;;
    esac
}

main "$@"

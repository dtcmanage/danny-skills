#!/usr/bin/env bash
# Gate runner for router workers (AI-179).
#   run-gate.sh <log-path> -- <command...>
# Runs the command with stdout and stderr to <log-path>, then writes
# <log-path>.exit.json atomically: {"exit_code":N,"started_utc":...,"finished_utc":...,
# "argv":[...],"runner":"run-gate.sh/1"}.
# SIGINT is deliberately not trapped: when the gate dies from a signal, bash exits
# from the same signal and no exit file is written. A missing marker means FAILED.
set -u

usage() { printf 'usage: run-gate.sh <log-path> -- <command...>\n' >&2; exit 2; }
[ "$#" -ge 3 ] || usage
log=$1
shift
[ "$1" = "--" ] || usage
shift
[ -n "$log" ] || usage

exit_file="$log.exit.json"
mkdir -p -- "$(dirname -- "$log")" || exit 2
# A stale marker from an earlier run must never vouch for this one.
rm -f -- "$exit_file" || exit 2

utc_now() {
    local stamp
    stamp=$(date -u +%Y-%m-%dT%H:%M:%S.%NZ 2>/dev/null)
    case "$stamp" in
        *N*|'') date -u +%Y-%m-%dT%H:%M:%SZ ;;
        *) printf '%s\n' "${stamp:0:23}Z" ;;
    esac
}

json_string() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    s=$(printf '%s' "$s" | LC_ALL=C tr -d '\000-\010\013\014\016-\037')
    printf '"%s"' "$s"
}

started=$(utc_now)
"$@" >"$log" 2>&1
code=$?
finished=$(utc_now)

argv=""
for arg in "$@"; do
    [ -n "$argv" ] && argv="$argv,"
    argv="$argv$(json_string "$arg")"
done

tmp="$exit_file.tmp.$$"
printf '{"exit_code":%d,"started_utc":"%s","finished_utc":"%s","argv":[%s],"runner":"run-gate.sh/1"}\n' \
    "$code" "$started" "$finished" "$argv" >"$tmp" && mv -f -- "$tmp" "$exit_file"
exit "$code"

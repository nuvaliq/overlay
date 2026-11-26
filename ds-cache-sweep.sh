#!/bin/bash
# Removal of document cache folders orphaned by a docservice restart.
#
# Document Server 9.4 CE keeps its document records (task results, changes) only in the memory of the
# docservice process: the memory connector has no persistence across restarts. Its built-in expiry takes the
# candidates from those records, so the folders App_Data/cache/files/data/<key> written by a previous
# docservice run are never removed, and the cache volume outlives the container. This script removes them on
# a live slot:
#
#   ds-cache-sweep.sh --once   one pass. Exit code: 0 — the pass was made or refused for a normal reason (the
#                              line "sweep refused: <reason>"), 1 — an error, 2 — invalid invocation.
#   ds-cache-sweep.sh --loop   the supervisord program: the first pass once docservice has run the first delay,
#                              then a pass every interval. Exits on SIGTERM, also while waiting.
#
# Removed is a top-level folder data/<name> in which no entry changed after a cutoff fixed at the start of the
# pass: 30 minutes ago, and at least 2 minutes before both the docservice and the container start. Folders of
# the current docservice run are left to the built-in expiry. A pass is refused while docservice has run less
# than 20 minutes (links to cache files signed by the previous run live storage.fs.urlExpires = 15 minutes)
# and when docservice was restarted inside the running container (its start is later than the container start
# by more than 300 s): the platform may then still open the old keys on this slot. cache/files/forgotten, where
# DS puts the results it failed to save, is outside data and never touched.
#
# The cache directory must belong to exactly one Document Server instance: the cutoff is based on the start of
# this docservice, so folders that a second instance writes into the same directory would look old to this
# one while their documents are live. If the cache is shared between instances, set VO_DS_CACHE_SWEEP=0 (the
# immediate stop is supervisorctl stop ds-cache-sweeper).
#
# Settings come from the file /etc/onlyoffice/documentserver/ds-cache-sweep.env, not from the environment:
# the container environment does not reliably reach the programs of supervisord. The file is optional;
# lines KEY=VALUE, blanks and # comments; other keys are ignored, values are taken as they are, without quotes:
#   VO_DS_CACHE_SWEEP=0|1                  the switch, default 1; 0 — no passes at all
#   VO_DS_CACHE_SWEEP_FIRST_DELAY=<s>      docservice uptime before a pass of the loop, default 1800, at least 1200
#   VO_DS_CACHE_SWEEP_INTERVAL=<s>         the wait after a pass, default 86400, at least 21600
# An invalid or out-of-bounds number gives the line "sweep error: …" and the default is used. The switch fails
# closed: a value other than exactly 0 or 1, or a settings file that exists but cannot be read, gives the line
# "sweep error: …" and the sweeper is off. Every pass, refusal and error line ends with the effective values
# and the uptimes it was based on.
#
# Process start times come only from ps -o etimes= (seconds since the process start).
# For the checks, DS_CACHE_SWEEP_DIR replaces the cache directory (all its checks apply to it too) and
# DS_CACHE_SWEEP_SETTINGS the settings file; the loop waits with the sleep command.
set -u -f  # -f: no globbing of folder names

CACHE_DIR=${DS_CACHE_SWEEP_DIR:-/var/lib/onlyoffice/documentserver/App_Data/cache/files/data}
SETTINGS_FILE=${DS_CACHE_SWEEP_SETTINGS:-/etc/onlyoffice/documentserver/ds-cache-sweep.env}
DOCSERVICE_PATTERN='^/var/www/onlyoffice/documentserver/server/DocService/docservice'

DEFAULT_FIRST_DELAY=1800
MIN_FIRST_DELAY=1200
DEFAULT_INTERVAL=86400
MIN_INTERVAL=21600
# No pass, --once included, while docservice has run less than this: signed links of the previous run expire.
MIN_UPTIME=1200
# Docservice starting later than the container by more than this was restarted inside it.
MAX_START_GAP=300
# The cutoff is at least this long ago and this much before the docservice and container start.
MIN_AGE=1800
START_MARGIN=120
# The wait of the loop while docservice is not running.
RETRY_WAIT=60

log() {
  printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"
}

# The effective settings and the uptimes the line is based on; "-" — not known.
context() {
  printf 'first_delay=%s interval=%s enabled=%s ds_etimes=%s pid1_etimes=%s' \
    "$first_delay" "$interval" "$enabled" "$ds_etimes" "$pid1_etimes"
}

refuse() {
  log "sweep refused: $1 $(context)"
}

error() {
  log "sweep error: $1 $(context)"
}

num() {
  case "$1" in ''|*[!0-9]*) return 1;; esac
}

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  printf '%s' "${s%"${s##*[![:space:]]}"}"
}

# Takes a number of seconds of up to 9 digits (larger is no sensible wait and could overflow the
# arithmetic) and not below the bound, otherwise logs it and keeps the default.
#   $1 — variable, $2 — key, $3 — value from the file, $4 — lower bound
take_seconds() {
  if num "$3" && [ "${#3}" -le 9 ] && [ $((10#$3)) -ge "$4" ]; then
    printf -v "$1" '%s' $((10#$3))
  else
    error "$2='$3' is not a number of seconds >= $4, using ${!1}"
  fi
}

# Reads the settings file into enabled, first_delay and interval; problems are logged, defaults kept.
read_settings() {
  enabled=1 first_delay=$DEFAULT_FIRST_DELAY interval=$DEFAULT_INTERVAL
  [ -e "$SETTINGS_FILE" ] || return 0
  # unset until the key is met: a key with an empty value is an invalid value, not an absent one
  local line key value raw_enabled raw_first raw_interval
  if [ ! -r "$SETTINGS_FILE" ]; then
    # the file may hold the switch off: fail closed
    enabled=0
    error "cannot read $SETTINGS_FILE, the sweeper is off"
    return 0
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(trim "$line")
    case "$line" in ''|'#'*) continue;; esac
    [[ "$line" == *=* ]] || continue
    key=$(trim "${line%%=*}")
    value=$(trim "${line#*=}")
    case "$key" in
      VO_DS_CACHE_SWEEP) raw_enabled=$value;;
      VO_DS_CACHE_SWEEP_FIRST_DELAY) raw_first=$value;;
      VO_DS_CACHE_SWEEP_INTERVAL) raw_interval=$value;;
    esac
  done < "$SETTINGS_FILE"

  if [ -n "${raw_enabled+set}" ]; then
    case "$raw_enabled" in
      0|1) enabled=$raw_enabled;;
      *) enabled=0; error "VO_DS_CACHE_SWEEP='$raw_enabled' is not 0 or 1, the sweeper is off";;
    esac
  fi
  [ -z "${raw_first+set}" ] || take_seconds first_delay VO_DS_CACHE_SWEEP_FIRST_DELAY "$raw_first" "$MIN_FIRST_DELAY"
  [ -z "${raw_interval+set}" ] || take_seconds interval VO_DS_CACHE_SWEEP_INTERVAL "$raw_interval" "$MIN_INTERVAL"
}

# Reads the processes: ds_count (docservice processes), ds_etimes (its uptime when it is exactly one),
# pid1_etimes (the container uptime) and proc_error (the reason when the output could not be read).
read_processes() {
  ds_count=0 ds_etimes=- pid1_etimes=- proc_error=
  local pids rc pid e
  pids=$(pgrep -f "$DOCSERVICE_PATTERN")
  rc=$?
  if [ "$rc" -eq 0 ]; then
    for pid in $pids; do
      num "$pid" || { proc_error="unexpected pgrep output"; return; }
      ds_count=$((ds_count + 1))
    done
  elif [ "$rc" -ne 1 ]; then
    proc_error="pgrep failed (exit code $rc)"
    return
  fi
  e=$(ps -o etimes= -p 1)
  e=$(trim "$e")
  num "$e" || { proc_error="cannot read the container uptime"; return; }
  pid1_etimes=$e
  if [ "$ds_count" -eq 1 ]; then
    e=$(ps -o etimes= -p "$pids")
    e=$(trim "$e")
    num "$e" || { proc_error="cannot read the docservice uptime"; return; }
    ds_etimes=$e
  fi
}

# A folder is old when find reports no entry in it newer than the reference file. A failed find counts as
# "changed": nothing is removed that could not be checked. mtime only: the image entrypoint runs chown -R
# and chmod -R over /var/lib/onlyoffice at every start, so ctime says nothing about the documents.
old() {
  local f
  f=$(find "./$1" -newer "$REF" -print -quit 2>/dev/null) && [ -z "$f" ]
}

# The size of the whole cache directory in KiB, empty when du gave no number.
size_kib() {
  local s
  s=$(du -sk . 2>/dev/null | cut -f1)
  num "$s" && printf '%s' "$s"
}

# One pass. Returns 0 when the pass was made or refused for a normal reason, 1 on an error.
sweep_once() {
  local now gap cut mounts names id total=0 orphans=0 fresh=0 odd=0 deleted=0 before after freed stop=
  # now is read before ps: a pause between them can only make a start look earlier, never later
  now=$(date +%s)
  read_processes
  [ "$enabled" = 1 ] || { refuse "disabled"; return 0; }
  [ -z "$proc_error" ] || { error "$proc_error"; return 1; }
  [ "$ds_count" -gt 0 ] || { refuse "docservice not found"; return 0; }
  [ "$ds_count" -eq 1 ] || { refuse "docservice is not exactly one process ($ds_count)"; return 0; }
  gap=$((pid1_etimes - ds_etimes))
  [ "$gap" -le "$MAX_START_GAP" ] \
    || { refuse "docservice restarted inside the container ($gap s after its start)"; return 0; }
  [ "$ds_etimes" -ge "$MIN_UPTIME" ] || { refuse "docservice has run less than $MIN_UPTIME s"; return 0; }

  [ -d "$CACHE_DIR" ] || { refuse "no cache directory $CACHE_DIR"; return 0; }
  # work from inside the checked directory: if a path component is swapped for a symlink later, relative
  # names stay inside
  cd "$CACHE_DIR" || { error "cannot enter $CACHE_DIR"; return 1; }
  [ "$(pwd -P)" = "$CACHE_DIR" ] || { refuse "$CACHE_DIR is not a plain path (symlink?)"; return 0; }
  # the lock is held on the directory itself until the pass ends; the fd closes with the pass process
  exec 9< . && flock -n 9 || { refuse "another sweep is running"; return 0; }
  # nothing may be mounted at or under the cache directory: rm --one-file-system does not stop at a
  # same-device bind mount
  mounts=$(awk -v b="$CACHE_DIR" '$5 == b || index($5, b "/") == 1 {c++} END {print c + 0}' /proc/self/mountinfo) \
    || { error "cannot read /proc/self/mountinfo"; return 1; }
  [ "$mounts" = 0 ] || { refuse "a mount point at or under $CACHE_DIR"; return 0; }

  # the cutoff is fixed once: a long pass must not move it forward
  cut=$((now - MIN_AGE))
  [ $((now - ds_etimes - START_MARGIN)) -ge "$cut" ] || cut=$((now - ds_etimes - START_MARGIN))
  [ $((now - pid1_etimes - START_MARGIN)) -ge "$cut" ] || cut=$((now - pid1_etimes - START_MARGIN))
  REF=
  trap 'rm -f "$REF"' EXIT
  trap 'exit 1' TERM INT
  REF=$(mktemp) || { error "cannot create the reference file"; return 1; }
  touch -d "@$cut" "$REF" || { error "cannot set the time of the reference file"; return 1; }

  before=$(size_kib)
  mapfile -d '' -t names < <(find . -mindepth 1 -maxdepth 1 -printf '%f\0')
  wait $! || { error "cannot list $CACHE_DIR completely, nothing removed"; return 1; }
  for id in "${names[@]}"; do
    total=$((total + 1))
    case "$id" in *[!A-Za-z0-9._=-]*|.|..) odd=$((odd + 1)); continue;; esac
    if [ -L "./$id" ] || [ ! -d "./$id" ]; then odd=$((odd + 1)); continue; fi
    old "$id" || { fresh=$((fresh + 1)); continue; }
    # the folder may have been written since the first check: check again right before rm
    old "$id" || { fresh=$((fresh + 1)); continue; }
    orphans=$((orphans + 1))
    rm -rf --one-file-system -- "./$id" || { stop="rm failed on $id"; break; }
    deleted=$((deleted + 1))
  done
  after=$(size_kib)
  freed=unknown
  if [ -n "$before" ] && [ -n "$after" ]; then
    freed=$(( (before > after ? before - after : 0) / 1024 ))
  fi
  log "sweep mode=run folders=$total orphans=$orphans skipped_recent=$fresh odd=$odd deleted=$deleted" \
    "freed_mib=$freed cutoff=$(date -u -d "@$cut" +%FT%TZ) $(context)"
  [ -z "$stop" ] || { error "$stop, pass stopped"; return 1; }
  return 0
}

# The loop runs its waits and passes as background jobs and waits for them, so that SIGTERM is handled
# at once. The handler passes it on and does not wait: a pass ends after its current command (rm of one
# folder, find or du) and removes its reference file itself.
on_term() {
  local jobs_left
  jobs_left=$(jobs -p)
  # shellcheck disable=SC2086 # one pid per word
  [ -z "$jobs_left" ] || kill -TERM $jobs_left 2>/dev/null
  exit 0
}

run_job() {
  "$@" &
  wait $!
}

run_loop() {
  trap on_term TERM INT
  if [ "$enabled" != 1 ]; then
    read_processes
    refuse "disabled"
    while :; do run_job sleep infinity; done
  fi
  while :; do
    # wait until docservice has run the first delay; read again after every wait, since it may have
    # restarted meanwhile
    while :; do
      read_processes
      if [ -z "$proc_error" ] && [ "$ds_count" -eq 0 ]; then
        run_job sleep "$RETRY_WAIT"
      elif [ -z "$proc_error" ] && [ "$ds_count" -eq 1 ] && [ "$ds_etimes" -lt "$first_delay" ]; then
        run_job sleep $((first_delay - ds_etimes))
      else
        break
      fi
    done
    # in its own process: the directory, the lock and the traps of a pass end with it
    run_job sweep_once
    run_job sleep "$interval"
  done
}

case "${1:-} $#" in
  '--once 1'|'--loop 1') ;;
  *) echo "usage: $0 --once | --loop" >&2; exit 2;;
esac

# a live slot keeps priority
renice -n 19 -p $$ >/dev/null 2>&1
ionice -c 3 -p $$ >/dev/null 2>&1

# not known until the processes are read
ds_etimes=- pid1_etimes=-
read_settings
if [ "$1" = --once ]; then
  sweep_once
  exit $?
fi
run_loop

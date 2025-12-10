#!/usr/bin/env bash
set -euo pipefail

# oc-freeze.sh — Snapshot, down (scale to 0), up (restore), list, diff
# OpenShift Deployments & DeploymentConfigs
# Prérequis: oc, jq

FILE="deployments-state-$(date +%Y%m%d-%H%M%S).json"
EXCLUDE_REGEX='^(kube-.*|openshift.*|default)$'
VERBOSE=0
DRY_RUN=0
INCLUDE_NEW=0
CONCURRENT=0
COLOR_AUTO=1   # 1 = auto si TTY; 0 = jamais (via --no-color)
CMD=""

# Détection DB par NOM (insensible à la casse) — évite 'debug', 'dbx', etc.
DB_NAME_REGEX='postgresql|(^|[-_])db($|[-_])'

# Wait settings (env override possible)
WAIT_TIMEOUT_SECONDS="${WAIT_TIMEOUT_SECONDS:-600}"   # 10 min
WAIT_INTERVAL_SECONDS="${WAIT_INTERVAL_SECONDS:-5}"

log() { echo "[$(date +%H:%M:%S)] $*" >&2; }
die() { echo "Error: $*" >&2; exit 1; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"; }

print_usage() {
  cat <<'EOF'
Usage:
  oc-freeze.sh snapshot [--file F] [--exclude-regex REGEX] [--dry-run] [--verbose]
  oc-freeze.sh down     --file F [--dry-run] [--verbose] [--db-name-regex REGEX] [--concurrent] [--no-color]
  oc-freeze.sh up       --file F [--dry-run] [--verbose] [--db-name-regex REGEX] [--concurrent] [--no-color]
  oc-freeze.sh list     --file F [--db-name-regex REGEX]
  oc-freeze.sh diff     --file F [--include-new] [--exclude-regex REGEX] [--db-name-regex REGEX]

Options:
  --file F              JSON status file (default: deployments-state-YYYYmmdd-HHMMSS.json for snapshot)
  --exclude-regex R     Regex of namespaces to exclude (default: ^(kube-.*|openshift.*|default)$)
  --db-name-regex R     (down/up/list/diff) Regex (case-insensitive) identifying “DBs” by NAME
                        (default: postgresql|(^|[-_])db($|[-_]))
  --dry-run             Displays what would be done, does not write or modify anything (snapshot/down/up)
  --verbose             Detailed output
  --concurrent          Down: shuts down in groups (apps then DB) “at the same time”
                        Up:   starts in groups (DB then apps) “at the same time”
  --include-new         (diff) Also displays active resources (replicas>0) not included in the snapshot
  --no-color            Disables progress colorization (useful in CI/logs without TTY)


Description:
- “snapshot” collects Deployments & DeploymentConfigs (replicas > 0) excluding certain namespaces.
  - “down”: first shuts down applications (non-DB), waits 0, then shuts down DBs.
            Displays a compact table: NAMESPACE \t NAME \t STATUS (color if TTY).
- “up”: first starts DBs (waits for availability), then applications.
            Displays a compact table: NAMESPACE \t NAME \t STATUS (color if TTY).
- “list”: displays the contents of the snapshot with ROLE (DB/APP).
- “diff”: compares the snapshot to the cluster (OK / MISMATCH / MISSING / NEW) with ROLE.

Examples:
  # 1) View the current state (dry-run) without writing:
  oc-freeze.sh snapshot --exclude-regex '^(kube-.*|openshift.*|default)$' --dry-run

  # 2) Save the current state:
  oc-freeze.sh snapshot --file state.json

  # 3) Shut down everything, apps -> DB, in parallel by group:
  oc-freeze.sh down --file state.json --concurrent

  # 4) Start everything, DB -> apps, with custom DB pattern:
  oc-freeze.sh up --file state.json --db-name-regex 'postgresql|(^|[-_])db($|[-_])'

  # 5) List the snapshot with role:
  oc-freeze.sh list --file state.json

  # 6) Full diff and view active resources not present in the snapshot:
  oc-freeze.sh diff --file state.json --include-new

  # 7) Disable colors (useful in CI):
  oc-freeze.sh up --file state.json --no-color

EOF
}

# ----- Parse args
[[ $# -lt 1 ]] && { print_usage; exit 1; }
CMD="$1"; shift || true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --file)             FILE="$2"; shift 2 ;;
    --exclude-regex)    EXCLUDE_REGEX="$2"; shift 2 ;;
    --db-name-regex)    DB_NAME_REGEX="$2"; shift 2 ;;
    --verbose)          VERBOSE=1; shift ;;
    --dry-run)          DRY_RUN=1; shift ;;
    --include-new)      INCLUDE_NEW=1; shift ;;
    --concurrent)       CONCURRENT=1; shift ;;
    --no-color)         COLOR_AUTO=0; shift ;;
    -h|--help)          print_usage; exit 0 ;;
    *)                  die "Unknown argument: $1" ;;
  esac
done

# ----- Checks
need_cmd oc
need_cmd jq
oc whoami >/dev/null 2>&1 || die "Not connected: ‘oc whoami’ failed. Use ‘oc login’."
[[ $DRY_RUN -eq 1 ]] && log "Dry-run enabled: no changes will be made."

# ----- Helpers (tmp, scale)
TMPFILES=()
_mktemp() { local f; f="$(mktemp)"; TMPFILES+=("$f"); echo "$f"; }
cleanup() { ((${#TMPFILES[@]})) && rm -f "${TMPFILES[@]}" 2>/dev/null || true; }
trap cleanup EXIT

scale_to() {
  local kind="$1" ns="$2" name="$3" replicas="$4"
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "DRY-RUN: oc -n $ns scale $( [[ $kind == Deployment ]] && echo deploy || echo dc ) $name --replicas=$replicas"
    return 0
  fi
  [[ $VERBOSE -eq 1 ]] && log "Scaling $kind $ns/$name -> replicas=$replicas"
  if [[ "$kind" == "Deployment" ]]; then
    oc -n "$ns" scale deploy "$name" --replicas="$replicas" >/dev/null
  else
    oc -n "$ns" scale dc "$name" --replicas="$replicas" >/dev/null
  fi
}

role_for() {
  local name="$1"
  if echo "$name" | grep -Eqi -- "$DB_NAME_REGEX"; then
    echo "DB"
  else
    echo "APP"
  fi
}

# ----- Couleurs (première solution : auto + --no-color)
_use_color() {
  [[ "$COLOR_AUTO" -eq 1 && -t 2 ]] || return 1
  command -v tput >/dev/null 2>&1 || return 1
  return 0
}
c_green() { _use_color && printf "\033[32m%s\033[0m" "$1" || printf "%s" "$1"; }
c_yellow(){ _use_color && printf "\033[33m%s\033[0m" "$1" || printf "%s" "$1"; }
c_red()   { _use_color && printf "\033[31m%s\033[0m" "$1" || printf "%s" "$1"; }

_color_status() {
  # Mappe un statut en couleur (texte en entrée; texte coloré en sortie si TTY)
  case "$1" in
    DONE|READY)     c_green "$1" ;;
    WAITING|STARTING) c_yellow "$1" ;;
    MISSING|NEW|MISMATCH) c_red "$1" ;;
    *) echo "$1" ;;
  esac
}

# ----- Query & state helpers
get_json() {
  local kind="$1" ns="$2" name="$3"
  if [[ "$kind" == "Deployment" ]]; then
    oc -n "$ns" get deploy "$name" -o json 2>/dev/null || return 1
  else
    oc -n "$ns" get dc "$name" -o json 2>/dev/null || return 1
  fi
}

curr_counters() {
  # echo SPEC AVAILABLE READY REPLICAS
  jq -r '[.spec.replicas // 0, .status.availableReplicas // 0, .status.readyReplicas // 0, .status.replicas // 0] | @tsv'
}

is_scaled_down() {
  local kind="$1" ns="$2" name="$3"
  local j; j="$(get_json "$kind" "$ns" "$name")" || return 1
  local s a r rr
  read -r s a rr r < <(echo "$j" | curr_counters)
  [[ "$r" -eq 0 && "$a" -eq 0 && "$rr" -eq 0 ]]
}

is_scaled_up() {
  local kind="$1" ns="$2" name="$3" desired="$4"
  local j; j="$(get_json "$kind" "$ns" "$name")" || return 1
  local s a
  read -r s a _ _ < <(echo "$j" | curr_counters)
  if [[ "$desired" -eq 0 ]]; then
    [[ "$s" -eq 0 && "$a" -eq 0 ]]
  else
    [[ "$s" -eq "$desired" && "$a" -ge 1 ]]
  fi
}

# ----- Progress table (compact, sans alignement)
_can_redraw() { command -v tput >/dev/null 2>&1 && [[ -t 2 ]]; }

_render_progress_table() {
  # Table compacte: NAMESPACE \t NAME \t STATUS (STATUS coloré via c_* si TTY)
  local mode="$1" file="$2"
  local ts; ts="$(date +%H:%M:%S)"

  if [[ "$mode" == "down" ]]; then
    {
      echo "[$ts] Wait DOWN"
      echo -e "NAMESPACE\tNAME\tSTATUS"
      while IFS=$'\t' read -r kind ns name; do
        [[ -z "$kind" ]] && continue
        local status j spec avail ready replicas
        if j="$(get_json "$kind" "$ns" "$name")"; then
          read -r spec avail ready replicas < <(echo "$j" | curr_counters)
          if [[ "$replicas" -eq 0 && "$avail" -eq 0 && "$ready" -eq 0 ]]; then
            status="DONE"
          else
            status="WAITING"
          fi
        else
          status="MISSING"
        fi
        printf "%s\t%s\t%s\n" "$ns" "$name" "$(_color_status "$status")"
      done < "$file"
    } >&2
  else
    {
      echo "[$ts] Wait UP"
      echo -e "NAMESPACE\tNAME\tSTATUS"
      while IFS=$'\t' read -r kind ns name desired; do
        [[ -z "$kind" ]] && continue
        local status j spec avail ready
        if j="$(get_json "$kind" "$ns" "$name")"; then
          read -r spec avail ready _ < <(echo "$j" | curr_counters)
          if [[ "$desired" -eq 0 ]]; then
            if [[ "$spec" -eq 0 && "$avail" -eq 0 ]]; then
              status="DONE"
            else
              status="WAITING"
            fi
          else
            if [[ "$spec" -eq "$desired" && "$avail" -ge 1 ]]; then
              status="READY"
            else
              status="STARTING"
            fi
          fi
        else
          status="MISSING"
        fi
        printf "%s\t%s\t%s\n" "$ns" "$name" "$(_color_status "$status")"
      done < "$file"
    } >&2
  fi
}

_progress_wait_group() {
  local mode="$1" file="$2"
  [[ $DRY_RUN -eq 1 ]] && return 0

  local start lines=0 can_redraw=0
  start="$(date +%s)"
  _can_redraw && can_redraw=1

  while :; do
    if [[ $can_redraw -eq 1 && $lines -gt 0 ]]; then
      for ((i=0; i<lines; i++)); do tput cuu1 2>/dev/null || true; tput el 2>/dev/null || true; done
    fi

    local rows_count
    rows_count=$(wc -l < "$file")
    _render_progress_table "$mode" "$file"
    # 2 entêtes (timestamp + header) + nb lignes objets
    lines=$((2 + rows_count))

    local done=1
    if [[ "$mode" == "down" ]]; then
      while IFS=$'\t' read -r kind ns name; do
        [[ -z "$kind" ]] && continue
        if ! is_scaled_down "$kind" "$ns" "$name"; then done=0; break; fi
      done < "$file"
    else
      while IFS=$'\t' read -r kind ns name desired; do
        [[ -z "$kind" ]] && continue
        if ! is_scaled_up "$kind" "$ns" "$name" "$desired"; then done=0; break; fi
      done < "$file"
    fi

    [[ $done -eq 1 ]] && break

    local now; now="$(date +%s)"
    if (( now - start >= WAIT_TIMEOUT_SECONDS )); then
      echo "[WARN] Timeout reached (${WAIT_TIMEOUT_SECONDS}s) while waiting for ${mode^^}." >&2
      break
    fi
    sleep "$WAIT_INTERVAL_SECONDS"
  done
}

# ----- Batch helpers (concurrent mode)
scale_batch_from_tsv() {
  local file="$1"
  while IFS=$'\t' read -r kind ns name replicas; do
    [[ -z "$kind" || -z "$ns" || -z "$name" || -z "$replicas" ]] && continue
    scale_to "$kind" "$ns" "$name" "$replicas"
  done < "$file"
}

# ----- Commands
snapshot() {
  local out="$1" regex="$2"
  log "Retrieving Deployments & DeploymentConfigs (replicas > 0), excluding: $regex …"
  local tmp dep_json dc_json
  tmp="$(_mktemp)"; dep_json="$(_mktemp)"; dc_json="$(_mktemp)"

  oc get deploy -A -o json \
    | jq --arg re "$regex" '
        .items
        | map(select(.metadata.namespace | test($re) | not))
        | map({
            kind: "Deployment",
            namespace: .metadata.namespace,
            name: .metadata.name,
            replicas: (.spec.replicas // 1),
            availableReplicas: (.status.availableReplicas // 0)
          })
        | map(select(.replicas > 0))
      ' > "$dep_json"

  if oc get dc -A -o json >/dev/null 2>&1; then
    oc get dc -A -o json 2>/dev/null \
      | jq --arg re "$regex" '
          .items
          | map(select(.metadata.namespace | test($re) | not))
          | map({
              kind: "DeploymentConfig",
              namespace: .metadata.namespace,
              name: .metadata.name,
              replicas: (.spec.replicas // 1),
              availableReplicas: (.status.availableReplicas // 0)
            })
          | map(select(.replicas > 0))
        ' > "$dc_json"
  else
    echo '[]' > "$dc_json"
  fi

  jq -s 'add | sort_by(.namespace, .kind, .name)' "$dep_json" "$dc_json" > "$tmp"

  # TSV brut (readable, pas d’alignement ici)
  jq -r '["KIND","NAMESPACE","NAME","REPLICAS","AVAILABLE"],
         (.[] | [.kind,.namespace,.name, (.replicas|tostring), (.availableReplicas|tostring)]) | @tsv' "$tmp"

  if [[ $DRY_RUN -eq 1 ]]; then
    log "Dry-run: status was NOT saved to a file."
  else
    mkdir -p "$(dirname "$out")"
    mv "$tmp" "$out"
    log "State saved to: $out"
  fi
}

down_all() {
  local state="$1"; [[ -f "$state" ]] || die "File not found: $state"

  local apps_tsv dbs_tsv apps_scale_tsv dbs_scale_tsv
  apps_tsv="$(_mktemp)"; dbs_tsv="$(_mktemp)"
  apps_scale_tsv="$(_mktemp)"; dbs_scale_tsv="$(_mktemp)"

  jq -r --arg re "$DB_NAME_REGEX" '.[] | select(.name | test($re; "i") | not) | [.kind,.namespace,.name] | @tsv' "$state" > "$apps_tsv"
  jq -r --arg re "$DB_NAME_REGEX" '.[] | select(.name | test($re; "i"))       | [.kind,.namespace,.name] | @tsv' "$state" > "$dbs_tsv"

  awk -F'\t' 'NF{printf "%s\t%s\t%s\t0\n",$1,$2,$3}' "$apps_tsv" > "$apps_scale_tsv"
  awk -F'\t' 'NF{printf "%s\t%s\t%s\t0\n",$1,$2,$3}' "$dbs_tsv"  > "$dbs_scale_tsv"

  if [[ $CONCURRENT -eq 1 ]]; then
    scale_batch_from_tsv "$apps_scale_tsv"
    _progress_wait_group "down" "$apps_tsv"

    scale_batch_from_tsv "$dbs_scale_tsv"
    _progress_wait_group "down" "$dbs_tsv"
  else
    while IFS=$'\t' read -r kind ns name; do
      scale_to "$kind" "$ns" "$name" 0
      if [[ $DRY_RUN -eq 0 ]]; then
        local one="$(_mktemp)"; printf "%s\t%s\t%s\n" "$kind" "$ns" "$name" > "$one"
        _progress_wait_group "down" "$one"
      fi
    done < "$apps_tsv"

    while IFS=$'\t' read -r kind ns name; do
      scale_to "$kind" "$ns" "$name" 0
      if [[ $DRY_RUN -eq 0 ]]; then
        local one="$(_mktemp)"; printf "%s\t%s\t%s\n" "$kind" "$ns" "$name" > "$one"
        _progress_wait_group "down" "$one"
      fi
    done < "$dbs_tsv"
  fi

  [[ $DRY_RUN -eq 1 ]] && log "Dry-run: no resources modified." || log "Shutdown complete (apps -> DB)."
}

up_all() {
  local state="$1"; [[ -f "$state" ]] || die "File not found: $state"

  local dbs_desired_tsv apps_desired_tsv
  dbs_desired_tsv="$(_mktemp)"; apps_desired_tsv="$(_mktemp)"

  jq -r --arg re "$DB_NAME_REGEX" '.[] | select(.name | test($re; "i"))       | [.kind,.namespace,.name, (.replicas|tostring)] | @tsv' "$state" > "$dbs_desired_tsv"
  jq -r --arg re "$DB_NAME_REGEX" '.[] | select(.name | test($re; "i") | not) | [.kind,.namespace,.name, (.replicas|tostring)] | @tsv' "$state" > "$apps_desired_tsv"

  if [[ $CONCURRENT -eq 1 ]]; then
    scale_batch_from_tsv "$dbs_desired_tsv"
    _progress_wait_group "up" "$dbs_desired_tsv"

    scale_batch_from_tsv "$apps_desired_tsv"
    _progress_wait_group "up" "$apps_desired_tsv"
  else
    while IFS=$'\t' read -r kind ns name replicas; do
      scale_to "$kind" "$ns" "$name" "$replicas" || { echo "Warning: startup failed $kind $ns/$name" >&2; }
      if [[ $DRY_RUN -eq 0 ]]; then
        local one="$(_mktemp)"; printf "%s\t%s\t%s\t%s\n" "$kind" "$ns" "$name" "$replicas" > "$one"
        _progress_wait_group "up" "$one"
      fi
    done < "$dbs_desired_tsv"

    while IFS=$'\t' read -r kind ns name replicas; do
      scale_to "$kind" "$ns" "$name" "$replicas" || { echo "Warning: startup failed $kind $ns/$name" >&2; }
      if [[ $DRY_RUN -eq 0 ]]; then
        local one="$(_mktemp)"; printf "%s\t%s\t%s\t%s\n" "$kind" "$ns" "$name" "$replicas" > "$one"
        _progress_wait_group "up" "$one"
      fi
    done < "$apps_desired_tsv"
  fi

  [[ $DRY_RUN -eq 1 ]] && log "Dry-run: no resources modified." || log "Startup complete (DB -> apps)."
}

list_state() {
  local state="$1"; [[ -f "$state" ]] || die "File not found: $state"
  jq -r --arg re "$DB_NAME_REGEX" '
    ["KIND","NAMESPACE","NAME","ROLE","REPLICAS","AVAILABLE"],
    (.[] | [
      .kind,
      .namespace,
      .name,
      (if (.name | test($re; "i")) then "DB" else "APP" end),
      (.replicas|tostring),
      (.availableReplicas|tostring)
    ]) | @tsv' "$state"
}

diff_state() {
  local state="$1"; [[ -f "$state" ]] || die "File not found: $state"

  echo -e "KIND\tNAMESPACE\tNAME\tROLE\tSAVED\tCURRENT_SPEC\tCURRENT_AVAILABLE\tSTATUS"
  while IFS=$'\t' read -r kind ns name saved; do
    local cur_json cur_spec cur_avail role
    role="$(role_for "$name")"

    if [[ "$kind" == "Deployment" ]]; then
      if ! cur_json="$(oc -n "$ns" get deploy "$name" -o json 2>/dev/null)"; then
        echo -e "$kind\t$ns\t$name\t$role\t$saved\t-\t-\tMISSING"
        continue
      fi
    else
      if ! cur_json="$(oc -n "$ns" get dc "$name" -o json 2>/dev/null)"; then
        echo -e "$kind\t$ns\t$name\t$role\t$saved\t-\t-\tMISSING"
        continue
      fi
    fi

    cur_spec=$(jq -r '.spec.replicas // 1' <<<"$cur_json")
    cur_avail=$(jq -r '.status.availableReplicas // 0' <<<"$cur_json")
    if [[ "$cur_spec" -eq "$saved" ]]; then
      echo -e "$kind\t$ns\t$name\t$role\t$saved\t$cur_spec\t$cur_avail\tOK"
    else
      echo -e "$kind\t$ns\t$name\t$role\t$saved\t$cur_spec\t$cur_avail\tMISMATCH"
    fi
  done < <(jq -r '.[] | [.kind,.namespace,.name, (.replicas|tostring)] | @tsv' "$state")

  if [[ $INCLUDE_NEW -eq 1 ]]; then
    oc get deploy -A -o json \
      | jq -r --arg re "$EXCLUDE_REGEX" '
          .items
          | map(select(.metadata.namespace | test($re) | not))
          | map({kind:"Deployment",namespace:.metadata.namespace,name:.metadata.name,
                 replicas:(.spec.replicas // 1), available:(.status.availableReplicas // 0)})
          | map(select(.replicas > 0))
          | .[] | [.kind,.namespace,.name, (.replicas|tostring), (.available|tostring)] | @tsv
        ' \
    | while IFS=$'\t' read -r kind ns name cur_spec cur_avail; do
        if ! jq -e --arg k "$kind" --arg n "$ns" --arg nm "$name" \
            '.[] | select(.kind==$k and .namespace==$n and .name==$nm)' "$state" >/dev/null; then
          echo -e "$kind\t$ns\t$name\t$(role_for "$name")\t-\t$cur_spec\t$cur_avail\tNEW"
        fi
      done

    if oc get dc -A -o json >/dev/null 2>&1; then
      oc get dc -A -o json 2>/dev/null \
        | jq -r --arg re "$EXCLUDE_REGEX" '
            .items
            | map(select(.metadata.namespace | test($re) | not))
            | map({kind:"DeploymentConfig",namespace:.metadata.namespace,name:.metadata.name,
                   replicas:(.spec.replicas // 1), available:(.status.availableReplicas // 0)})
            | map(select(.replicas > 0))
            | .[] | [.kind,.namespace,.name, (.replicas|tostring), (.available|tostring)] | @tsv
          ' \
      | while IFS=$'\t' read -r kind ns name cur_spec cur_avail; do
          if ! jq -e --arg k "$kind" --arg n "$ns" --arg nm "$name" \
              '.[] | select(.kind==$k and .namespace==$n and .name==$nm)' "$state" >/dev/null; then
            echo -e "$kind\t$ns\t$name\t$(role_for "$name")\t-\t$cur_spec\t$cur_avail\tNEW"
          fi
        done
    fi
  fi
}

# ----- Dispatch
case "$CMD" in
  snapshot) snapshot "$FILE" "$EXCLUDE_REGEX" ;;
  down)     down_all "$FILE" ;;
  up)       up_all "$FILE" ;;
  list)     list_state "$FILE" ;;
  diff)     diff_state "$FILE" ;;
  *)        print_usage; exit 1 ;;
esac

#!/usr/bin/env bash
#
# bhmulti.sh - run multiple isolated BloodHound CE instances in parallel on one host.
# Each instance is its own docker-compose project (app-db/postgres, graph-db/neo4j,
# bloodhound), with dedicated ports, volumes and network via `docker compose -p`.
#
# State: ~/.bloodhound-multi/instances.json (registry) + ~/.bloodhound-multi/instances/<id>/
#
set -uo pipefail

# Resolve the real script location even when invoked through a symlink (e.g. after
# `install`), so TEMPLATE and the install/uninstall targets point at the real files.
_src="${BASH_SOURCE[0]}"
while [ -L "$_src" ]; do
    _dir="$(cd -P "$(dirname "$_src")" && pwd)"
    _src="$(readlink "$_src")"
    [[ "$_src" != /* ]] && _src="$_dir/$_src"
done
SCRIPT_DIR="$(cd -P "$(dirname "$_src")" && pwd)"
unset _src _dir
TEMPLATE="$SCRIPT_DIR/docker-compose.yml.tpl"

INSTALL_LIB_DIR="$HOME/.local/lib/bhmulti"
INSTALL_BIN_DIR="$HOME/.local/bin"
INSTALL_BIN="$INSTALL_BIN_DIR/bhmulti"

# Name used in usage/help messages - reflects however the user actually invoked us
# (./bhmulti.sh, or plain `bhmulti` once installed).
PROG="$(basename "$0")"

STATE_DIR="$HOME/.bloodhound-multi"
REG="$STATE_DIR/instances.json"
INST_ROOT="$STATE_DIR/instances"
LOCKFILE="$STATE_DIR/.lock"
CONFIG_FILE="$STATE_DIR/config"

# Tunable settings, precedence: env var for this invocation > $CONFIG_FILE (set via
# `bhmulti config`) > built-in default. Edited/inspected through cmd_config below.
declare -A CONFIG_DEFAULTS=( [BH_PORT_RANGE]="8080-8180" [NEO4J_BOLT_RANGE]="7687-7787" [NEO4J_HTTP_RANGE]="7474-7574" )
CONFIG_KEYS=(BH_PORT_RANGE NEO4J_BOLT_RANGE NEO4J_HTTP_RANGE)

if [ -f "$CONFIG_FILE" ]; then
    while IFS='=' read -r _k _v; do
        [[ "$_k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
        [[ " ${CONFIG_KEYS[*]} " == *" $_k "* ]] || continue
        [ -z "${!_k+x}" ] && printf -v "$_k" '%s' "$_v"
    done < "$CONFIG_FILE"
    unset _k _v
fi
for _k in "${CONFIG_KEYS[@]}"; do
    if [ -z "${!_k+x}" ] || [ -z "${!_k}" ]; then
        printf -v "$_k" '%s' "${CONFIG_DEFAULTS[$_k]}"
    fi
done
unset _k

IMAGE="docker.io/specterops/bloodhound:latest"

# ---------- output helpers ----------
if [ -z "${NO_COLOR:-}" ]; then
    c_red=$'\033[31m'; c_green=$'\033[32m'; c_yellow=$'\033[33m'; c_blue=$'\033[34m'; c_cyan=$'\033[36m'; c_bold=$'\033[1m'; c_reset=$'\033[0m'
else
    c_red=""; c_green=""; c_yellow=""; c_blue=""; c_cyan=""; c_bold=""; c_reset=""
fi
info()  { printf '%s[*]%s %s\n' "$c_blue" "$c_reset" "$*"; }
ok()    { printf '%s[+]%s %s\n' "$c_green" "$c_reset" "$*"; }
warn()  { printf '%s[!]%s %s\n' "$c_yellow" "$c_reset" "$*" >&2; }
die()   { printf '%s[x]%s %s\n' "$c_red" "$c_reset" "$*" >&2; exit 1; }

# ---------- dependency / environment checks ----------
# Verifies docker, jq, uuidgen and the docker compose plugin are present, plus the template file. Exits via die() if anything is missing.
check_deps() {
    local missing=()
    command -v docker  >/dev/null 2>&1 || missing+=("docker")
    command -v jq      >/dev/null 2>&1 || missing+=("jq")
    command -v uuidgen >/dev/null 2>&1 || missing+=("uuidgen")
    if command -v docker >/dev/null 2>&1; then
        docker compose version >/dev/null 2>&1 || missing+=("docker compose plugin")
    fi
    if [ "${#missing[@]}" -gt 0 ]; then
        die "Missing dependencies: ${missing[*]}. Install them and re-run."
    fi
    if [ ! -f "$TEMPLATE" ]; then
        die "Template not found: $TEMPLATE (must sit next to $PROG)"
    fi
}

# Confirms the docker daemon actually answers (binary present is not enough).
check_daemon() {
    if ! docker info >/dev/null 2>&1; then
        die "Docker daemon not reachable. Is it running? (systemctl start docker / check permissions on /var/run/docker.sock)"
    fi
}

# Creates state dir/subdir and an empty registry on first run (idempotent).
init_state() {
    mkdir -p "$STATE_DIR" "$INST_ROOT"
    [ -f "$REG" ] || echo '{"instances":[]}' > "$REG"
}

# ---------- locking ----------
# Runs "$@" in-process (no subshell) while holding an exclusive flock on $LOCKFILE.
# Do not nest calls to with_lock (same fd/file => self-deadlock).
with_lock() {
    exec 9>"$LOCKFILE"
    flock 9
    "$@"
    local rc=$?
    flock -u 9
    exec 9>&-
    return $rc
}

# ---------- registry helpers ----------
# reg_add/reg_remove/reg_update mutate $REG directly. Callers that need atomicity
# across a read-modify-write must invoke them via with_lock.
# Reads new registry JSON from stdin and atomically replaces $REG (write-to-temp + mv, no partial writes).
reg_write() {
    local tmp
    tmp="$(mktemp "$STATE_DIR/.instances.json.XXXXXX")"
    cat > "$tmp"
    mv "$tmp" "$REG"
}

# True if an instance with this name/id already exists in the registry.
reg_name_exists() { jq -e --arg n "$1" '.instances[] | select(.name==$n)' "$REG" >/dev/null 2>&1; }
reg_id_exists()   { jq -e --arg i "$1" '.instances[] | select(.id==$i)' "$REG" >/dev/null 2>&1; }

# Appends one instance object (as a JSON string) to the registry.
reg_add() { jq --argjson inst "$1" '.instances += [$inst]' "$REG" | reg_write; }

# Drops the instance with the given id from the registry.
reg_remove() { jq --arg id "$1" '.instances |= map(select(.id != $id))' "$REG" | reg_write; }

reg_update() {
    # reg_update <id> [--arg name value ...] '<jq filter>'
    local id="$1"; shift
    local jq_args=()
    while [ "$#" -gt 1 ]; do
        case "$1" in
            --arg) jq_args+=(--arg "$2" "$3"); shift 3 ;;
            *) break ;;
        esac
    done
    local filter="$1"
    jq --arg id "$id" "${jq_args[@]}" '(.instances[] | select(.id==$id)) |= ('"$filter"')' "$REG" | reg_write
}

reg_get() { jq -c --arg id "$1" '.instances[] | select(.id==$id)' "$REG"; }

# Looks up an instance by id OR name (whichever matches first) and prints its id, or dies.
resolve_ref() {
    local ref="$1" hit
    hit="$(jq -r --arg r "$ref" '.instances[] | select(.id==$r or .name==$r) | .id' "$REG" | head -n1)"
    [ -n "$hit" ] || die "No instance matches '$ref'. See: $PROG list"
    echo "$hit"
}

# ---------- port allocation ----------
# True if some process on the host is already listening on port $1 (ss, else netstat, else raw /dev/tcp probe).
port_listening() {
    local p="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -H -ltn "sport = :$p" 2>/dev/null | grep -q .
        return $?
    elif command -v netstat >/dev/null 2>&1; then
        netstat -ltn 2>/dev/null | awk '{print $4}' | grep -q ":${p}\$"
        return $?
    else
        (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null
        local rc=$?
        exec 3<&- 2>/dev/null; exec 3>&- 2>/dev/null
        return $rc
    fi
}

# True if port $1 is already claimed by another bhmulti instance's registry entry.
port_in_registry()   { jq -e --argjson p "$1" '.instances[].ports | to_entries[] | select(.value==$p)' "$REG" >/dev/null 2>&1; }
# True if port $1 is published by any running docker container, bhmulti-managed or not (covers e.g. a standalone bloodhound-cli instance).
port_used_by_docker() { docker ps --format '{{.Ports}}' 2>/dev/null | grep -q ":$1->"; }

# find_free_port <range "start-end"> <space-separated ports to also treat as taken>
find_free_port() {
    local range="$1" extra_used="$2" start end p
    start="${range%-*}"; end="${range#*-}"
    for ((p = start; p <= end; p++)); do
        [[ " $extra_used " == *" $p "* ]] && continue
        port_listening "$p" && continue
        port_in_registry "$p" && continue
        port_used_by_docker "$p" && continue
        echo "$p"
        return 0
    done
    return 1
}

# ---------- misc ----------
# Generates a random secret (openssl if available, else /dev/urandom+base64 fallback) for postgres/neo4j passwords.
gen_secret() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 16
    else
        head -c 32 /dev/urandom 2>/dev/null | base64 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 24
    fi
}

# Generates an 8-char id from uuidgen, retrying on the (near-impossible) case of a registry collision.
gen_short_id() {
    local id
    while true; do
        id="$(uuidgen | tr -d '-' | cut -c1-8)"
        reg_id_exists "$id" || { echo "$id"; return; }
    done
}

# Restricts instance names to a safe charset (used raw in the compose project name and file paths).
validate_name() {
    [[ "$1" =~ ^[A-Za-z0-9_-]{1,40}$ ]] || die "Invalid name '$1': use only letters, digits, - and _ (max 40 chars)."
}

# Checks a "START-END" port range: both numeric, 1-65535, start <= end.
validate_port_range() {
    [[ "$1" =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]] || die "Invalid range '$1': expected START-END, e.g. 8080-8180"
    local s="${BASH_REMATCH[1]}" e="${BASH_REMATCH[2]}"
    { [ "$s" -ge 1 ] && [ "$e" -le 65535 ] && [ "$s" -le "$e" ]; } || die "Invalid range '$1': ports must be 1-65535 with start <= end"
}

dc() {
    # dc <project> <compose_file> <env_file> <args...>
    local project="$1" compose="$2" envfile="$3"; shift 3
    docker compose -p "$project" --env-file "$envfile" -f "$compose" "$@"
}

# Polls app-db and graph-db container health status until both report "healthy" or $timeout seconds elapse.
wait_healthy() {
    local project="$1" compose="$2" envfile="$3" timeout="$4" waited=0
    local cid_pg cid_neo status_pg status_neo
    info "Waiting for app-db and graph-db healthchecks (timeout ${timeout}s)..."
    while [ "$waited" -lt "$timeout" ]; do
        cid_pg="$(dc "$project" "$compose" "$envfile" ps -q app-db 2>/dev/null)"
        cid_neo="$(dc "$project" "$compose" "$envfile" ps -q graph-db 2>/dev/null)"
        if [ -n "$cid_pg" ] && [ -n "$cid_neo" ]; then
            status_pg="$(docker inspect -f '{{.State.Health.Status}}' "$cid_pg" 2>/dev/null || echo "unknown")"
            status_neo="$(docker inspect -f '{{.State.Health.Status}}' "$cid_neo" 2>/dev/null || echo "unknown")"
            [ "$status_pg" = "healthy" ] && [ "$status_neo" = "healthy" ] && return 0
        fi
        sleep 3
        waited=$((waited + 3))
    done
    return 1
}

# Tails the bloodhound container's logs until it prints the generated admin password, or $timeout seconds elapse.
extract_admin_password() {
    local project="$1" compose="$2" envfile="$3" timeout="${4:-90}" waited=0 line
    while [ "$waited" -lt "$timeout" ]; do
        line="$(dc "$project" "$compose" "$envfile" logs bloodhound 2>/dev/null | grep -oiE 'initial password set to:? *[^ ]+' | tail -n1)"
        if [ -n "$line" ]; then
            echo "$line" | awk '{print $NF}'
            return 0
        fi
        sleep 3
        waited=$((waited + 3))
    done
    return 1
}

# reserve_instance <name> - must be called under with_lock.
# Allocates ports, writes compose+env files, adds the registry entry.
# Prints "OK:<id>:<bh>:<bolt>:<http>:<project>:<compose>:<envfile>" or "ERR:<msg>".
reserve_instance() {
    local name="$1"
    local id bh bolt http project dir compose envfile pg_pass neo_secret now entry

    id="$(gen_short_id)"
    bh="$(find_free_port "$BH_PORT_RANGE" "")" || { echo "ERR:no free bloodhound web port in $BH_PORT_RANGE"; return 1; }
    bolt="$(find_free_port "$NEO4J_BOLT_RANGE" "$bh")" || { echo "ERR:no free neo4j bolt port in $NEO4J_BOLT_RANGE"; return 1; }
    http="$(find_free_port "$NEO4J_HTTP_RANGE" "$bh $bolt")" || { echo "ERR:no free neo4j http port in $NEO4J_HTTP_RANGE"; return 1; }

    project="bhmulti-$name"
    dir="$INST_ROOT/$id"
    mkdir -p "$dir"
    compose="$dir/docker-compose.yml"
    envfile="$dir/.env"

    pg_pass="$(gen_secret)"
    neo_secret="$(gen_secret)"
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    cp "$TEMPLATE" "$compose"
    cat > "$envfile" <<EOF
BLOODHOUND_TAG=latest
BLOODHOUND_HOST=127.0.0.1
BLOODHOUND_PORT=$bh
NEO4J_DB_PORT=$bolt
NEO4J_WEB_PORT=$http
POSTGRES_USER=bloodhound
POSTGRES_PASSWORD=$pg_pass
POSTGRES_DB=bloodhound
NEO4J_USER=neo4j
NEO4J_SECRET=$neo_secret
bhe_recreate_default_admin=false
EOF
    chmod 600 "$envfile"

    entry="$(jq -n \
        --arg id "$id" --arg name "$name" --arg project "$project" \
        --arg compose "$compose" --arg envfile "$envfile" --arg dir "$dir" \
        --arg created "$now" \
        --argjson bh "$bh" --argjson bolt "$bolt" --argjson http "$http" \
        '{id:$id, name:$name, project:$project, compose:$compose, envfile:$envfile, dir:$dir,
          created:$created, status:"provisioning", admin_password:null,
          ports:{web:$bh, bolt:$bolt, http:$http}}')"
    reg_add "$entry"

    echo "OK:$id:$bh:$bolt:$http:$project:$compose:$envfile"
}

# ---------- commands ----------
# Full instance lifecycle: validate name, reserve ports/files under lock, pull latest image,
# `compose up`, wait for DB healthchecks, scrape the admin password, print connection info.
cmd_create() {
    local name="${1:-}"
    [ -n "$name" ] || die "Usage: $PROG create <name>"
    validate_name "$name"
    check_deps
    check_daemon
    init_state

    reg_name_exists "$name" && die "Instance '$name' already exists. Pick another name or '$PROG delete $name' first."

    local result id bh bolt http project compose envfile
    result="$(with_lock reserve_instance "$name")"
    if [[ "$result" == ERR:* ]]; then
        die "${result#ERR:} - adjust BH_PORT_RANGE / NEO4J_BOLT_RANGE / NEO4J_HTTP_RANGE and retry."
    fi
    IFS=':' read -r _ id bh bolt http project compose envfile <<< "$result"

    ok "Instance '$name' (id=$id) registered. Ports: web=$bh bolt=$bolt http=$http"

    info "Pulling latest image: $IMAGE"
    if ! docker pull "$IMAGE"; then
        with_lock reg_update "$id" '.status="error"'
        die "docker pull failed for $IMAGE. Check network/registry access. Registry entry kept with status=error; delete it with: $PROG delete $name --force"
    fi

    info "Starting stack (project=$project)..."
    if ! dc "$project" "$compose" "$envfile" up -d; then
        with_lock reg_update "$id" '.status="error"'
        die "docker compose up failed. Inspect with: docker compose -p $project --env-file $envfile -f $compose logs"
    fi

    if wait_healthy "$project" "$compose" "$envfile" 180; then
        ok "Databases healthy."
    else
        with_lock reg_update "$id" '.status="degraded"'
        warn "Healthcheck timeout after 180s. Containers are up but may still be initializing."
        warn "Inspect: docker compose -p $project --env-file $envfile -f $compose ps"
    fi

    local admin_pass=""
    if admin_pass="$(extract_admin_password "$project" "$compose" "$envfile" 90)"; then
        with_lock reg_update "$id" --arg pw "$admin_pass" '.admin_password=$pw | .status="running"'
    else
        warn "Could not read initial admin password from logs within 90s."
        warn "Check manually: docker compose -p $project --env-file $envfile -f $compose logs bloodhound | grep -i 'initial password'"
        with_lock reg_update "$id" '.status="running"'
    fi

    echo
    ok "Instance '$name' ready."
    echo "  URL:      http://127.0.0.1:${bh}"
    echo "  Neo4j:    bolt://127.0.0.1:${bolt}  http://127.0.0.1:${http}"
    echo "  Login:    admin"
    if [ -n "$admin_pass" ]; then
        echo "  Password: $admin_pass"
    else
        echo "  Password: <see log grep command above>"
    fi
    echo "  Instance id: $id"
}

# Restarts a stopped instance's stack in place (volumes/network already exist, `up -d` just recreates containers).
cmd_start() {
    local ref="${1:-}"; [ -n "$ref" ] || die "Usage: $PROG start <name|id>"
    check_deps; check_daemon; init_state
    local id inst name project compose envfile
    id="$(resolve_ref "$ref")"
    inst="$(reg_get "$id")"
    name="$(jq -r '.name' <<<"$inst")"
    project="$(jq -r '.project' <<<"$inst")"
    compose="$(jq -r '.compose' <<<"$inst")"
    envfile="$(jq -r '.envfile' <<<"$inst")"
    [ -f "$compose" ] || die "compose file missing for this instance: $compose"

    info "Starting instance '$name'..."
    if ! dc "$project" "$compose" "$envfile" up -d; then
        die "Failed to start. Check: docker compose -p $project --env-file $envfile -f $compose logs"
    fi
    if wait_healthy "$project" "$compose" "$envfile" 120; then
        ok "Healthy."
    else
        warn "Healthcheck timeout - containers up, may still be initializing."
    fi
    with_lock reg_update "$id" '.status="running"'
    ok "Instance '$name' started."
}

# Stops an instance's containers via `compose stop` - volumes and network are left intact for a later `start`.
cmd_stop() {
    local ref="${1:-}"; [ -n "$ref" ] || die "Usage: $PROG stop <name|id>"
    check_deps; check_daemon; init_state
    local id inst name project compose envfile
    id="$(resolve_ref "$ref")"
    inst="$(reg_get "$id")"
    name="$(jq -r '.name' <<<"$inst")"
    project="$(jq -r '.project' <<<"$inst")"
    compose="$(jq -r '.compose' <<<"$inst")"
    envfile="$(jq -r '.envfile' <<<"$inst")"
    dc "$project" "$compose" "$envfile" stop || warn "docker compose stop reported an error (containers may already be stopped)."
    with_lock reg_update "$id" '.status="stopped"'
    ok "Instance '$name' stopped. Volumes and network kept."
}

# Full teardown: confirm (unless --force), `compose down -v` (containers+volumes+network), remove state dir + registry entry.
cmd_delete() {
    local ref="${1:-}" force="no"
    [ -n "$ref" ] || die "Usage: $PROG delete <name|id> [--force]"
    [ "${2:-}" = "--force" ] && force="yes"
    check_deps; check_daemon; init_state
    local id inst name project compose envfile dir
    id="$(resolve_ref "$ref")"
    inst="$(reg_get "$id")"
    name="$(jq -r '.name' <<<"$inst")"
    project="$(jq -r '.project' <<<"$inst")"
    compose="$(jq -r '.compose' <<<"$inst")"
    envfile="$(jq -r '.envfile' <<<"$inst")"
    dir="$(jq -r '.dir' <<<"$inst")"

    if [ "$force" != "yes" ]; then
        printf "This permanently deletes instance '%s' (containers, volumes, neo4j+postgres data, network). Continue? [y/N] " "$name"
        read -r reply
        [[ "$reply" =~ ^[Yy]$ ]] || { info "Aborted."; return 0; }
    fi

    if [ -f "$compose" ]; then
        dc "$project" "$compose" "$envfile" down -v --remove-orphans 2>/dev/null \
            || warn "docker compose down reported an error (containers/volumes may already be gone) - continuing cleanup."
    else
        warn "compose file already missing, skipping docker teardown."
    fi

    [ -d "$dir" ] && rm -rf "$dir"
    with_lock reg_remove "$id"
    ok "Instance '$name' deleted."
}

# Forces a fresh admin password: flips bhe_recreate_default_admin on, force-recreates only the
# bloodhound container so it re-runs its bootstrap, scrapes the new password from logs, flips the flag back off.
cmd_reset_password() {
    local ref="${1:-}"; [ -n "$ref" ] || die "Usage: $PROG reset-password <name|id>"
    check_deps; check_daemon; init_state
    local id inst name project compose envfile new_pass=""
    id="$(resolve_ref "$ref")"
    inst="$(reg_get "$id")"
    name="$(jq -r '.name' <<<"$inst")"
    project="$(jq -r '.project' <<<"$inst")"
    compose="$(jq -r '.compose' <<<"$inst")"
    envfile="$(jq -r '.envfile' <<<"$inst")"
    [ -f "$compose" ] || die "compose file missing for this instance: $compose"
    [ -f "$envfile" ] || die "env file missing for this instance: $envfile"

    info "Forcing BloodHound to recreate default admin account for '$name'..."
    sed -i 's/^bhe_recreate_default_admin=.*/bhe_recreate_default_admin=true/' "$envfile"

    if ! dc "$project" "$compose" "$envfile" up -d --force-recreate bloodhound; then
        sed -i 's/^bhe_recreate_default_admin=.*/bhe_recreate_default_admin=false/' "$envfile"
        die "Failed to recreate bloodhound container. Check: docker compose -p $project --env-file $envfile -f $compose logs bloodhound"
    fi

    if new_pass="$(extract_admin_password "$project" "$compose" "$envfile" 90)"; then
        with_lock reg_update "$id" --arg pw "$new_pass" '.admin_password=$pw'
    else
        sed -i 's/^bhe_recreate_default_admin=.*/bhe_recreate_default_admin=false/' "$envfile"
        die "Could not read new admin password from logs within 90s. Check: docker compose -p $project --env-file $envfile -f $compose logs bloodhound | grep -i 'initial password'"
    fi

    sed -i 's/^bhe_recreate_default_admin=.*/bhe_recreate_default_admin=false/' "$envfile"

    ok "Admin password reset for '$name'."
    echo "  Login:    admin"
    echo "  Password: $new_pass"
}

# Writes key=value into $CONFIG_FILE, replacing an existing line for that key or appending.
config_set() {
    local key="$1" val="$2"
    init_state
    touch "$CONFIG_FILE"
    if grep -q "^${key}=" "$CONFIG_FILE" 2>/dev/null; then
        sed -i "s/^${key}=.*/${key}=${val}/" "$CONFIG_FILE"
    else
        echo "${key}=${val}" >> "$CONFIG_FILE"
    fi
}

# No args: show effective config (value + whether it's default or customized).
# 'edit': open $CONFIG_FILE in $EDITOR (default nano), seeding it with current values first.
# KEY VALUE: validate + persist one setting. Takes effect on the next command (current
# process already resolved its own env at startup).
cmd_config() {
    local key="${1:-}" val="${2:-}"
    init_state

    if [ -z "$key" ]; then
        echo "Config file: $CONFIG_FILE"
        local k v tag
        for k in "${CONFIG_KEYS[@]}"; do
            v="${!k}"
            [ "$v" = "${CONFIG_DEFAULTS[$k]}" ] && tag="(default)" || tag="(custom)"
            printf '  %-18s %-14s %s\n' "$k" "$v" "$tag"
        done
        return 0
    fi

    if [ "$key" = "edit" ]; then
        if [ ! -f "$CONFIG_FILE" ]; then
            local k
            for k in "${CONFIG_KEYS[@]}"; do echo "$k=${!k}"; done > "$CONFIG_FILE"
        fi
        "${EDITOR:-nano}" "$CONFIG_FILE" || die "Editor exited with an error, $CONFIG_FILE left as-is."
        ok "Saved. Current config:"
        cmd_config
        return 0
    fi

    [[ " ${CONFIG_KEYS[*]} " == *" $key "* ]] || die "Unknown key '$key'. Valid keys: ${CONFIG_KEYS[*]}"
    [ -n "$val" ] || die "Usage: $PROG config $key <START-END>"
    validate_port_range "$val"
    config_set "$key" "$val"
    ok "Set $key=$val in $CONFIG_FILE (applies to instances created from now on)."
}

# Copies the real script + template into ~/.local/lib/bhmulti and symlinks them as
# ~/.local/bin/bhmulti, so the tool can be invoked as `bhmulti` from any directory.
cmd_install() {
    [ -f "$SCRIPT_DIR/bhmulti.sh" ] || die "Cannot find bhmulti.sh next to the running script ($SCRIPT_DIR). Run install from the checked-out repo, not through the symlink."
    [ -f "$TEMPLATE" ] || die "Template not found: $TEMPLATE"

    mkdir -p "$INSTALL_LIB_DIR" "$INSTALL_BIN_DIR"
    cp "$SCRIPT_DIR/bhmulti.sh" "$INSTALL_LIB_DIR/bhmulti.sh"
    cp "$TEMPLATE" "$INSTALL_LIB_DIR/docker-compose.yml.tpl"
    chmod +x "$INSTALL_LIB_DIR/bhmulti.sh"
    ln -sf "$INSTALL_LIB_DIR/bhmulti.sh" "$INSTALL_BIN"

    ok "Installed to $INSTALL_LIB_DIR"
    ok "Symlinked as $INSTALL_BIN"

    case ":$PATH:" in
        *":$INSTALL_BIN_DIR:"*)
            ok "$INSTALL_BIN_DIR is already in PATH - run: bhmulti help"
            ;;
        *)
            warn "$INSTALL_BIN_DIR is not in your PATH yet."
            warn "Add this line to ~/.bashrc or ~/.zshrc, then restart your shell:"
            warn "  export PATH=\"$INSTALL_BIN_DIR:\$PATH\""
            ;;
    esac
}

# Removes the ~/.local/bin symlink and the ~/.local/lib/bhmulti copy. Never touches
# ~/.bloodhound-multi - running/stopped instances and their data are left alone.
cmd_uninstall() {
    local removed="no"
    if [ -L "$INSTALL_BIN" ] || [ -f "$INSTALL_BIN" ]; then
        rm -f "$INSTALL_BIN"
        removed="yes"
    fi
    if [ -d "$INSTALL_LIB_DIR" ]; then
        rm -rf "$INSTALL_LIB_DIR"
        removed="yes"
    fi
    if [ "$removed" = "yes" ]; then
        ok "Uninstalled ($INSTALL_BIN, $INSTALL_LIB_DIR removed)."
        info "Instances and ~/.bloodhound-multi state were left untouched."
    else
        info "Nothing installed at $INSTALL_BIN / $INSTALL_LIB_DIR."
    fi
}

# Lists every registered instance with LIVE docker-verified status (running/stopped/partial/ORPHANED),
# not just the registry's last-known status - cross-checks container count vs running count per project.
cmd_list() {
    check_deps
    init_state
    local count
    count="$(jq '.instances | length' "$REG")"
    if [ "$count" -eq 0 ]; then
        info "No instances registered. Create one with: $PROG create <name>"
        return 0
    fi

    printf '%-16s %-10s %-12s %-28s %-24s\n' "NAME" "ID" "STATUS" "URL" "NEO4J (bolt/http)"
    local orphans=""
    while read -r inst; do
        local id name project bh bolt http ncontainers nrunning real_status
        id="$(jq -r '.id' <<<"$inst")"
        name="$(jq -r '.name' <<<"$inst")"
        project="$(jq -r '.project' <<<"$inst")"
        bh="$(jq -r '.ports.web' <<<"$inst")"
        bolt="$(jq -r '.ports.bolt' <<<"$inst")"
        http="$(jq -r '.ports.http' <<<"$inst")"

        ncontainers="$(docker ps -a --filter "label=com.docker.compose.project=$project" --format '{{.Names}}' 2>/dev/null | wc -l | tr -d ' ')"
        nrunning="$(docker ps --filter "label=com.docker.compose.project=$project" --format '{{.Names}}' 2>/dev/null | wc -l | tr -d ' ')"

        if [ "$ncontainers" -eq 0 ]; then
            real_status="ORPHANED"
            orphans="$orphans $name"
        elif [ "$nrunning" -eq "$ncontainers" ]; then
            real_status="running"
        elif [ "$nrunning" -eq 0 ]; then
            real_status="stopped"
        else
            real_status="partial"
        fi

        printf '%-16s %-10s %-12s %-28s %-24s\n' "$name" "$id" "$real_status" "http://127.0.0.1:${bh}" "bolt=${bolt} http=${http}"
    done < <(jq -c '.instances[]' "$REG")

    if [ -n "$orphans" ]; then
        echo
        warn "Orphaned registry entries (no docker containers found):$orphans"
        warn "Run: $PROG resync"
    fi
}

# Finds registry entries whose docker containers are gone (killed/removed outside this script).
# Without --force just reports them; with --force deletes their state dir and registry entry.
cmd_resync() {
    check_deps; init_state
    local force="${1:-}"
    while read -r inst; do
        local id name project n dir
        id="$(jq -r '.id' <<<"$inst")"
        name="$(jq -r '.name' <<<"$inst")"
        project="$(jq -r '.project' <<<"$inst")"
        n="$(docker ps -a --filter "label=com.docker.compose.project=$project" --format '{{.Names}}' 2>/dev/null | wc -l | tr -d ' ')"
        if [ "$n" -eq 0 ]; then
            if [ "$force" = "--force" ]; then
                dir="$(jq -r '.dir' <<<"$inst")"
                [ -d "$dir" ] && rm -rf "$dir"
                with_lock reg_remove "$id"
                ok "Removed orphaned entry '$name' (id=$id) from registry."
            else
                warn "Orphaned: '$name' (id=$id) - no containers under project '$project'."
            fi
        fi
    done < <(jq -c '.instances[]' "$REG")
    [ "$force" != "--force" ] && info "Re-run with '$PROG resync --force' to clean orphaned entries above (if any)."
}

# Renames an instance in the registry only - underlying docker project/container/network names are untouched.
cmd_rename() {
    local old="${1:-}" new="${2:-}"
    [ -n "$old" ] && [ -n "$new" ] || die "Usage: $PROG rename <old-name> <new-name>"
    validate_name "$new"
    check_deps; init_state
    local id
    id="$(resolve_ref "$old")"
    reg_name_exists "$new" && die "Name '$new' already in use."
    with_lock reg_update "$id" --arg n "$new" '.name=$n'
    ok "Renamed '$old' -> '$new' (registry only; containers/network keep their original docker names)."
}

# Prints full detail for one instance: ports, credentials, file paths, and per-container docker status.
cmd_info() {
    local ref="${1:-}"; [ -n "$ref" ] || die "Usage: $PROG info <name|id>"
    check_deps; init_state
    local id inst project
    id="$(resolve_ref "$ref")"
    inst="$(reg_get "$id")"
    project="$(jq -r '.project' <<<"$inst")"
    echo "Name:       $(jq -r '.name' <<<"$inst")"
    echo "ID:         $id"
    echo "Project:    $project"
    echo "Created:    $(jq -r '.created' <<<"$inst")"
    echo "Registry status: $(jq -r '.status' <<<"$inst")"
    echo "URL:        http://127.0.0.1:$(jq -r '.ports.web' <<<"$inst")"
    echo "Neo4j bolt: bolt://127.0.0.1:$(jq -r '.ports.bolt' <<<"$inst")"
    echo "Neo4j http: http://127.0.0.1:$(jq -r '.ports.http' <<<"$inst")"
    echo "Admin user: admin"
    echo "Admin pass: $(jq -r '.admin_password // "<unknown, check bloodhound container logs>"' <<<"$inst")"
    echo "Compose:    $(jq -r '.compose' <<<"$inst")"
    echo "Env file:   $(jq -r '.envfile' <<<"$inst")"
    echo
    echo "Containers:"
    docker ps -a --filter "label=com.docker.compose.project=$project" \
        --format '  {{.Names}}  {{.Status}}  {{.Ports}}' 2>/dev/null || echo "  (docker unavailable)"
}

# Prints usage, command reference, storage layout, port-allocation and isolation logic, and examples.
cmd_help() {
    local b="$c_bold" g="$c_green" c="$c_cyan" y="$c_yellow" r="$c_reset"
    cat <<EOF
${b}${c_blue}bhmulti${r} - run multiple isolated BloodHound CE instances in parallel

${b}USAGE${r}  bhmulti <command> [args]

${b}COMMANDS${r}
  ${g}create${r} <name>              create + start instance, prints URL + admin creds
  ${g}start${r}  <name|id>           start a stopped instance
  ${g}stop${r}   <name|id>           stop instance (volumes/network kept)
  ${g}delete${r} <name|id> [--force] wipe instance (containers/volumes/network/registry)
  ${g}reset-password${r} <name|id>   force a fresh admin password
  ${g}list${r}                       instances + live docker status/ports
  ${g}info${r}   <name|id>           full detail for one instance
  ${g}rename${r} <old> <new>         rename in registry only
  ${g}resync${r} [--force]           clean registry entries with no containers left
  ${g}config${r} [KEY VAL|edit]      show/set port ranges (no args = show)
  ${g}install${r}                    symlink into ~/.local/bin, usable from anywhere
  ${g}uninstall${r}                  remove the installed symlink/copy
  ${g}help${r}                       this message

${b}STATE${r}    ~/.bloodhound-multi/ (registry + per-instance compose/.env)
${b}PORTS${r}    auto-picked from BH_PORT_RANGE / NEO4J_BOLT_RANGE / NEO4J_HTTP_RANGE - see 'bhmulti config'
${b}ISOLATE${r}  each instance = its own 'docker compose -p bhmulti-<name>' project

${b}EXAMPLES${r}
  ${c}bhmulti create client-a && bhmulti list${r}
  ${c}bhmulti reset-password client-a${r}
  ${c}bhmulti delete client-a --force${r}

${b}REQUIRES${r}  docker, docker compose plugin, jq, uuidgen   ${y}(NO_COLOR=1 disables colors)${r}
EOF
}

# ---------- entrypoint ----------
# Dispatches argv[1] to the matching cmd_* function, defaulting to help when no command is given.
main() {
    local cmd="${1:-help}"
    [ "$#" -gt 0 ] && shift
    case "$cmd" in
        create) cmd_create "$@" ;;
        start)  cmd_start "$@" ;;
        stop)   cmd_stop "$@" ;;
        delete) cmd_delete "$@" ;;
        reset-password) cmd_reset_password "$@" ;;
        config) cmd_config "$@" ;;
        install) cmd_install "$@" ;;
        uninstall) cmd_uninstall "$@" ;;
        list)   cmd_list "$@" ;;
        resync) cmd_resync "$@" ;;
        rename) cmd_rename "$@" ;;
        info)   cmd_info "$@" ;;
        help|-h|--help) cmd_help ;;
        *) warn "Unknown command: $cmd"; echo; cmd_help; exit 1 ;;
    esac
}

main "$@"

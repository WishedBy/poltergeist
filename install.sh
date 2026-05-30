#!/usr/bin/env bash
set -euo pipefail

# Poltergeist installer.
# - Provisions postgres + pgvector (or guides external setup if superuser access isn't available)
# - Creates poltergeist_admin (interactive password) and poltergeist_app (generated)
# - Creates poltergeist_wb service user and home
# - Writes /etc/poltergeist_wb/config.toml
# - Installs systemd unit
# Idempotent: re-running is safe.

DB_NAME="poltergeist"
DB_ADMIN_USER="poltergeist_admin"
DB_APP_USER="poltergeist_app"
DB_HOST="127.0.0.1"
DB_PORT="5432"

SERVICE_USER="poltergeist_wb"
SERVICE_GROUP="poltergeist_wb"
SERVICE_HOME="/home/poltergeist_wb"
CONFIG_DIR="/etc/poltergeist_wb"
CONFIG_FILE="$CONFIG_DIR/config.toml"
LLAMA_DEFAULT_URL="http://127.0.0.1:8080/v1"

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
SERVICE_FILE_SRC="$SCRIPT_DIR/poltergeist_wb.service"
SERVICE_FILE_DST="/etc/systemd/system/poltergeist_wb.service"

ASSUME_YES=0
GENERATED_ADMIN_PASSWORD=""
USE_SUPERUSER=1   # set to 0 in external-postgres flow
ADMIN_PW=""        # populated only in external-postgres flow

# --- args -------------------------------------------------------------------

usage() {
    cat <<EOF
Usage: $(basename "$0") [-y] [--host HOST] [--port PORT]

  -y, --yes        Non-interactive. Skips confirmation prompts and generates the
                   admin password on first install (printed at the end).
                   Cannot be combined with the external-postgres flow.
  --host HOST      Postgres host for app runtime (default: $DB_HOST).
  --port PORT      Postgres port for app runtime (default: $DB_PORT).
  -h, --help       Show this help.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -y|--yes)  ASSUME_YES=1; shift ;;
        --host)    DB_HOST="${2:?--host requires a value}"; shift 2 ;;
        --port)    DB_PORT="${2:?--port requires a value}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

# --- privilege --------------------------------------------------------------

if [[ $EUID -ne 0 ]]; then
    exec sudo "$0" "$@"
    exit 1
fi

# --- logging ----------------------------------------------------------------

log()  { printf '\033[34m[install]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[33m[warn]\033[0m %s\n'    "$*" >&2; }
err()  { printf '\033[31m[error]\033[0m %s\n'   "$*" >&2; }

confirm() {
    [[ $ASSUME_YES -eq 1 ]] && return 0
    local prompt="$1" ans
    read -rp "$prompt [y/N]: " ans
    [[ "$ans" =~ ^[Yy]$ ]]
}

# --- helpers ----------------------------------------------------------------

have_apt() { command -v apt-get >/dev/null 2>&1; }

apt_install() {
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
}

# psql as the postgres OS user (peer auth, no password).
psql_super() {
    sudo -u postgres psql -v ON_ERROR_STOP=1 "$@"
}

# psql as poltergeist_admin via TCP using the password collected in the
# external-postgres flow.
psql_admin() {
    PGPASSWORD="$ADMIN_PW" psql -h "$DB_HOST" -p "$DB_PORT" \
        -U "$DB_ADMIN_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 "$@"
}

# Whichever privileged identity is currently in play.
psql_priv() {
    if [[ $USE_SUPERUSER -eq 1 ]]; then
        psql_super "$@"
    else
        psql_admin "$@"
    fi
}

sql_quote() {
    local s="${1//\'/\'\'}"
    printf "'%s'" "$s"
}

read_existing_app_password() {
    [[ -f "$CONFIG_FILE" ]] || return 1
    awk '
        /^\[database\]/ { in_db = 1; next }
        /^\[/           { in_db = 0 }
        in_db && /^password[[:space:]]*=/ {
            sub(/^password[[:space:]]*=[[:space:]]*"/, "")
            sub(/"[[:space:]]*$/, "")
            print
            exit
        }
    ' "$CONFIG_FILE"
}

# --- steps ------------------------------------------------------------------

ensure_postgres() {
    if command -v psql >/dev/null 2>&1; then
        if ! pg_isready -q 2>/dev/null; then
            log "Postgres installed but not running, starting"
            systemctl start postgresql
        else
            log "Postgres present and accepting connections"
        fi
        return 0
    fi

    if ! have_apt; then
        err "Postgres not installed and apt is unavailable. Install postgres manually and re-run."
        exit 1
    fi

    if ! confirm "Postgres is not installed. Install postgresql via apt?"; then
        err "Cannot continue without postgres."
        exit 1
    fi

    apt_install postgresql
    systemctl enable --now postgresql
}

# Returns 0 if 'sudo -u postgres psql' works (default Debian peer auth).
probe_superuser() {
    sudo -u postgres psql -tAc 'SELECT 1' >/dev/null 2>&1
}

ensure_pgvector_available() {
    local available
    available=$(psql_super -tAc "SELECT 1 FROM pg_available_extensions WHERE name='vector'" 2>/dev/null || true)
    if [[ "$available" == "1" ]]; then
        log "pgvector available"
        return 0
    fi

    if ! have_apt; then
        err "pgvector not available and apt is unavailable. Install postgresql-<version>-pgvector manually and re-run."
        exit 1
    fi

    local pgver
    pgver=$(psql_super -tAc "SHOW server_version_num" 2>/dev/null | awk '{print substr($0, 1, length($0)-4)}')
    if [[ -z "$pgver" ]]; then
        err "Could not determine postgres major version."
        exit 1
    fi

    if ! confirm "pgvector is not available. Install postgresql-${pgver}-pgvector via apt?"; then
        err "Cannot continue without pgvector."
        exit 1
    fi

    apt_install "postgresql-${pgver}-pgvector"
}

ensure_admin_role() {
    local exists
    exists=$(psql_super -tAc "SELECT 1 FROM pg_roles WHERE rolname='$DB_ADMIN_USER'" 2>/dev/null || true)
    if [[ "$exists" == "1" ]]; then
        log "Admin role $DB_ADMIN_USER exists, leaving password untouched"
        return 0
    fi

    local pw
    if [[ $ASSUME_YES -eq 1 ]]; then
        pw=$(openssl rand -base64 32 | tr -d '\n')
        GENERATED_ADMIN_PASSWORD="$pw"
    else
        local p1 p2
        while :; do
            read -rsp "Set password for $DB_ADMIN_USER: " p1; echo
            read -rsp "Confirm password: " p2; echo
            if [[ -z "$p1" ]]; then
                err "Empty password not allowed."
                continue
            fi
            if [[ "$p1" != "$p2" ]]; then
                err "Passwords do not match."
                continue
            fi
            pw="$p1"
            break
        done
    fi

    psql_super -c "CREATE ROLE \"$DB_ADMIN_USER\" LOGIN PASSWORD $(sql_quote "$pw")" >/dev/null
    log "Created admin role $DB_ADMIN_USER"
}

ensure_database() {
    local exists
    exists=$(psql_super -tAc "SELECT 1 FROM pg_database WHERE datname='$DB_NAME'" 2>/dev/null || true)
    if [[ "$exists" == "1" ]]; then
        log "Database $DB_NAME exists"
        return 0
    fi

    psql_super -c "CREATE DATABASE \"$DB_NAME\" OWNER \"$DB_ADMIN_USER\"" >/dev/null
    log "Created database $DB_NAME owned by $DB_ADMIN_USER"
}

ensure_pgvector_in_db() {
    psql_super -d "$DB_NAME" -c "CREATE EXTENSION IF NOT EXISTS vector" >/dev/null
    log "pgvector enabled in $DB_NAME"
}

# Triggered when we cannot reach postgres as superuser via 'sudo -u postgres'.
# The user runs the SQL manually as their own superuser, then we verify and
# continue using poltergeist_admin credentials.
external_postgres_setup() {
    if [[ $ASSUME_YES -eq 1 ]]; then
        err "Cannot use -y when postgres is not reachable as superuser via 'sudo -u postgres'."
        err "Run without -y so you can complete external postgres setup interactively."
        exit 1
    fi

    cat >&2 <<EOF

------------------------------------------------------------
Postgres is installed but the installer cannot connect as superuser via
'sudo -u postgres psql'. This is expected if postgres was installed
outside of apt or auth is configured differently.

Run the following as your postgres superuser, then return here:

    CREATE ROLE poltergeist_admin LOGIN PASSWORD '<your-password>' CREATEROLE;
    CREATE DATABASE poltergeist OWNER poltergeist_admin;
    \\c poltergeist
    CREATE EXTENSION IF NOT EXISTS vector;

The installer will use poltergeist_admin (with CREATEROLE) to create the
runtime app role itself.
------------------------------------------------------------

EOF
    read -rp "Press Enter when done, or Ctrl+C to abort: " _

    while :; do
        local pw
        read -rsp "Password for $DB_ADMIN_USER: " pw; echo
        if [[ -z "$pw" ]]; then
            err "Empty password not allowed."
            continue
        fi

        if ! PGPASSWORD="$pw" psql -h "$DB_HOST" -p "$DB_PORT" \
                -U "$DB_ADMIN_USER" -d "$DB_NAME" -tAc 'SELECT 1' >/dev/null 2>&1; then
            err "Could not connect as $DB_ADMIN_USER to $DB_NAME at $DB_HOST:$DB_PORT."
            err "Check password, role exists, database exists, and pg_hba allows TCP login."
            continue
        fi

        local has_vector
        has_vector=$(PGPASSWORD="$pw" psql -h "$DB_HOST" -p "$DB_PORT" \
            -U "$DB_ADMIN_USER" -d "$DB_NAME" -tAc \
            "SELECT 1 FROM pg_extension WHERE extname='vector'" 2>/dev/null || true)
        if [[ "$has_vector" != "1" ]]; then
            err "pgvector is not enabled in $DB_NAME. Run 'CREATE EXTENSION vector;' as a superuser inside $DB_NAME."
            continue
        fi

        ADMIN_PW="$pw"
        break
    done

    USE_SUPERUSER=0
    log "Verified admin connection to $DB_NAME at $DB_HOST:$DB_PORT"
}

ensure_service_user() {
    if id -u "$SERVICE_USER" >/dev/null 2>&1; then
        log "Service user $SERVICE_USER exists"
        return 0
    fi
    useradd --system --create-home --home-dir "$SERVICE_HOME" \
            --shell /usr/sbin/nologin --user-group "$SERVICE_USER"
    log "Created service user $SERVICE_USER (home $SERVICE_HOME)"
}

# Sets APP_PASSWORD (existing from config, or freshly generated).
ensure_app_role() {
    local existing_pw
    existing_pw=$(read_existing_app_password || true)

    local role_exists
    role_exists=$(psql_priv -tAc "SELECT 1 FROM pg_roles WHERE rolname='$DB_APP_USER'" 2>/dev/null || true)

    if [[ "$role_exists" == "1" && -n "$existing_pw" ]]; then
        APP_PASSWORD="$existing_pw"
        log "App role $DB_APP_USER exists, password preserved from existing config"
        return 0
    fi

    APP_PASSWORD=$(openssl rand -base64 32 | tr -d '\n')
    local q
    q=$(sql_quote "$APP_PASSWORD")

    if [[ "$role_exists" == "1" ]]; then
        warn "App role $DB_APP_USER exists but config is missing or unreadable, rotating password"
        psql_priv -c "ALTER ROLE \"$DB_APP_USER\" WITH PASSWORD $q" >/dev/null
    else
        psql_priv -c "CREATE ROLE \"$DB_APP_USER\" LOGIN PASSWORD $q" >/dev/null
        psql_priv -c "GRANT CONNECT ON DATABASE \"$DB_NAME\" TO \"$DB_APP_USER\"" >/dev/null
        log "Created app role $DB_APP_USER"
    fi
}

write_config() {
    install -d -m 0755 -o root -g root "$CONFIG_DIR"

    umask 0077
    cat > "$CONFIG_FILE" <<EOF
[database]
host = "$DB_HOST"
port = $DB_PORT
user = "$DB_APP_USER"
password = "$APP_PASSWORD"
name = "$DB_NAME"

[llama]
base_url = "$LLAMA_DEFAULT_URL"
EOF

    chown "root:$SERVICE_GROUP" "$CONFIG_FILE"
    chmod 0640 "$CONFIG_FILE"
    log "Wrote $CONFIG_FILE (root:$SERVICE_GROUP, 0640)"
}

install_service_file() {
    if [[ ! -f "$SERVICE_FILE_SRC" ]]; then
        err "Service template not found at $SERVICE_FILE_SRC"
        exit 1
    fi
    install -m 0644 -o root -g root "$SERVICE_FILE_SRC" "$SERVICE_FILE_DST"
    systemctl daemon-reload
    log "Installed systemd unit at $SERVICE_FILE_DST (not enabled, not started)"
}

# --- main -------------------------------------------------------------------

main() {
    log "Starting poltergeist installer"
    ensure_postgres

    if probe_superuser; then
        USE_SUPERUSER=1
        ensure_pgvector_available
        ensure_admin_role
        ensure_database
        ensure_pgvector_in_db
    else
        external_postgres_setup
    fi

    ensure_service_user
    ensure_app_role
    write_config
    install_service_file
    log "Done."

    if [[ -n "$GENERATED_ADMIN_PASSWORD" ]]; then
        echo "POLTERGEIST_ADMIN_USER=$DB_ADMIN_USER"
        echo "POLTERGEIST_ADMIN_PASSWORD=$GENERATED_ADMIN_PASSWORD"
    fi
}

main

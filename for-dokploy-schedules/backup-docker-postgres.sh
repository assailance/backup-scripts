#!/usr/bin/env bash

set +x
set -Eeuo pipefail
umask 077

# Environment. Uncomment and fill in only the values missing from the job.
# TELEGRAM_BOT_TOKEN="$(< /run/secrets/telegram_bot_token)"
# TELEGRAM_CHAT_ID='...'
# AGE_PUBLIC_KEY='age1...'
export -n TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID AGE_PUBLIC_KEY

# Global constants
readonly TOOLS_IMAGE="local/dokploy-backup-tools:1"
readonly MAX_BYTES=$((50 * 1024 * 1024))
BACKUP_PATH=""

# ANSI color codes
readonly COLOR_RESET="\033[0m"
readonly COLOR_INFO="\033[0;36m"
readonly COLOR_SUCCESS="\033[0;32m"
readonly COLOR_ERROR="\033[0;31m"

# Logging functions
log() {
  local level="$1" color="$2" message="$3"
  printf '%b[%s] [%s] %s%b\n' "$color" "$(date '+%Y-%m-%d %H:%M:%S')" \
    "$level" "$message" "$COLOR_RESET" >&2
}

info()    { log INFO    "$COLOR_INFO"    "$1"; }
success() { log SUCCESS "$COLOR_SUCCESS" "$1"; }
error()   { log ERROR   "$COLOR_ERROR"   "$1"; }

# Error handling & cleanup
on_error() {
  local code=$?
  error "Script failed with exit code ${code}"
  exit "$code"
}

cleanup() {
  if [[ -n "$BACKUP_PATH" ]]; then
    rm -f -- "$BACKUP_PATH"
  fi
}

trap on_error ERR
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Use local age and jq, or the prebuilt tools image on the same Docker host.
run_tool() {
  if command -v "$1" > /dev/null; then
    "$@"
  else
    docker run --rm -i --pull=never --network none --read-only \
      --log-driver none "$TOOLS_IMAGE" "$@"
  fi
}

# Environment & validation
validate_env() {
  local name

  for name in TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID AGE_PUBLIC_KEY; do
    if [[ -z "${!name:-}" ]]; then
      error "Environment variable $name is not set"
      exit 1
    fi
  done

  if [[ ! "$TELEGRAM_BOT_TOKEN" =~ ^[0-9]+:[a-zA-Z0-9_-]+$ ]]; then
    error "Invalid Telegram bot token format"
    exit 1
  fi
  if [[ ! "$TELEGRAM_CHAT_ID" =~ ^-?[0-9]+$ ]]; then
    error "Invalid Telegram chat ID"
    exit 1
  fi
  if [[ ! "$AGE_PUBLIC_KEY" =~ ^age1[a-z0-9]+$ ]]; then
    error "AGE_PUBLIC_KEY must be an age public key"
    exit 1
  fi

  for name in docker curl mktemp head stat numfmt gzip; do
    if ! command -v "$name" > /dev/null; then
      error "Required command not found: $name"
      exit 1
    fi
  done

  for name in age jq; do
    if ! command -v "$name" > /dev/null && ! docker image inspect "$TOOLS_IMAGE" > /dev/null 2>&1; then
      error "Install $name or build $TOOLS_IMAGE on this Docker host"
      exit 1
    fi
  done
}

validate_args() {
  if [[ $# -ne 3 || -z "$1" || -z "$2" || -z "$3" ]]; then
    error "Usage: main <container|swarm:service> <db_name> <db_user>"
    exit 1
  fi

  CONTAINER_NAME="$1"
  DATABASE_NAME="$2"
  POSTGRES_USER="$3"

  # Swarm replaces the task name on redeploy. Never guess between replicas.
  if [[ "$1" == swarm:* ]]; then
    CONTAINER_NAME="$(docker ps --filter status=running \
      --filter "label=com.docker.swarm.service.name=${1#swarm:}" --format '{{.Names}}')"
    if [[ -z "$CONTAINER_NAME" || "$CONTAINER_NAME" == *$'\n'* ]]; then
      error "Expected exactly one running local container for $1"
      exit 1
    fi
  fi

  if [[ ! "$CONTAINER_NAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] ||
     [[ "$(docker container inspect -f '{{.State.Running}}' "$CONTAINER_NAME")" != true ]]; then
    error "Docker container does not exist or is not running: $CONTAINER_NAME"
    exit 1
  fi
}

# Creating backup
create_backup() {
  info "Creating and encrypting PostgreSQL dump from ${CONTAINER_NAME}..."

  # 1. pg_dump: back up one database.
  docker exec "$CONTAINER_NAME" \
    pg_dump --no-password --username="$POSTGRES_USER" --dbname="$DATABASE_NAME" |
    gzip -c

  # 2. pg_dumpall: back up all databases, roles and tablespaces.
  # docker exec "$CONTAINER_NAME" \
  #   pg_dumpall --no-password --username="$POSTGRES_USER" -l "$DATABASE_NAME" |
  #   gzip -9c

  # 3. pg_dumpall: drop matching objects before recreating them during restore.
  # docker exec "$CONTAINER_NAME" \
  #   pg_dumpall --clean --if-exists --no-password \
  #     --username="$POSTGRES_USER" -l "$DATABASE_NAME" |
  #   gzip -9c
}

# Encrypt before writing to disk. Read one extra byte to detect oversized files.
encrypt_backup() {
  local code=0
  BACKUP_PATH="$(mktemp /tmp/dokploy-backup.XXXXXXXXXX)"

  create_backup | run_tool age --encrypt -r "$AGE_PUBLIC_KEY" |
    head -c "$((MAX_BYTES + 1))" > "$BACKUP_PATH" || code=$?

  BACKUP_BYTES="$(stat -c %s "$BACKUP_PATH")"
  if (( BACKUP_BYTES > MAX_BYTES )); then
    error "Encrypted backup exceeds the Telegram Bot API limit of 50 MB"
    exit 1
  fi
  if (( code != 0 || BACKUP_BYTES == 0 )); then
    error "Backup creation or encryption failed. Nothing was sent."
    exit 1
  fi
}

# Sending notification
send_backup() {
  local timestamp archive_name size caption database_html

  timestamp="$(date '+%Y-%m-%d_%H-%M-%S')"
  archive_name="${CONTAINER_NAME}_${timestamp}.sql.gz.age"
  size="$(numfmt --to=iec-i --suffix=B "$BACKUP_BYTES")"
  database_html="$(run_tool jq -nr --arg db "$DATABASE_NAME" '$db | @html')"
  caption="$(cat <<EOF
🟢 Резервная копия <b>базы данных</b> создана и зашифрована.
≡≡≡≡≡≡≡≡≡≡≡≡≡≡≡
Контейнер: <b>${CONTAINER_NAME}</b>
База данных: <b>${database_html}</b>
Итоговый размер: <b>${size}</b>
EOF
)"

  info "Sending encrypted backup to Telegram..."

  # Supply the URL on stdin to keep the bot token out of curl's arguments.
  if ! curl --disable --silent --show-error --fail --connect-timeout 15 --max-time 600 \
    --form-string "chat_id=$TELEGRAM_CHAT_ID" \
    --form "document=@${BACKUP_PATH};filename=${archive_name}" \
    --form-string "caption=$caption" \
    --form-string "parse_mode=HTML" \
    --config - <<< "url = \"https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendDocument\"" |
    run_tool jq -e '.ok == true' > /dev/null
  then
    error "Telegram did not confirm the upload"
    exit 1
  fi

  success "Encrypted backup sent successfully!"
}

main() {
  info "PostgreSQL backup script started..."

  validate_env
  validate_args "$@"
  encrypt_backup
  send_backup

  success "PostgreSQL backup finished successfully!"
}

# ================
# ===== MAIN =====
# ================

main swarm:example-postgres example-db example-user

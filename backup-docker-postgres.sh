#!/usr/bin/env bash

set +x
set -Eeuo pipefail
umask 077

# Global constants
ENV_FILE="$(dirname "$0")/.env"
ENV_TEMP_FILE=""
BACKUP_DIR=""
BACKUP_PATH=""

export -n TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID AGE_PUBLIC_KEY

# ANSI color codes
readonly COLOR_RESET="\033[0m"
readonly COLOR_INFO="\033[0;36m"
readonly COLOR_SUCCESS="\033[0;32m"
readonly COLOR_WARN="\033[0;33m"
readonly COLOR_ERROR="\033[0;31m"

# Logging functions
log() {
  local level="$1"
  local color="$2"
  local message="$3"
  local timestamp

  timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
  echo -e "${color}[${timestamp}] [$level] ${message}${COLOR_RESET}" >&2
}

info()    { log INFO    "$COLOR_INFO"    "$1"; }
success() { log SUCCESS "$COLOR_SUCCESS" "$1"; }
wrong()   { log WRONG   "$COLOR_ERROR"   "$1"; }
error()   { log ERROR   "$COLOR_ERROR"   "$1"; }

# Interactive functions
input() { read -rp "$(echo -e "${COLOR_WARN}${1}${COLOR_RESET}")" "$2"; }

# Error handler
on_error() {
  local code=$?
  error "Script failed with exit code ${code}"
  exit "$code"
}

trap on_error ERR
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Environments & validation
create_env() {
  local token chat_id response
  local vars=()

  if [[ -z "${TELEGRAM_BOT_TOKEN:-}" ]]; then
    vars+=(TELEGRAM_BOT_TOKEN)
  fi

  if [[ -z "${TELEGRAM_CHAT_ID:-}" ]]; then
    vars+=(TELEGRAM_CHAT_ID)
  fi

  while true; do
    token="${TELEGRAM_BOT_TOKEN:-}"
    chat_id="${TELEGRAM_CHAT_ID:-}"

    # Get bot token
    while [[ -z "$token" ]]; do
      input "Enter the bot token: " token

      if [[ -z "$token" ]]; then
        wrong "Bot token cannot be empty!"
      elif [[ ! "$token" =~ ^[0-9]+:[a-zA-Z0-9_-]{35}$ ]]; then
        wrong "Invalid bot token format!"
        token=""
      fi
    done

    # Get chat ID
    while [[ -z "$chat_id" ]]; do
      input "Enter the chat ID: " chat_id

      if [[ -z "$chat_id" ]]; then
        wrong "Chat ID cannot be empty!"
      elif [[ ! "$chat_id" =~ ^-?[0-9]+$ ]]; then
        wrong "Invalid chat ID format!"
        chat_id=""
      fi
    done

    # Validate bot token and chat ID
    info "Checking Telegram bot..."
    response="$(curl -q -sS -o /dev/null -w "%{http_code}" -X POST \
      --connect-timeout 10 \
      --max-time 120 \
      -d chat_id="${chat_id}" \
      -d text="Hi, it's a test message for the PostgreSQL backup script!" \
      --config - <<< "url = \"https://api.telegram.org/bot${token}/sendMessage\""
    )"

    if [[ "$response" -ne 200 ]]; then
      wrong "Invalid bot token, chat ID, or Telegram API error!"
    else
      success "Bot token and chat ID are valid."
      break
    fi
  done

  TELEGRAM_BOT_TOKEN="$token"
  TELEGRAM_CHAT_ID="$chat_id"

  # Get age public key
  if [[ -z "${AGE_PUBLIC_KEY:-}" ]]; then
    input "Enter the age public key (optional): " AGE_PUBLIC_KEY || true
    vars+=(AGE_PUBLIC_KEY)
    validate_env
  fi

  save_env "${vars[@]}"
}

save_env() {
  local name line

  ENV_TEMP_FILE="$(mktemp "${ENV_FILE}.XXXXXXXX")"

  # Keep existing settings and save only the values entered by the user
  if [[ -f "$ENV_FILE" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      for name in "$@"; do
        if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?$name[[:space:]]*= ]]; then
          continue 2
        fi
      done
      printf '%s\n' "$line"
    done < "$ENV_FILE" > "$ENV_TEMP_FILE"
  fi

  for name in "$@"; do
    printf '%s=%s\n' "$name" "${!name}" >> "$ENV_TEMP_FILE"
  done

  mv "$ENV_TEMP_FILE" "$ENV_FILE"
  ENV_TEMP_FILE=""
  success ".env file successfully saved!"
}

load_env() {
  local line name value

  if [[ -f "$ENV_FILE" ]]; then
    while read -r line || [[ -n "$line" ]]; do
      if [[ "$line" =~ ^(export[[:space:]]+)?(TELEGRAM_BOT_TOKEN|TELEGRAM_CHAT_ID|AGE_PUBLIC_KEY)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
        name="${BASH_REMATCH[2]}"
        value="${BASH_REMATCH[3]%$'\r'}"
        value="${value%%[[:space:]]#*}"

        if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then
          value="${value:1:-1}"
        fi

        if [[ ! -v "$name" ]]; then
          printf -v "$name" '%s' "$value"
        fi
      fi
    done < "$ENV_FILE"
  fi

  validate_env

  if [[ -z "${TELEGRAM_BOT_TOKEN:-}" || -z "${TELEGRAM_CHAT_ID:-}" ]]; then
    create_env
  fi
}

validate_env() {
  if [[ -n "${TELEGRAM_BOT_TOKEN:-}" && ! "$TELEGRAM_BOT_TOKEN" =~ ^[0-9]+:[a-zA-Z0-9_-]+$ ]]; then
    error "Invalid bot token format!"
    exit 1
  fi

  if [[ -n "${TELEGRAM_CHAT_ID:-}" && ! "$TELEGRAM_CHAT_ID" =~ ^-?[0-9]+$ ]]; then
    error "Invalid chat ID format!"
    exit 1
  fi

  if [[ -n "${AGE_PUBLIC_KEY:-}" ]]; then
    if ! command -v age > /dev/null; then
      error "Install age to encrypt backups"
      exit 1
    fi

    if [[ ! "$AGE_PUBLIC_KEY" =~ ^age1[a-z0-9]+$ ]] ||
      ! age -r "$AGE_PUBLIC_KEY" < /dev/null > /dev/null; then
      error "Invalid age public key!"
      exit 1
    fi
  fi
}

validate_args() {
  if [[ $# -ne 3 ]]; then
    error "Usage: $0 <postgres_container> <db_name> <db_user>"
    exit 1
  fi

  CONTAINER_NAME="$1"
  DATABASE_NAME="$2"
  POSTGRES_USER="$3"

  if ! docker container inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2> /dev/null | grep -q true; then
    error "Docker container does not exist or is not running: $CONTAINER_NAME"
    exit 1
  fi
}

# Creating & cleanup backup
encrypt_backup() {
  if [[ -n "${AGE_PUBLIC_KEY:-}" ]]; then
    info "Encrypting backup..."
    age -r "$AGE_PUBLIC_KEY"
  else
    cat
  fi
}

create_backup() {
  local timestamp dump_name

  timestamp="$(date '+%Y-%m-%d_%H-%M-%S')"
  dump_name="${CONTAINER_NAME}_${timestamp}.sql${AGE_PUBLIC_KEY:+.age}"
  BACKUP_PATH="${BACKUP_DIR}/${dump_name}"

  info "Creating PostgreSQL dump from container ${CONTAINER_NAME}..."

  # 1. pg_dump: back up one database.
  if ! docker exec "$CONTAINER_NAME" \
    pg_dump --no-password -U "$POSTGRES_USER" "$DATABASE_NAME" | encrypt_backup > "$BACKUP_PATH"
  then
    error "PostgreSQL dump failed"
    return 1
  fi

  # 2. pg_dumpall: back up all databases, roles and tablespaces.
  # if ! docker exec "$CONTAINER_NAME" \
  #   pg_dumpall --no-password -U "$POSTGRES_USER" -l "$DATABASE_NAME" | encrypt_backup > "$BACKUP_PATH"
  # then
  #   error "PostgreSQL dump failed"
  #   return 1
  # fi

  # 3. pg_dumpall: drop matching objects before recreating them during restore.
  # if ! docker exec "$CONTAINER_NAME" \
  #   pg_dumpall --clean --if-exists --no-password \
  #     -U "$POSTGRES_USER" -l "$DATABASE_NAME" | encrypt_backup > "$BACKUP_PATH"
  # then
  #   error "PostgreSQL dump failed"
  #   return 1
  # fi

  success "Dump successfully completed: $BACKUP_PATH"
}

cleanup() {
  if [[ -n "$ENV_TEMP_FILE" ]]; then
    rm -f -- "$ENV_TEMP_FILE"
  fi

  if [[ -n "$BACKUP_PATH" ]]; then
    rm -f -- "$BACKUP_PATH"
    info "Temporary file removed"
  fi

  if [[ -n "$BACKUP_DIR" ]]; then
    rmdir -- "$BACKUP_DIR"
  fi
}

# Sending notification
send_backup() {
  local backup_path="$1"
  local size caption response curl_code=0

  size="$(du -h "$backup_path" | cut -f1)"
  info "Backup size: $size"

  info "Sending backup to Telegram..."

  caption="$(cat <<EOF
🟢 <b>PostgreSQL database</b> backup completed <b>successfully</b>.
≡≡≡≡≡≡≡≡≡≡≡≡≡≡≡
Container: <b>${CONTAINER_NAME}</b>
Database: <b>${DATABASE_NAME}</b>
Backup size: <b>${size}</b>
EOF
)"

  response="$(
    curl -q -sS -o /dev/null -w "%{http_code}" \
      --connect-timeout 10 \
      --max-time 120 \
      -X POST \
      --form-string "chat_id=$TELEGRAM_CHAT_ID" \
      -F "document=@\"$backup_path\"" \
      --form-string "caption=$caption" \
      --form-string "parse_mode=HTML" \
      --config - <<< "url = \"https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendDocument\""
  )" || curl_code=$?

  if [[ "$curl_code" -eq 0 && "$response" == "200" ]]; then
    success "Backup sent successfully!"
    return 0
  fi

  # Error handling
  if [[ "$curl_code" -eq 28 ]]; then
    error "Telegram request timed out"
  else
    error "Failed to send backup to Telegram (HTTP ${response:-unknown})"
  fi

  return 1
}

main() {
  info "PostgreSQL backup script started..."

  validate_args "$@"
  load_env

  info "Database to backup: $DATABASE_NAME"

  BACKUP_DIR="$(mktemp -d)"
  create_backup
  send_backup "$BACKUP_PATH"

  success "PostgreSQL backup finished successfully!"
}

main "$@"

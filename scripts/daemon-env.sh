#!/usr/bin/env bash
set -euo pipefail

RESOLVED_KEYS=()
RESOLVED_VALS=()

trim_ws() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Parse DAEMON_ENV entries into RESOLVED_KEYS / RESOLVED_VALS (Bash 3.2+ / set -u safe).
resolve_daemon_env() {
  local raw="${DAEMON_ENV:-}"
  local line trimmed name val raw_val

  RESOLVED_KEYS=()
  RESOLVED_VALS=()
  [ -z "$raw" ] && return 0

  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    trimmed="$(trim_ws "$line")"
    if [ -z "$trimmed" ] || [[ $trimmed == \#* ]]; then
      continue
    fi

    if [[ $line == *=* ]]; then
      name="$(trim_ws "${line%%=*}")"
      val="${line#*=}"
    else
      name="$trimmed"
      if ! printenv "$name" >/dev/null 2>&1; then
        echo "::warning ::Skipping daemon-env variable '$name': not set in step environment"
        continue
      fi
      # Append sentinel so a trailing newline inside the env value is preserved for validation.
      raw_val="$(printenv "$name" && printf x)"
      val="${raw_val%x}"
      val="${val%$'\n'}"
    fi

    if [[ ! $name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
      echo "::error ::Invalid environment variable name in daemon-env: '$name'" >&2
      return 1
    fi
    if [[ $val == *$'\n'* || $val == *$'\r'* ]]; then
      echo "::error ::Invalid value for daemon-env variable '$name': newline characters are not allowed" >&2
      return 1
    fi

    RESOLVED_KEYS+=("$name")
    RESOLVED_VALS+=("$val")
  done <<<"$raw"
}

format_systemd_env_file() {
  local n="${#RESOLVED_KEYS[@]}" i=0 v
  while [ "$i" -lt "$n" ]; do
    v="${RESOLVED_VALS[$i]}"
    v="${v//\\/\\\\}"
    v="${v//\"/\\\"}"
    v="${v//\`/\\\`}"
    v="${v//\$/\\\$}"
    printf '%s="%s"\n' "${RESOLVED_KEYS[$i]}" "$v"
    i=$((i + 1))
  done
}

configure_linux_systemd() {
  local dropin_dir="/etc/systemd/system/nix-daemon.service.d"
  local env_file="${dropin_dir}/action.env"
  if [ ! -d /run/systemd/system ] || ! systemctl cat nix-daemon.service >/dev/null 2>&1; then
    echo "::warning ::Skipping systemd daemon-env configuration: systemd or nix-daemon.service not found"
    return 0
  fi

  sudo install -d -m 0755 "$dropin_dir"
  # Write secrets to a fresh mktemp file (0600) and atomically replace any existing file.
  format_systemd_env_file | sudo sh -c '
    tmp=$(mktemp "$1/.action.env.XXXXXX") && trap '\''rm -f "$tmp"'\'' EXIT &&
    cat > "$tmp" && chmod 0600 "$tmp" && mv -f "$tmp" "$2"
  ' _ "$dropin_dir" "$env_file"
  printf '[Service]\nEnvironmentFile=%s\n' "$env_file" | sudo tee "${dropin_dir}/action-env.conf" >/dev/null
  sudo systemctl daemon-reload
  sudo systemctl try-restart nix-daemon.service
}

configure_darwin_launchd() {
  local plist="/Library/LaunchDaemons/org.nixos.nix-daemon.plist"
  local target="system/org.nixos.nix-daemon"
  local n="${#RESOLVED_KEYS[@]}" i=0 key bootstrapped=false

  if [ ! -e "$plist" ]; then
    echo "::warning ::Skipping launchd daemon-env configuration: $plist not found"
    return 0
  fi

  sudo chmod 0600 "$plist"
  if ! sudo /usr/bin/plutil -extract EnvironmentVariables raw -o /dev/null "$plist" >/dev/null 2>&1; then
    sudo /usr/bin/plutil -insert EnvironmentVariables -xml '<dict/>' "$plist" || { sudo chmod 0600 "$plist" || true; return 1; }
  fi
  while [ "$i" -lt "$n" ]; do
    key="${RESOLVED_KEYS[$i]}"
    sudo /usr/bin/plutil -remove "EnvironmentVariables.${key}" "$plist" >/dev/null 2>&1 || true
    sudo /usr/bin/plutil -insert "EnvironmentVariables.${key}" -string "${RESOLVED_VALS[$i]}" "$plist" || { sudo chmod 0600 "$plist" || true; return 1; }
    i=$((i + 1))
  done
  sudo chmod 0600 "$plist"

  sudo launchctl print "$target" >/dev/null 2>&1 || return 0
  local unloaded=false
  for _ in {1..50}; do
    sudo launchctl bootout "$target" >/dev/null 2>&1 || true
    if ! sudo launchctl print "$target" >/dev/null 2>&1; then
      unloaded=true
      break
    fi
    sleep 0.5
  done
  if ! "$unloaded"; then
    echo "::error ::Timed out waiting for launchd service $target to unload" >&2
    return 1
  fi
  sudo rm -f /var/run/nix-daemon.socket

  for _ in {1..10}; do
    if sudo launchctl bootstrap system "$plist" >/dev/null 2>&1; then
      bootstrapped=true
      break
    fi
    sleep 0.5
  done
  "$bootstrapped" || sudo launchctl bootstrap system "$plist"
  sudo launchctl kickstart -k "$target"
}

spawn_daemon_and_wait() {
  local daemon_bin="$1"
  local n="${#RESOLVED_KEYS[@]}" i=0 daemon_pid
  local cmd=(sudo)

  if [ "$n" -gt 0 ]; then
    cmd+=(env)
    while [ "$i" -lt "$n" ]; do
      cmd+=("${RESOLVED_KEYS[$i]}=${RESOLVED_VALS[$i]}")
      i=$((i + 1))
    done
  fi
  cmd+=("$daemon_bin")

  "${cmd[@]}" &
  daemon_pid=$!

  for _ in {1..300}; do
    if [ -S /nix/var/nix/daemon-socket/socket ]; then
      echo "nix-daemon is ready"
      return 0
    fi
    if ! kill -0 "$daemon_pid" 2>/dev/null; then
      echo "::error ::nix-daemon exited unexpectedly before creating socket" >&2
      return 1
    fi
    sleep 0.1
  done

  echo "::error ::nix-daemon socket not available after 30 seconds" >&2
  return 1
}

main() {
  local mode="${1:-}"
  resolve_daemon_env

  case "$mode" in
    configure-init)
      [ "${#RESOLVED_KEYS[@]}" -eq 0 ] && return 0
      case "${2:-}" in
        linux) configure_linux_systemd ;;
        darwin) configure_darwin_launchd ;;
        *) echo "::error ::Unsupported OS for configure-init: '${2:-}'" >&2; exit 1 ;;
      esac
      ;;
    spawn-daemon)
      [ -n "${2:-}" ] || { echo "::error ::Missing daemon binary path" >&2; exit 1; }
      spawn_daemon_and_wait "$2"
      ;;
    *)
      echo "::error ::Unknown daemon-env mode: '$mode'" >&2
      exit 1
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi

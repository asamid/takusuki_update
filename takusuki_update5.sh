#!/usr/bin/env bash
# Purpose: Interactive and non-interactive, reproducible, fail-closed Misskey operations.
# Author: asami / Takusuki operations (implementation prepared with Codex)
# Version: 5.1.3
# Changelog: v5.1 adds Node.js engine enforcement and version-aware systemd
# startup management for Misskey 2026.11.0 and later.
# Safety design: preflight and patch checks run before downtime; required failures stop the update.
# Patch/asset source: verified bundle from the versioned GitHub release.
# Expected environment: systemd deployment, official misskey-dev/misskey Git remote, Node/Corepack/pnpm.

set -Eeuo pipefail
umask 077

readonly UPDATER_VERSION='5.1.3'
readonly START_MJS_VERSION='2026.11.0'
readonly DEFAULT_BUNDLE_URL="https://github.com/asamid/takusuki_update/releases/download/v${UPDATER_VERSION}/takusuki-update5-bundle.zip"
readonly DEFAULT_BUNDLE_SHA_URL="${DEFAULT_BUNDLE_URL}.sha256"

MODE=''
UPDATE_FLAVOR='patched'
TARGET_VALUE=''
CHECK_ONLY=0
PATCH_ONLY=0
ADVANCED=0
ASSUME_YES=0
BACKUP_CONFIRMED=0
INTERACTIVE=0
ALLOW_DOWNGRADE=0
ROLLBACK_ID=''
BUNDLE_FILE_OVERRIDE=''
BUNDLE_SHA_FILE_OVERRIDE=''
DB_NAME_OVERRIDE=''
MIGRATION_STARTED=0
TMP_WORKTREE=''
TMP_BUNDLE=''
DB_PARTIAL=''
LOG_FILE=''
TARGET_COMMIT=''
TARGET_LABEL=''
CURRENT_STAGE='Initialization'
BACKUP_DIR=''
OLD_VERSION=''
OLD_COMMIT=''
UPDATE_STARTED_EPOCH=''
SERVICE_STOP_EPOCH=''
SERVICE_START_EPOCH=''
BUNDLE_RELEASE_ID=''
TARGET_PATCH_COUNT=0
BUNDLE_FORMAT_VERSION=''
BUNDLE_REFERENCE_VERSION=''
BUNDLE_REFERENCE_COMMIT=''
TARGET_COMPATIBILITY_STATUS=''
SOURCE_PATCH_COUNT=''
SOURCE_STATE=''
TARGET_NODE_ENGINE=''
TARGET_START_STYLE=''
SERVICE_START_STYLE=''
SERVICE_NODE_PATH=''
SYSTEMD_PLAN_ACTION='none'
SYSTEMD_PLAN_SUMMARY=''
SYSTEMD_MANAGED_DROPIN=''
SYSTEMD_DROPIN_CONTENT=''
declare -a SERVICE_EXEC_PREFIX=()
declare -a SERVICE_NODE_OPTIONS=()

# Values supplied by the invoking administrator take precedence over legacy
# environment files. This is required for isolated Staging instances that must
# not inherit the live service/source paths from /root/.misskey.env.
declare -A CALLER_ENV_OVERRIDES=()
for _env_name in MISSKEY_USER MISSKEY_DIR SERVICE_NAME LOG_DIR STATE_DIR BUNDLE_CACHE_DIR \
	DB_BACKUP_DIR BUNDLE_URL BUNDLE_SHA_URL MIN_FREE_KB REQUIRE_ENV_FILE \
	HEALTH_LOCAL_URL HEALTH_API_URL HEALTH_LAN_URL HEALTH_PUBLIC_URL POSTGRESQL_CONF \
	READINESS_ATTEMPTS READINESS_INTERVAL_SECONDS; do
	if [[ -v $_env_name ]]; then CALLER_ENV_OVERRIDES["$_env_name"]=${!_env_name}; fi
done
unset _env_name

restore_caller_env_overrides() {
	local name
	for name in "${!CALLER_ENV_OVERRIDES[@]}"; do printf -v "$name" '%s' "${CALLER_ENV_OVERRIDES[$name]}"; done
}

usage() {
	cat <<'USAGE'
Usage:
  takusuki_update5.sh                         Interactive menu (root)
  takusuki_update5.sh --stable [--check|--check-patches]
  takusuki_update5.sh --tag VERSION [--check|--check-patches]
  takusuki_update5.sh --vanilla --tag VERSION [--check]
  takusuki_update5.sh --master-reset [--check|--check-patches]
  takusuki_update5.sh --branch BRANCH --advanced [--check|--check-patches]
  takusuki_update5.sh --commit SHA1 --advanced [--check|--check-patches]
  takusuki_update5.sh --rollback [--rollback-id HISTORY_ID] [--yes]
  takusuki_update5.sh --db-backup [--yes]

Actual non-interactive operations require --yes and root. DB backup is optional
and independent; normal updates never start pg_dump.

Options:
  --stable             Latest stable YYYY.N.N release tag (default)
  --tag VERSION        Exact official stable release tag
  --vanilla            Install the exact official tag without Takusuki patches/assets
  --master-reset       Exact fetched origin/master (development code warning)
  --branch BRANCH      Official remote branch (advanced mode only)
  --commit SHA1        Exact official commit reachable from a fetched official ref
  --advanced           Permit branch and commit modes
  --check              Full read-only/preflight check; no stop/apply/build/migrate
  --check-patches      Resolve target and test the complete patch series only
  --rollback           List/select a safe v4/v5 update history and roll it back
  --rollback-id ID     Select one history directory basename
  --db-backup          Create and validate a PostgreSQL custom-format backup
  --db-name NAME       Advanced DB-backup-only database override (test/staging)
  --allow-downgrade    Permit CLI downgrade together with --yes
  --backup-confirmed   Deprecated compatibility no-op; backup is not required
  --bundle-file FILE   Verified local ZIP override (requires --advanced)
  --bundle-sha-file F  SHA-256 sidecar for --bundle-file (requires --advanced)
  --yes                Confirm the selected actual update
  --help               Show this help

Configuration environment:
  MISSKEY_USER, MISSKEY_DIR, SERVICE_NAME (auto-detected when unset)
  HEALTH_LOCAL_URL, HEALTH_LAN_URL, HEALTH_PUBLIC_URL, HEALTH_API_URL
  LOG_DIR, STATE_DIR, MIN_FREE_KB, POSTGRESQL_CONF, REQUIRE_ENV_FILE
  BUNDLE_URL, BUNDLE_SHA_URL, BUNDLE_CACHE_DIR, DB_BACKUP_DIR
USAGE
}

fail() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

step() {
	CURRENT_STAGE=$*
	printf '\n[%s] %s\n' "$(date --iso-8601=seconds)" "$*"
}

cleanup() {
	local rc=$?
	local service_state='UNKNOWN' migration_state='NOT STARTED'
	if [[ -n "$TMP_WORKTREE" && -d "$TMP_WORKTREE/tree" ]]; then
		as_misskey git -C "$MISSKEY_DIR" worktree remove --force "$TMP_WORKTREE/tree" >/dev/null 2>&1 || true
	fi
	if [[ -n "$TMP_WORKTREE" && -d "$TMP_WORKTREE" ]]; then
		rm -rf -- "$TMP_WORKTREE"
	fi
	if [[ -n "$TMP_BUNDLE" && -d "$TMP_BUNDLE" ]]; then
		rm -rf -- "$TMP_BUNDLE"
	fi
	if [[ -n "$DB_PARTIAL" ]]; then
		rm -f -- "$DB_PARTIAL" "$DB_PARTIAL.list" "$DB_PARTIAL.metadata"
	fi
	if (( rc != 0 )); then
		if [[ -n "${SERVICE_NAME:-}" ]] && command -v systemctl >/dev/null 2>&1; then
			service_state=$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)
			[[ -n "$service_state" ]] || service_state='UNKNOWN'
		fi
		if (( MIGRATION_STARTED == 1 )); then migration_state='STARTED'; fi
		printf '\n============================================================\n' >&2
		printf ' Operation failed / 処理に失敗しました\n' >&2
		printf '============================================================\n' >&2
		printf '失敗工程 / Stage : %s\nExit               : %d\nMisskey service    : %s\nMigration          : %s\n' \
			"$CURRENT_STAGE" "$rc" "$service_state" "$migration_state" >&2
		printf 'Fail-closed: no service start is attempted after an install/build/migration failure.\n' >&2
		if [[ -n "$BACKUP_DIR" ]]; then printf 'Rollback candidate: %s\n' "$BACKUP_DIR" >&2; fi
		if [[ -n "$LOG_FILE" ]]; then
			printf 'Log: %s\n' "$LOG_FILE" >&2
		fi
	fi
	exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

if (($# == 0)); then
	INTERACTIVE=1
	MODE='interactive'
fi

while (($# > 0)); do
	case "$1" in
		--stable)
			MODE='stable'
			TARGET_VALUE=''
			shift
			;;
		--tag)
			(($# >= 2)) || fail '--tag requires a value'
			MODE='tag'
			TARGET_VALUE=$2
			shift 2
			;;
		--vanilla)
			UPDATE_FLAVOR='vanilla'
			shift
			;;
		--master-reset)
			MODE='master'
			TARGET_VALUE='master'
			shift
			;;
		--branch)
			(($# >= 2)) || fail '--branch requires a value'
			MODE='branch'
			TARGET_VALUE=$2
			shift 2
			;;
		--commit)
			(($# >= 2)) || fail '--commit requires a value'
			MODE='commit'
			TARGET_VALUE=$2
			shift 2
			;;
		--advanced)
			ADVANCED=1
			shift
			;;
		--check)
			CHECK_ONLY=1
			shift
			;;
		--check-patches)
			CHECK_ONLY=1
			PATCH_ONLY=1
			shift
			;;
		--backup-confirmed)
			BACKUP_CONFIRMED=1
			shift
			;;
		--rollback)
			MODE='rollback'
			shift
			;;
		--rollback-id)
			(($# >= 2)) || fail '--rollback-id requires a value'
			ROLLBACK_ID=$2
			shift 2
			;;
		--db-backup)
			MODE='db-backup'
			shift
			;;
		--db-name)
			(($# >= 2)) || fail '--db-name requires a value'
			DB_NAME_OVERRIDE=$2
			shift 2
			;;
		--allow-downgrade)
			ALLOW_DOWNGRADE=1
			shift
			;;
		--bundle-file)
			(($# >= 2)) || fail '--bundle-file requires a value'
			BUNDLE_FILE_OVERRIDE=$2
			shift 2
			;;
		--bundle-sha-file)
			(($# >= 2)) || fail '--bundle-sha-file requires a value'
			BUNDLE_SHA_FILE_OVERRIDE=$2
			shift 2
			;;
		--yes)
			ASSUME_YES=1
			shift
			;;
		--help|-h)
			usage
			exit 0
			;;
		*)
			fail "unknown option: $1"
			;;
	esac
done

[[ -n "$MODE" ]] || fail 'one operation mode is required; use --help'
[[ "$UPDATE_FLAVOR" != 'vanilla' || "$MODE" == 'tag' ]] || fail '--vanilla requires --tag VERSION'
[[ "$UPDATE_FLAVOR" != 'vanilla' || "$PATCH_ONLY" == 0 ]] || fail '--check-patches does not apply to Vanilla mode; use --check'

[[ "$MODE" != 'branch' || "$ADVANCED" == 1 ]] || fail '--branch requires --advanced'
[[ "$MODE" != 'commit' || "$ADVANCED" == 1 ]] || fail '--commit requires --advanced'
if [[ -n "$BUNDLE_FILE_OVERRIDE" || -n "$BUNDLE_SHA_FILE_OVERRIDE" ]]; then
	(( ADVANCED == 1 )) || fail 'local bundle override requires --advanced'
	[[ -n "$BUNDLE_FILE_OVERRIDE" && -n "$BUNDLE_SHA_FILE_OVERRIDE" ]] || fail 'both local bundle files are required'
fi
if [[ "$MODE" == 'tag' ]]; then
	[[ "$TARGET_VALUE" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+$ ]] || fail 'tag must be a stable YYYY.N.N version'
fi
if [[ "$MODE" == 'commit' ]]; then
	[[ "$TARGET_VALUE" =~ ^[0-9a-f]{40}$ ]] || fail 'commit must be a full lowercase 40-character SHA-1'
fi
if [[ "$MODE" == 'rollback' || "$MODE" == 'db-backup' ]]; then
	(( CHECK_ONLY == 0 && PATCH_ONLY == 0 )) || fail '--check/--check-patches apply only to update modes'
	[[ -z "$BUNDLE_FILE_OVERRIDE" ]] || fail 'bundle override does not apply to rollback/DB backup'
fi
[[ -z "$ROLLBACK_ID" || "$MODE" == 'rollback' ]] || fail '--rollback-id requires --rollback'
if [[ -n "$DB_NAME_OVERRIDE" ]]; then
	[[ "$MODE" == 'db-backup' && "$ADVANCED" == 1 ]] || fail '--db-name requires --db-backup --advanced'
	[[ "$DB_NAME_OVERRIDE" =~ ^[A-Za-z0-9_.-]+$ ]] || fail 'invalid --db-name value'
fi

if [[ -r /root/.misskey.env && -z "${CALLER_ENV_OVERRIDES[MISSKEY_DIR]+set}${CALLER_ENV_OVERRIDES[SERVICE_NAME]+set}${CALLER_ENV_OVERRIDES[MISSKEY_USER]+set}" ]]; then
	# Trusted administrator-owned deployment environment; values are never printed.
	# shellcheck disable=SC1091
	source /root/.misskey.env
fi
restore_caller_env_overrides

choose_detected_value() {
	local label=$1
	shift
	local -a values=("$@")
	if ((${#values[@]} == 1)); then
		printf '%s' "${values[0]}"
		return
	fi
	if ((${#values[@]} == 0)); then
		fail "could not auto-detect $label; set it explicitly in /root/.misskey.env or the environment"
	fi
	fail "multiple $label candidates detected (${values[*]}); set it explicitly"
}

detect_misskey_dir() {
	local -a candidates=()
	local unit directory candidate resolved existing
	if command -v systemctl >/dev/null 2>&1; then
		while read -r unit; do
			[[ -n "$unit" ]] || continue
			directory=$(systemctl show -p WorkingDirectory --value "$unit" 2>/dev/null || true)
			[[ -n "$directory" && "$directory" != '/' ]] && candidates+=("$directory")
		done < <(systemctl list-units --type=service --state=running --no-legend 2>/dev/null | awk '{print $1}')
	fi
	for candidate in /home/*/misskey /opt/misskey /srv/misskey; do
		[[ -d "$candidate" ]] && candidates+=("$candidate")
	done
	local -a valid=()
	for candidate in "${candidates[@]}"; do
		[[ -f "$candidate/package.json" && -d "$candidate/packages/backend" && -e "$candidate/.git" ]] || continue
		resolved=$(realpath -e "$candidate") || continue
		existing=0
		for directory in "${valid[@]}"; do [[ "$directory" == "$resolved" ]] && existing=1; done
		((existing == 1)) || valid+=("$resolved")
	done
	choose_detected_value 'Misskey source directory' "${valid[@]}"
}

detect_service_name() {
	local -a candidates=()
	local unit directory resolved
	while read -r unit; do
		[[ -n "$unit" ]] || continue
		directory=$(systemctl show -p WorkingDirectory --value "$unit" 2>/dev/null || true)
		[[ -n "$directory" && "$directory" != '/' ]] || continue
		resolved=$(realpath -e "$directory" 2>/dev/null || true)
		[[ "$resolved" == "$MISSKEY_DIR" ]] && candidates+=("$unit")
	done < <(systemctl list-unit-files --type=service --no-legend 2>/dev/null | awk '{print $1}')
	choose_detected_value 'systemd service' "${candidates[@]}"
}

normalize_service_name() {
	local name=$1
	if [[ "$name" =~ ^[A-Za-z0-9_.@-]+$ && "$name" != *.service ]]; then
		name+='.service'
	fi
	printf '%s\n' "$name"
}

MISSKEY_USER=${MISSKEY_USER:-${misskey_user:-}}
if [[ -z "${MISSKEY_DIR:-}" && -n "${misskey_directory:-}" ]]; then
	if [[ "$misskey_directory" == /* ]]; then
		MISSKEY_DIR=$misskey_directory
	elif [[ -n "$MISSKEY_USER" ]]; then
		_detected_home=$(getent passwd "$MISSKEY_USER" | cut -d: -f6)
		[[ -n "$_detected_home" ]] || fail "user does not exist: $MISSKEY_USER"
		MISSKEY_DIR="$_detected_home/$misskey_directory"
	fi
fi
normalize_selected_service() {
	SERVICE_NAME=$(normalize_service_name "$SERVICE_NAME")
	[[ "$SERVICE_NAME" =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*\.service$ ]] || fail 'unsafe systemd service name'
}

validate_instance_service() {
	local directory user group dynamic root image
	systemctl cat "$SERVICE_NAME" >/dev/null || fail "systemd service missing: $SERVICE_NAME"
	directory=$(systemctl show -p WorkingDirectory --value "$SERVICE_NAME") || fail 'cannot inspect WorkingDirectory'
	user=$(systemctl show -p User --value "$SERVICE_NAME") || fail 'cannot inspect User'
	group=$(systemctl show -p Group --value "$SERVICE_NAME") || fail 'cannot inspect Group'
	dynamic=$(systemctl show -p DynamicUser --value "$SERVICE_NAME") || fail 'cannot inspect DynamicUser'
	root=$(systemctl show -p RootDirectory --value "$SERVICE_NAME") || fail 'cannot inspect RootDirectory'
	image=$(systemctl show -p RootImage --value "$SERVICE_NAME") || fail 'cannot inspect RootImage'
	[[ "$dynamic" != yes && ( -z "$root" || "$root" == / ) && -z "$image" ]] || fail 'unsupported systemd isolation'
	[[ -n "$user" && "$user" != root && "$user" != 0 && "$user" == "$MISSKEY_USER" ]] || fail 'systemd user mismatch or unsupported root service'
	[[ -n "$directory" && "$(realpath -e -- "$directory")" == "$MISSKEY_DIR" ]] || fail 'systemd working directory mismatch'
	MISSKEY_GROUP=${group:-$(id -gn "$MISSKEY_USER")}
	getent group "$MISSKEY_GROUP" >/dev/null || fail 'systemd group not found'
}

validate_instance_config() {
	local raw
	[[ -r "$MISSKEY_DIR/.config/default.yml" ]] || fail '.config/default.yml missing'
	[[ -z "${MISSKEY_CONFIG_YML:-}" && "${NODE_ENV:-}" != test ]] || fail 'only .config/default.yml is supported'
	raw=$(systemctl show -p Environment --value "$SERVICE_NAME") || fail 'cannot inspect systemd environment'
	[[ "$raw" != *'MISSKEY_CONFIG_YML='* && "$raw" != *'NODE_ENV=test'* && "$raw" != *'DATABASE_'* && "$raw" != *'MISSKEY_URL='* ]] || fail 'service uses a non-default config'
	raw=$(systemctl show -p EnvironmentFiles --value "$SERVICE_NAME") || fail 'cannot inspect systemd EnvironmentFiles'
	[[ -z "$raw" ]] || fail 'EnvironmentFile services need manual review; effective config cannot be verified'
}

resolve_instance_health() {
	local port
	if [[ -z "$HEALTH_LOCAL_URL" || -z "$HEALTH_API_URL" ]]; then
		port=$(db_node listen-port) || fail 'cannot detect the Misskey TCP port; set both health URLs explicitly'
		if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then fail 'invalid Misskey TCP port'; fi
		HEALTH_LOCAL_URL=${HEALTH_LOCAL_URL:-http://127.0.0.1:$port/}
		HEALTH_API_URL=${HEALTH_API_URL:-http://127.0.0.1:$port/api/meta}
		printf "Local health: http://127.0.0.1:%s/ ; http://127.0.0.1:%s/api/meta\n" "$port" "$port"
	fi
}

SERVICE_NAME=${SERVICE_NAME:-${host:-}}
MISSKEY_DIR=${MISSKEY_DIR:-}
if [[ -n "$SERVICE_NAME" ]]; then
	normalize_selected_service
	if [[ -z "$MISSKEY_DIR" ]]; then
		MISSKEY_DIR=$(systemctl show -p WorkingDirectory --value "$SERVICE_NAME")
		[[ -n "$MISSKEY_DIR" && "$MISSKEY_DIR" != / ]] || fail 'service must specify a Misskey WorkingDirectory'
	fi
fi
[[ -n "$MISSKEY_DIR" ]] || MISSKEY_DIR=$(detect_misskey_dir)
MISSKEY_DIR=$(realpath -e -- "$MISSKEY_DIR") || fail "Misskey source directory does not exist: $MISSKEY_DIR"
[[ "$MISSKEY_DIR" != *$'\n'* && "$MISSKEY_DIR" != *$'\t'* ]] || fail 'unsupported control character in source path'
if (( PATCH_ONLY == 0 )); then
	if systemd-detect-virt --quiet --container; then fail 'containers are unsupported; use an Ubuntu systemd host'; fi
	[[ -n "$SERVICE_NAME" ]] || SERVICE_NAME=$(detect_service_name)
	normalize_selected_service
	[[ -n "$MISSKEY_USER" ]] || MISSKEY_USER=$(systemctl show -p User --value "$SERVICE_NAME")
else
	[[ -n "$MISSKEY_USER" ]] || MISSKEY_USER=$(stat -c %U "$MISSKEY_DIR")
fi
[[ "$MISSKEY_USER" =~ ^[a-z_][a-z0-9_-]*[$]?$ ]] || fail 'invalid MISSKEY_USER'
MISSKEY_HOME=$(getent passwd "$MISSKEY_USER" | cut -d: -f6)
[[ -n "$MISSKEY_HOME" ]] || fail "user does not exist: $MISSKEY_USER"
USER_ENV_FILE="$MISSKEY_HOME/.misskey.env"
MISSKEY_GROUP=$(id -gn "$MISSKEY_USER")
if (( PATCH_ONLY == 0 )); then validate_instance_service; validate_instance_config; fi

INSTANCE_KEY=$(printf '%s\0%s\0%s' "$SERVICE_NAME" "$MISSKEY_DIR" "$MISSKEY_USER" | sha256sum)
INSTANCE_KEY=${INSTANCE_KEY%% *}
if (( CHECK_ONLY == 1 && EUID != 0 )); then
	LOG_DIR=${LOG_DIR:-"${XDG_STATE_HOME:-$HOME/.local/state}/takusuki-update5/$INSTANCE_KEY/log"}
	STATE_DIR=${STATE_DIR:-"${XDG_STATE_HOME:-$HOME/.local/state}/takusuki-update5/$INSTANCE_KEY"}
fi
LOG_DIR=${LOG_DIR:-/var/log/takusuki-update5/$INSTANCE_KEY}
STATE_DIR=${STATE_DIR:-/var/lib/takusuki-update5/$INSTANCE_KEY}
BUNDLE_CACHE_DIR=${BUNDLE_CACHE_DIR:-/var/cache/takusuki-update5/$INSTANCE_KEY}
DB_BACKUP_DIR=${DB_BACKUP_DIR:-/var/backups/takusuki-update5/$INSTANCE_KEY}
BUNDLE_URL=${BUNDLE_URL:-$DEFAULT_BUNDLE_URL}
BUNDLE_SHA_URL=${BUNDLE_SHA_URL:-$DEFAULT_BUNDLE_SHA_URL}
MIN_FREE_KB=${MIN_FREE_KB:-10485760}
REQUIRE_ENV_FILE=${REQUIRE_ENV_FILE:-0}
HEALTH_LOCAL_URL=${HEALTH_LOCAL_URL:-}
HEALTH_API_URL=${HEALTH_API_URL:-}
HEALTH_LAN_URL=${HEALTH_LAN_URL:-}
HEALTH_PUBLIC_URL=${HEALTH_PUBLIC_URL:-}
READINESS_ATTEMPTS=${READINESS_ATTEMPTS:-30}
READINESS_INTERVAL_SECONDS=${READINESS_INTERVAL_SECONDS:-2}
if [[ ! "$READINESS_ATTEMPTS" =~ ^[0-9]+$ ]] || (( READINESS_ATTEMPTS < 1 || READINESS_ATTEMPTS > 300 )); then
	fail 'READINESS_ATTEMPTS must be an integer from 1 to 300'
fi
if [[ ! "$READINESS_INTERVAL_SECONDS" =~ ^[0-9]+$ ]] || (( READINESS_INTERVAL_SECONDS < 1 || READINESS_INTERVAL_SECONDS > 10 )); then
	fail 'READINESS_INTERVAL_SECONDS must be an integer from 1 to 10'
fi

if (( CHECK_ONLY == 0 && EUID != 0 )); then
	fail 'actual update requires root; use --check for an unprivileged preflight'
fi

as_misskey() {
	if (( EUID == 0 )); then
		# Expansion is intentionally done by child Bash.
		# shellcheck disable=SC2016
		runuser --preserve-environment -u "$MISSKEY_USER" -g "$MISSKEY_GROUP" -- \
			env HOME="$MISSKEY_HOME" USER="$MISSKEY_USER" LOGNAME="$MISSKEY_USER" \
			bash -c 'cd -- "$1"; shift; exec "$@"' bash "$MISSKEY_DIR" "$@"
	elif [[ "$(id -un)" == "$MISSKEY_USER" ]]; then
		( cd -- "$MISSKEY_DIR" && "$@" )
	else
		fail "cannot run as $MISSKEY_USER without root"
	fi
}

init_colors() {
	C_RESET='' C_RED='' C_BLUE='' C_CYAN='' C_YELLOW=''
	if [[ -t 1 && -n "${TERM:-}" ]] && command -v tput >/dev/null 2>&1; then
		C_RESET=$(tput sgr0 2>/dev/null || true)
		C_RED=$(tput setaf 1 2>/dev/null || true)
		C_YELLOW=$(tput setaf 3 2>/dev/null || true)
		C_BLUE=$(tput setaf 4 2>/dev/null || true)
		C_CYAN=$(tput setaf 6 2>/dev/null || true)
	fi
}

ui_header() {
	printf '%s============================================================%s\n' "$C_BLUE" "$C_RESET"
	printf '%s Takusuki Misskey Updater v%s%s\n' "$C_CYAN" "$UPDATER_VERSION" "$C_RESET"
	printf '%s============================================================%s\n' "$C_BLUE" "$C_RESET"
}

current_version() {
	node -e 'try { process.stdout.write(require(process.argv[1]).version ?? "UNKNOWN"); } catch { process.stdout.write("UNKNOWN"); }' "$MISSKEY_DIR/package.json" 2>/dev/null || printf 'UNKNOWN'
}

release_version_ge() {
	local left=$1 right=$2
	[[ "$left" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || return 2
	local -a lhs=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}")
	[[ "$right" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || return 2
	local -a rhs=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}")
	local index
	for index in 0 1 2; do
		((10#${lhs[index]} > 10#${rhs[index]})) && return 0
		((10#${lhs[index]} < 10#${rhs[index]})) && return 1
	done
	return 0
}

node_satisfies_engine() {
	local executable=$1 engine=$2 actual
	actual=$("$executable" --version 2>/dev/null) || return 1
	node - "$actual" "$engine" <<'NODE'
const actualText = process.argv[2];
const range = process.argv[3];
const parse = value => {
	const match = /^v?(\d+)\.(\d+)\.(\d+)(?:[-+].*)?$/.exec(value);
	if (!match) throw new Error(`unsupported version: ${value}`);
	return match.slice(1).map(Number);
};
const compare = (a, b) => {
	for (let i = 0; i < 3; i++) if (a[i] !== b[i]) return a[i] < b[i] ? -1 : 1;
	return 0;
};
const satisfiesComparator = (version, token) => {
	let match = /^(>=|<=|>|<|=)?v?(\d+\.\d+\.\d+)$/.exec(token);
	if (match) {
		const result = compare(version, parse(match[2]));
		switch (match[1] ?? '=') {
			case '>=': return result >= 0;
			case '<=': return result <= 0;
			case '>': return result > 0;
			case '<': return result < 0;
			case '=': return result === 0;
		}
	}
	match = /^\^v?(\d+\.\d+\.\d+)$/.exec(token);
	if (match) {
		const minimum = parse(match[1]);
		const maximum = minimum[0] > 0 ? [minimum[0] + 1, 0, 0]
			: minimum[1] > 0 ? [0, minimum[1] + 1, 0] : [0, 0, minimum[2] + 1];
		return compare(version, minimum) >= 0 && compare(version, maximum) < 0;
	}
	throw new Error(`unsupported engine comparator: ${token}`);
};
try {
	const version = parse(actualText);
	const alternatives = range.split('||').map(part => part.trim()).filter(Boolean);
	if (alternatives.length === 0) throw new Error('empty Node.js engine range');
	const matched = alternatives.some(part => {
		const tokens = part.split(/\s+/).filter(Boolean);
		return tokens.length > 0 && tokens.every(token => satisfiesComparator(version, token));
	});
	process.exit(matched ? 0 : 1);
} catch (error) {
	console.error(error.message);
	process.exit(2);
}
NODE
}

systemd_quote_arg() {
	local value=$1
	value=${value//\\/\\\\}
	value=${value//\"/\\\"}
	value=${value//%/%%}
	printf '"%s"' "$value"
}

read_service_exec_argv() {
	local raw
	raw=$(systemctl show -p ExecStart --value "$SERVICE_NAME") || fail "cannot inspect ExecStart: $SERVICE_NAME"
	[[ -n "$raw" ]] || fail "systemd ExecStart is empty: $SERVICE_NAME"
	mapfile -t SERVICE_EXEC_ARGV < <(python3 - "$raw" <<'PY'
import re
import shlex
import sys

raw = sys.argv[1]
if raw.count('argv[]=') != 1:
    raise SystemExit('exactly one ExecStart is required')
match = re.search(r'(?:^|;\s*)argv\[\]=(.*?)(?:\s*;\s*(?:ignore_errors|start_time|stop_time|pid|code|status)=|\s*}$)', raw)
if not match:
    raise SystemExit('unsupported systemctl ExecStart serialization')
for value in shlex.split(match.group(1)):
    if '\n' in value or '\r' in value:
        raise SystemExit('newline in ExecStart argument')
    print(value)
PY
	)
	((${#SERVICE_EXEC_ARGV[@]} > 0)) || fail 'could not parse the effective systemd ExecStart'
}

resolve_service_start() {
	read_service_exec_argv
	local index=0 command base argument entry_index=-1
	SERVICE_EXEC_PREFIX=()
	SERVICE_NODE_OPTIONS=()
	if [[ "${SERVICE_EXEC_ARGV[0]}" == */env || "${SERVICE_EXEC_ARGV[0]}" == env ]]; then
		SERVICE_EXEC_PREFIX+=("${SERVICE_EXEC_ARGV[0]}")
		index=1
		while ((index < ${#SERVICE_EXEC_ARGV[@]})) && [[ "${SERVICE_EXEC_ARGV[index]}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
			case "${SERVICE_EXEC_ARGV[index]}" in
				MISSKEY_CONFIG_YML=*|NODE_ENV=test|DATABASE_*=*|MISSKEY_URL=*) fail 'service uses a non-default config' ;;
			esac
			SERVICE_EXEC_PREFIX+=("${SERVICE_EXEC_ARGV[index]}")
			((index += 1))
		done
	fi
	((index < ${#SERVICE_EXEC_ARGV[@]})) || fail 'effective ExecStart has no executable'
	command=${SERVICE_EXEC_ARGV[index]}
	[[ "$command" == /* ]] || fail 'use an absolute Node.js or package manager path in systemd ExecStart'
	base=${command##*/}
	case "$base" in
		npm|pnpm)
			if ((index + 2 == ${#SERVICE_EXEC_ARGV[@]})) && [[ "${SERVICE_EXEC_ARGV[index + 1]}" == 'start' ]]; then :
			elif ((index + 3 == ${#SERVICE_EXEC_ARGV[@]})) && [[ "${SERVICE_EXEC_ARGV[index + 1]}" == 'run' && "${SERVICE_EXEC_ARGV[index + 2]}" == 'start' ]]; then :
			else fail 'unknown npm/pnpm ExecStart; refusing to infer a replacement'; fi
		SERVICE_START_STYLE='legacy'
		[[ -x "${command%/*}/node" ]] || fail 'cannot resolve Node.js next to the systemd package manager'
		SERVICE_NODE_PATH=$(readlink -f "${command%/*}/node")
		;;
		node)
		SERVICE_NODE_PATH=$(readlink -f "$command" 2>/dev/null || true)
		[[ -x "$SERVICE_NODE_PATH" ]] || fail "systemd Node.js executable is unavailable: $command"
		for ((entry_index=index + 1; entry_index<${#SERVICE_EXEC_ARGV[@]}; entry_index++)); do
			argument=${SERVICE_EXEC_ARGV[entry_index]}
			case "$argument" in
				./scripts/start.mjs|scripts/start.mjs) SERVICE_START_STYLE='start.mjs'; break ;;
				./packages/backend/built/entry.js|packages/backend/built/entry.js) SERVICE_START_STYLE='legacy'; break ;;
			esac
		done
		[[ "$entry_index" -lt "${#SERVICE_EXEC_ARGV[@]}" ]] || fail 'unknown direct Node.js ExecStart entry point'
		((entry_index + 1 == ${#SERVICE_EXEC_ARGV[@]})) || fail 'unknown arguments after the Misskey entry point'
		for ((index=index + 1; index<entry_index; index++)); do
			[[ "${SERVICE_EXEC_ARGV[index]}" != '--migrate' ]] || fail 'ExecStart must not contain --migrate'
			SERVICE_NODE_OPTIONS+=("${SERVICE_EXEC_ARGV[index]}")
		done
		;;
	*)
		fail "unknown systemd ExecStart executable ($base); refusing to overwrite a custom service"
		;;
	esac
	[[ "$SERVICE_NODE_PATH" == /* && -x "$SERVICE_NODE_PATH" ]] || fail 'could not resolve an absolute systemd Node.js executable'
}

build_systemd_start_plan() {
	local service_type dropin_dir token command_line='ExecStart='
	[[ "$SERVICE_NAME" =~ ^[A-Za-z0-9_.@-]+\.service$ ]] || fail 'unsafe systemd service name'
	SYSTEMD_MANAGED_DROPIN="/etc/systemd/system/$SERVICE_NAME.d/zz-takusuki-update5-start.conf"
	service_type=$(systemctl show -p Type --value "$SERVICE_NAME")
	case "$service_type" in simple|exec|notify) : ;; *) fail "unsupported systemd service Type: $service_type" ;; esac
	resolve_service_start
	if release_version_ge "$TARGET_VERSION" "$START_MJS_VERSION"; then
		TARGET_START_STYLE='start.mjs'
		as_misskey git -C "$MISSKEY_DIR" cat-file -e "$TARGET_COMMIT:scripts/start.mjs" 2>/dev/null \
			|| fail "target $TARGET_VERSION requires scripts/start.mjs but the file is absent"
		if [[ "$SERVICE_START_STYLE" == 'start.mjs' ]]; then
			SYSTEMD_PLAN_ACTION='none'
			SYSTEMD_PLAN_SUMMARY="effective ExecStart already uses $SERVICE_NODE_PATH ./scripts/start.mjs"
			return
		fi
		for token in "${SERVICE_EXEC_PREFIX[@]}" "$SERVICE_NODE_PATH" "${SERVICE_NODE_OPTIONS[@]}" './scripts/start.mjs'; do
			command_line+=" $(systemd_quote_arg "$token")"
		done
		SYSTEMD_DROPIN_CONTENT=$'[Service]\nExecStart=\n'"$command_line"$'\n'
		SYSTEMD_PLAN_ACTION='write'
		SYSTEMD_PLAN_SUMMARY="install managed drop-in for $SERVICE_NODE_PATH ./scripts/start.mjs"
	else
		TARGET_START_STYLE='legacy'
		if [[ "$SERVICE_START_STYLE" == 'legacy' ]]; then
			SYSTEMD_PLAN_ACTION='none'
			SYSTEMD_PLAN_SUMMARY='retain the effective legacy start command'
		elif [[ -f "$SYSTEMD_MANAGED_DROPIN" ]]; then
			SYSTEMD_PLAN_ACTION='remove'
			SYSTEMD_PLAN_SUMMARY='remove the v5.1 managed drop-in and restore the prior legacy command'
		else
			fail 'target requires legacy startup but the current start.mjs command is not managed by this updater'
		fi
	fi
	if [[ "$SYSTEMD_PLAN_ACTION" == 'write' ]]; then
		dropin_dir=$(mktemp -d "${TMPDIR:-/tmp}/takusuki-systemd-verify.XXXXXXXX")
		printf '[Unit]\nDescription=Takusuki updater generated command validation\n%s' "$SYSTEMD_DROPIN_CONTENT" > "$dropin_dir/verify.service"
		systemd-analyze verify "$dropin_dir/verify.service" >/dev/null 2>&1 \
			|| fail 'generated systemd drop-in did not pass systemd-analyze verify'
		rm -rf -- "$dropin_dir"
	fi
}

backup_systemd_managed_state() {
	local state_file="$BACKUP_DIR/systemd-managed-dropin.state"
	if [[ -f "$SYSTEMD_MANAGED_DROPIN" ]]; then
		printf 'PRESENT\t%s\n' "$SYSTEMD_MANAGED_DROPIN" > "$state_file"
		install -m 0600 "$SYSTEMD_MANAGED_DROPIN" "$BACKUP_DIR/systemd-managed-dropin.conf"
	else
		printf 'ABSENT\t%s\n' "$SYSTEMD_MANAGED_DROPIN" > "$state_file"
	fi
	chmod 0600 "$state_file"
}

apply_systemd_start_plan() {
	local directory temporary
	case "$SYSTEMD_PLAN_ACTION" in
		none) printf 'systemd startup: no unit change required\n' ;;
		write)
			directory=${SYSTEMD_MANAGED_DROPIN%/*}
			install -d -o root -g root -m 0755 "$directory"
			temporary=$(mktemp "$directory/.zz-takusuki-update5-start.XXXXXXXX")
			printf '%s' "$SYSTEMD_DROPIN_CONTENT" > "$temporary"
			chmod 0644 "$temporary"
			mv -f -- "$temporary" "$SYSTEMD_MANAGED_DROPIN"
			;;
		remove) rm -f -- "$SYSTEMD_MANAGED_DROPIN" ;;
		*) fail "invalid systemd plan action: $SYSTEMD_PLAN_ACTION" ;;
	esac
	if [[ "$SYSTEMD_PLAN_ACTION" != 'none' ]]; then
		systemctl daemon-reload
		systemd-analyze verify "$SERVICE_NAME" >/dev/null 2>&1 || fail 'systemd verification failed after managed drop-in change'
	fi
}

restore_systemd_managed_state() {
	local state_file=$1 state path directory temporary
	[[ -f "$state_file" ]] || return 0
	IFS=$'\t' read -r state path < "$state_file"
	[[ "$path" == "/etc/systemd/system/$SERVICE_NAME.d/zz-takusuki-update5-start.conf" ]] \
		|| fail 'rollback systemd state contains an unexpected path'
	case "$state" in
		PRESENT)
			[[ -f "$BACKUP_DIR/systemd-managed-dropin.conf" ]] || fail 'rollback systemd drop-in backup is missing'
			directory=${path%/*}
			install -d -o root -g root -m 0755 "$directory"
			temporary=$(mktemp "$directory/.zz-takusuki-update5-rollback.XXXXXXXX")
			install -m 0644 "$BACKUP_DIR/systemd-managed-dropin.conf" "$temporary"
			mv -f -- "$temporary" "$path"
			;;
		ABSENT) rm -f -- "$path" ;;
		*) fail 'rollback systemd state is invalid' ;;
	esac
	systemctl daemon-reload
	systemd-analyze verify "$SERVICE_NAME" >/dev/null 2>&1 || fail 'systemd verification failed after rollback restoration'
}

interactive_menu() {
	[[ -t 0 ]] || fail 'argument-free interactive mode requires a TTY'
	local version commit service choice
	version=$(current_version)
	commit=$(as_misskey git -C "$MISSKEY_DIR" rev-parse --short=12 HEAD 2>/dev/null || printf 'UNKNOWN')
	service=$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)
	while true; do
		ui_header
		printf '\n現在のMisskey:\n  Version : %s\n  Commit  : %s\n  Service : %s\n\n' "$version" "$commit" "$service"
		printf '1. 最新版へアップデート（4パッチ）\n2. タグから選んでアップデート（4パッチ）\n3. master へ強制リセット（4パッチ）\n4. ロールバック\n5. DBをバックアップ\n6. タグから選んでVANILLA更新（パッチなし）\n0. 終了\n\n'
		read -r -p '番号で選んでください [0-6]: ' choice
		case "$choice" in
			0) printf '終了します。\n'; exit 0 ;;
			1) MODE='stable'; return ;;
			2) MODE='tag-select'; return ;;
			3) MODE='master'; return ;;
			4) MODE='rollback'; return ;;
			5) MODE='db-backup'; return ;;
			6) MODE='tag-select'; UPDATE_FLAVOR='vanilla'; return ;;
			*) printf '%s無効な選択です。%s\n\n' "$C_RED" "$C_RESET" ;;
		esac
	done
}

safe_relative_path() {
	local value=$1
	[[ -n "$value" && "$value" != /* && "$value" != *'..'* && "$value" != *$'\n'* ]]
}

verify_zip_sidecar() {
	local zip_file=$1 sidecar=$2 expected actual extra
	read -r expected extra < "$sidecar" || fail 'bundle SHA-256 sidecar is empty'
	[[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || fail 'bundle SHA-256 sidecar is invalid'
	actual=$(sha256sum "$zip_file" | awk '{ print $1 }')
	[[ "${actual,,}" == "${expected,,}" ]] || fail 'bundle ZIP SHA-256 mismatch'
	printf '[OK] Bundle ZIP SHA-256 %s\n' "$actual"
}

extract_zip_safely() {
	local zip_file=$1 destination=$2
	python3 - "$zip_file" "$destination" <<'PY'
import os
import pathlib
import shutil
import stat
import sys
import zipfile

archive = pathlib.Path(sys.argv[1])
destination = pathlib.Path(sys.argv[2])
if destination.exists():
    shutil.rmtree(destination)
destination.mkdir(mode=0o700, parents=True)
seen = set()
roots = set()
with zipfile.ZipFile(archive) as source:
    infos = source.infolist()
    if not infos:
        raise SystemExit('empty ZIP')
    for info in infos:
        name = info.filename
        pure = pathlib.PurePosixPath(name)
        if '\\' in name or not name or pure.is_absolute() or '..' in pure.parts or '\x00' in name:
            raise SystemExit(f'unsafe ZIP path: {name!r}')
        if not pure.parts or pure.parts[0] not in {'takusuki-update3-bundle', 'takusuki-update5-bundle'}:
            raise SystemExit(f'unexpected ZIP root: {name!r}')
        roots.add(pure.parts[0])
        if name in seen:
            raise SystemExit(f'duplicate ZIP path: {name!r}')
        seen.add(name)
        mode = (info.external_attr >> 16) & 0xFFFF
        kind = stat.S_IFMT(mode)
        is_dir = info.is_dir()
        if kind == stat.S_IFLNK or (kind not in (0, stat.S_IFREG, stat.S_IFDIR)):
            raise SystemExit(f'unsupported ZIP entry type: {name!r}')
        target = destination.joinpath(*pure.parts)
        target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        if is_dir:
            target.mkdir(mode=0o700, exist_ok=True)
        else:
            with source.open(info) as incoming, open(target, 'xb') as outgoing:
                shutil.copyfileobj(incoming, outgoing)
            target.chmod(0o600)
if len(roots) != 1:
    raise SystemExit(f'ZIP must contain exactly one supported root: {sorted(roots)}')
PY
}

verify_bundle_manifest() {
	local root=$1 manifest="$1/bundle-manifest.tsv"
	[[ -f "$manifest" && ! -L "$manifest" ]] || fail 'bundle-manifest.tsv missing or unsafe'
	local kind key value size extra bundle_version='' minimum_version='' release_id=''
	local reference_version='' reference_commit='' legacy_target_version='' legacy_target_commit=''
	declare -A expected_sha expected_size seen_meta
	while IFS=$'\t' read -r kind key value size extra; do
		[[ -n "$kind" ]] || continue
		[[ -z "$extra" ]] || fail "bundle manifest has extra fields: $key"
		case "$kind" in
			META)
				[[ -n "$key" && -n "$value" && -z "$size" ]] || fail 'invalid bundle META row'
				[[ -z "${seen_meta[$key]:-}" ]] || fail "duplicate bundle metadata: $key"
				seen_meta[$key]=1
				case "$key" in
					bundle_version) bundle_version=$value ;;
					minimum_updater_version) minimum_version=$value ;;
					release_id) release_id=$value ;;
					target_misskey_version) legacy_target_version=$value ;;
					target_official_commit) legacy_target_commit=$value ;;
					compatibility_reference_version) reference_version=$value ;;
					compatibility_reference_commit) reference_commit=$value ;;
					generated_at) : ;;
					*) fail "unknown bundle META key: $key" ;;
				esac
				;;
			FILE)
				safe_relative_path "$key" || fail "unsafe bundle manifest path: $key"
				[[ "$key" != 'bundle-manifest.tsv' ]] || fail 'manifest cannot hash itself'
				[[ "$value" =~ ^[0-9a-f]{64}$ && "$size" =~ ^[0-9]+$ ]] || fail "invalid bundle FILE row: $key"
				[[ -z "${expected_sha[$key]:-}" ]] || fail "duplicate bundle manifest path: $key"
				expected_sha[$key]=$value
				expected_size[$key]=$size
				;;
			*) fail "unknown bundle manifest row: $kind" ;;
		esac
	done < "$manifest"
	[[ "$bundle_version" == '1' || "$bundle_version" == '2' ]] || fail "unsupported bundle version: $bundle_version"
	[[ -n "$minimum_version" ]] || fail 'bundle minimum updater version missing'
	[[ "$(printf '%s\n%s\n' "$minimum_version" "$UPDATER_VERSION" | sort -V | head -n 1)" == "$minimum_version" ]] || fail "bundle requires updater $minimum_version"
	[[ "$release_id" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'bundle release ID is missing or invalid'
	if [[ "$release_id" != "$UPDATER_VERSION" ]]; then
		if [[ -z "$BUNDLE_FILE_OVERRIDE" ]] || (( ADVANCED == 0 )) \
			|| ! release_version_ge "$UPDATER_VERSION" "$release_id"; then
			fail "bundle release ID mismatch: expected $UPDATER_VERSION, got $release_id"
		fi
	fi
	if [[ "$bundle_version" == '1' ]]; then
		[[ -z "$reference_version" && -z "$reference_commit" ]] || fail 'format 1 bundle contains format 2 reference metadata'
		reference_version=$legacy_target_version
		reference_commit=$legacy_target_commit
	else
		[[ -z "$legacy_target_version" && -z "$legacy_target_commit" ]] || fail 'format 2 bundle contains legacy target metadata'
	fi
	[[ "$reference_version" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+$ ]] || fail 'bundle compatibility reference version is missing or invalid'
	[[ "$reference_commit" =~ ^[0-9a-f]{40}$ ]] || fail 'bundle compatibility reference commit is missing or invalid'
	BUNDLE_RELEASE_ID=$release_id
	BUNDLE_FORMAT_VERSION=$bundle_version
	BUNDLE_REFERENCE_VERSION=$reference_version
	BUNDLE_REFERENCE_COMMIT=$reference_commit
	((${#expected_sha[@]} > 0)) || fail 'bundle manifest contains no files'
	local path relative actual_sha actual_size
	while IFS= read -r -d '' path; do
		relative=${path#"$root/"}
		[[ "$relative" == 'bundle-manifest.tsv' ]] && continue
		[[ -n "${expected_sha[$relative]:-}" ]] || fail "unlisted bundle file: $relative"
	done < <(find "$root" -mindepth 1 -type f -print0)
	if find "$root" -mindepth 1 -type l -print -quit | grep -q .; then fail 'bundle contains a symlink'; fi
	for relative in "${!expected_sha[@]}"; do
		path="$root/$relative"
		[[ -f "$path" && ! -L "$path" ]] || fail "bundle file missing: $relative"
		actual_sha=$(sha256sum "$path" | awk '{ print $1 }')
		actual_size=$(stat -c %s "$path")
		[[ "$actual_sha" == "${expected_sha[$relative]}" ]] || fail "bundle file SHA-256 mismatch: $relative"
		[[ "$actual_size" == "${expected_size[$relative]}" ]] || fail "bundle file size mismatch: $relative"
	done
	printf '[OK] Bundle manifest: format=%s release=%s reference=%s@%s files=%d\n' \
		"$bundle_version" "$release_id" "$reference_version" "$reference_commit" "${#expected_sha[@]}"
}

grant_bundle_read_access() {
	(( EUID == 0 )) || return 0
	# The root-created temporary tree remains non-public. The Misskey account
	# receives read/traverse access only after every ZIP and manifest check passed.
	chown root:"$MISSKEY_GROUP" "$TMP_BUNDLE"
	chmod 0710 "$TMP_BUNDLE"
	chown -R root:"$MISSKEY_GROUP" "$TMP_BUNDLE/extract"
	find "$TMP_BUNDLE/extract" -type d -exec chmod 0750 {} +
	find "$TMP_BUNDLE/extract" -type f -exec chmod 0640 {} +
}

validate_bundle_zip() {
	local zip_file=$1 sidecar=$2
	verify_zip_sidecar "$zip_file" "$sidecar"
	extract_zip_safely "$zip_file" "$TMP_BUNDLE/extract"
	if [[ -d "$TMP_BUNDLE/extract/takusuki-update5-bundle" ]]; then
		BUNDLE_ROOT="$TMP_BUNDLE/extract/takusuki-update5-bundle"
	else
		BUNDLE_ROOT="$TMP_BUNDLE/extract/takusuki-update3-bundle"
	fi
	verify_bundle_manifest "$BUNDLE_ROOT"
	PATCH_DIR="$BUNDLE_ROOT/misskey-patches"
	SERIES_FILE="$PATCH_DIR/series"
	MANIFEST_FILE="$PATCH_DIR/patch-manifest.tsv"
	ASSET_FILE="$BUNDLE_ROOT/assets/unknown.png"
	ASSET_HASH_FILE="$BUNDLE_ROOT/assets/unknown.png.sha256"
	grant_bundle_read_access
}

acquire_bundle() {
	step 'Download and verify Takusuki patch bundle'
	command -v curl >/dev/null || fail 'curl missing'
	command -v python3 >/dev/null || fail 'python3 missing'
	TMP_BUNDLE=$(mktemp -d "${TMPDIR:-/tmp}/takusuki-update5-bundle.XXXXXXXX")
	local zip_file="$TMP_BUNDLE/bundle.zip" sidecar="$TMP_BUNDLE/bundle.zip.sha256" remote_ok=0
	if [[ -n "$BUNDLE_FILE_OVERRIDE" ]]; then
		[[ -f "$BUNDLE_FILE_OVERRIDE" && -f "$BUNDLE_SHA_FILE_OVERRIDE" ]] || fail 'local bundle override file missing'
		install -m 0600 "$BUNDLE_FILE_OVERRIDE" "$zip_file"
		install -m 0600 "$BUNDLE_SHA_FILE_OVERRIDE" "$sidecar"
		validate_bundle_zip "$zip_file" "$sidecar"
		printf 'Bundle source: verified local advanced override\n'
		return
	fi
	[[ "$BUNDLE_URL" == https://* && "$BUNDLE_SHA_URL" == https://* ]] || fail 'bundle URLs must use HTTPS'
	if curl --proto '=https' --tlsv1.2 --location --fail --silent --show-error --max-time 120 --output "$zip_file" "$BUNDLE_URL" \
		&& curl --proto '=https' --tlsv1.2 --location --fail --silent --show-error --max-time 30 --output "$sidecar" "$BUNDLE_SHA_URL"; then
		# A downloaded-but-invalid bundle is a security failure, not an outage:
		# never hide an integrity error behind a cache fallback.
		validate_bundle_zip "$zip_file" "$sidecar"
		remote_ok=1
	fi
	if (( remote_ok == 0 )); then
		printf '%sCACHE FALLBACK: remote bundle unavailable.%s\n' "$C_YELLOW" "$C_RESET" >&2
		[[ -f "$BUNDLE_CACHE_DIR/bundle.zip" && -f "$BUNDLE_CACHE_DIR/bundle.zip.sha256" ]] || fail 'Takusuki patch bundle could not be verified; Misskey was NOT stopped'
		install -m 0600 "$BUNDLE_CACHE_DIR/bundle.zip" "$zip_file"
		install -m 0600 "$BUNDLE_CACHE_DIR/bundle.zip.sha256" "$sidecar"
		validate_bundle_zip "$zip_file" "$sidecar"
		printf 'Bundle source: verified cache fallback\n'
	elif (( EUID == 0 )); then
		install -d -o root -g root -m 0700 "$BUNDLE_CACHE_DIR"
		install -o root -g root -m 0600 "$zip_file" "$BUNDLE_CACHE_DIR/bundle.zip.new"
		install -o root -g root -m 0600 "$sidecar" "$BUNDLE_CACHE_DIR/bundle.zip.sha256.new"
		mv -f -- "$BUNDLE_CACHE_DIR/bundle.zip.new" "$BUNDLE_CACHE_DIR/bundle.zip"
		mv -f -- "$BUNDLE_CACHE_DIR/bundle.zip.sha256.new" "$BUNDLE_CACHE_DIR/bundle.zip.sha256"
		printf 'Bundle source: verified HTTPS download; cache updated atomically\n'
	else
		printf 'Bundle source: verified HTTPS download; unprivileged check left cache unchanged\n'
	fi
}

db_node() {
	local action=$1
	shift
	MISSKEY_DIR="$MISSKEY_DIR" DB_NAME_OVERRIDE="$DB_NAME_OVERRIDE" "${SERVICE_NODE_PATH:-node}" --input-type=module - "$action" "$@" <<'NODE'
import { spawn } from 'node:child_process';
import { createRequire } from 'node:module';
import { pathToFileURL } from 'node:url';

const misskeyDir = process.env.MISSKEY_DIR;
const action = process.argv[2];
const args = process.argv.slice(3);
process.chdir(misskeyDir);
const { loadConfig } = await import(pathToFileURL(`${misskeyDir}/packages/backend/built/config.js`).href);
const require = createRequire(`${misskeyDir}/packages/backend/package.json`);
const pgModule = require('pg');
const pg = pgModule.default ?? pgModule;
// Only infer the port from the instance's file; a caller's PORT is not the
// systemd process environment. For externally supplied ports use health URLs.
if (action === 'listen-port') delete process.env.PORT;
const config = loadConfig();
if (action === 'listen-port') {
  if (config.socket || !Number.isInteger(config.port)) throw new Error('Misskey TCP port unavailable');
  process.stdout.write(String(config.port));
  process.exit(0);
}
const db = config.db;
const database = process.env.DB_NAME_OVERRIDE || db.db;
const connection = {
  host: db.host,
  port: db.port,
  user: db.user,
  password: db.pass,
  database,
  connectionTimeoutMillis: 10000,
  application_name: 'takusuki-update5-v5',
};

if (action === 'dump') {
  const output = args[0];
  if (!output) throw new Error('dump output path is required');
  const dumpArgs = ['--format=custom', '--compress=6', '--no-owner', '--no-privileges', '--file', output];
  if (db.host) dumpArgs.push('--host', String(db.host));
  if (db.port) dumpArgs.push('--port', String(db.port));
  if (db.user) dumpArgs.push('--username', String(db.user));
  dumpArgs.push('--dbname', String(database));
  const child = spawn('pg_dump', dumpArgs, {
    stdio: ['ignore', 'inherit', 'inherit'],
    env: { ...process.env, PGPASSWORD: db.pass ?? '' },
  });
  const [code, signal] = await new Promise((resolve, reject) => {
    child.once('error', reject);
    child.once('exit', (exitCode, exitSignal) => resolve([exitCode, exitSignal]));
  });
  if (code !== 0) throw new Error(`pg_dump failed (exit=${code}, signal=${signal ?? 'none'})`);
  process.exit(0);
}

const client = new pg.Client(connection);
await client.connect();
try {
  if (action === 'info') {
    const result = await client.query(`SELECT current_database() AS database, pg_database_size(current_database())::text AS bytes, current_setting('server_version') AS version`);
    const row = result.rows[0];
    process.stdout.write(`${row.database}\n${row.bytes}\n${row.version}\n`);
  } else if (action === 'ledger') {
    const result = await client.query('SELECT id, timestamp, name FROM migrations ORDER BY id');
    for (const row of result.rows) process.stdout.write(`${row.id}\t${row.timestamp}\t${row.name}\n`);
  } else if (action === 'diagnostics') {
    const result = await client.query(`
      SELECT current_setting('server_version') AS postgres_version,
             (SELECT extversion FROM pg_extension WHERE extname = 'pgroonga') AS pgroonga_version,
             (SELECT count(*)::text FROM migrations) AS migration_count,
             (SELECT name FROM migrations ORDER BY id DESC LIMIT 1) AS latest_migration
    `);
    const row = result.rows[0];
    process.stdout.write(`postgresql\t${row.postgres_version}\n`);
    process.stdout.write(`pgroonga\t${row.pgroonga_version ?? 'NOT_INSTALLED'}\n`);
    process.stdout.write(`migrations\t${row.migration_count}\n`);
    process.stdout.write(`latest_migration\t${row.latest_migration ?? 'NONE'}\n`);
    const RedisModule = require('ioredis');
    const Redis = RedisModule.default ?? RedisModule;
    const redisConfig = config.redis ?? {};
    const redis = new Redis({
      host: redisConfig.host,
      port: redisConfig.port,
      family: redisConfig.family,
      password: redisConfig.pass ?? redisConfig.password,
      db: redisConfig.db,
      tls: redisConfig.tls,
      lazyConnect: true,
      enableOfflineQueue: false,
      connectTimeout: 5000,
      maxRetriesPerRequest: 0,
    });
    try {
      await redis.connect();
      const pong = await redis.ping();
      if (pong !== 'PONG') throw new Error(`unexpected Redis PING response: ${pong}`);
      process.stdout.write(`redis\tPONG (${redisConfig.host ?? '127.0.0.1'}:${redisConfig.port ?? 6379})\n`);
    } finally {
      redis.disconnect();
    }
  } else {
    throw new Error(`unknown DB action: ${action}`);
  }
} finally {
  await client.end();
}
NODE
}

confirm_yes() {
	local prompt=$1 answer
	if (( INTERACTIVE == 1 )); then
		read -r -p "$prompt [y/N]: " answer
		[[ "$answer" == 'y' || "$answer" == 'Y' ]]
	else
		(( ASSUME_YES == 1 ))
	fi
}

wait_for_readiness() {
	local attempt
	for attempt in $(seq 1 "$READINESS_ATTEMPTS"); do
		if ! systemctl is-active --quiet "$SERVICE_NAME"; then
			fail "systemd service stopped during startup wait (attempt $attempt/$READINESS_ATTEMPTS)"
		fi
		if curl --fail --silent --max-time 5 --output /dev/null "$HEALTH_LOCAL_URL" \
			&& curl --fail --silent --max-time 5 --output /dev/null -H 'Content-Type: application/json' -d '{}' "$HEALTH_API_URL"; then
			printf '[OK] Local readiness after attempt %d/%d\n' "$attempt" "$READINESS_ATTEMPTS"
			return 0
		fi
		sleep "$READINESS_INTERVAL_SECONDS"
	done
	fail "local Misskey readiness did not pass after $READINESS_ATTEMPTS attempts"
}

run_health_checks() {
	wait_for_readiness
	curl --fail --silent --show-error --max-time 10 --output /dev/null "$HEALTH_LOCAL_URL"
	curl --fail --silent --show-error --max-time 10 --output /dev/null -H 'Content-Type: application/json' -d '{}' "$HEALTH_API_URL"
	if [[ -n "$HEALTH_LAN_URL" ]]; then curl --fail --silent --show-error --max-time 10 --output /dev/null "$HEALTH_LAN_URL"; fi
	if [[ -n "$HEALTH_PUBLIC_URL" ]]; then curl --fail --silent --show-error --max-time 15 --output /dev/null "$HEALTH_PUBLIC_URL"; fi
	printf '[OK] HTTP/API health checks\n'
}

run_db_backup() {
	step 'PostgreSQL Backup'
	(( EUID == 0 )) || fail 'DB backup requires root'
	command -v pg_dump >/dev/null || fail 'pg_dump missing'
	command -v pg_restore >/dev/null || fail 'pg_restore missing'
	local -a info
	mapfile -t info < <(db_node info)
	((${#info[@]} == 3)) || fail 'could not read safe PostgreSQL metadata'
	local database=${info[0]} bytes=${info[1]} pg_version=${info[2]}
	[[ "$database" =~ ^[A-Za-z0-9_.-]+$ && "$bytes" =~ ^[0-9]+$ ]] || fail 'unsafe database metadata'
	install -d -o root -g root -m 0700 "$DB_BACKUP_DIR"
	local stamp final partial list metadata metadata_partial
	stamp=$(date -u +%Y%m%dT%H%M%SZ)
	final="$DB_BACKUP_DIR/$database-$stamp-$$.dump"
	partial="$final.partial"
	list="$partial.list"
	metadata="$final.metadata.tsv"
	metadata_partial="$partial.metadata"
	DB_PARTIAL=$partial
	printf 'Database : %s\nSize     : %s bytes\nFormat   : PostgreSQL custom\nOutput   : %s\n' "$database" "$bytes" "$final"
	confirm_yes 'バックアップを開始しますか？' || { printf 'Cancelled.\n'; return 0; }
	rm -f -- "$partial" "$list"
	if ! db_node dump "$partial"; then
		rm -f -- "$partial" "$list" "$metadata_partial"
		fail 'pg_dump failed; incomplete dump removed'
	fi
	if ! pg_restore --list "$partial" > "$list"; then
		rm -f -- "$partial" "$list" "$metadata_partial"
		fail 'pg_restore --list failed; invalid dump removed'
	fi
	local sha file_size entries
	sha=$(sha256sum "$partial" | awk '{ print $1 }')
	file_size=$(stat -c %s "$partial")
	entries=$(awk '!/^;/ && NF { count++ } END { print count + 0 }' "$list")
	(( entries > 0 )) || { rm -f -- "$partial" "$list" "$metadata_partial"; fail 'restore list has no entries'; }
	{
		printf 'status\tPASS\ncreated_at\t%s\ndatabase\t%s\nsource_database_bytes\t%s\npostgresql_version\t%s\nformat\tcustom\nfile\t%s\nfile_bytes\t%s\nsha256\t%s\nrestore_list_entries\t%s\n' \
			"$(date --iso-8601=seconds)" "$database" "$bytes" "$pg_version" "$final" "$file_size" "$sha" "$entries"
	} > "$metadata_partial"
	chmod 0600 "$partial" "$metadata_partial"
	mv -- "$partial" "$final"
	mv -- "$metadata_partial" "$metadata"
	DB_PARTIAL=''
	rm -f -- "$list"
	printf '\nBACKUP VALIDATION: PASS\nFile: %s\nBytes: %s\nSHA-256: %s\nRestore-list entries: %s\n' "$final" "$file_size" "$sha" "$entries"
}

history_is_rollback_capable() {
	local directory=$1
	[[ -f "$directory/metadata.tsv" \
		&& -f "$directory/pre-update-working-tree.patch" \
		&& -f "$directory/pre-update-untracked.list0" \
		&& -f "$directory/pre-update-untracked.tar.gz" \
		&& -f "$directory/pre-update-patch-manifest.tsv" \
		&& -f "$directory/pre-update-patch-series" \
		&& -f "$directory/pre-update-migrations.tsv" ]]
}

select_rollback_history() {
	local -a choices=()
	local directory index=1 selection old new status stamp
	while IFS= read -r directory; do
		history_is_rollback_capable "$directory" || continue
		choices+=("$directory")
		old=$(awk -F '\t' '$1 == "old_version" { print $2 }' "$directory/metadata.tsv")
		new=$(awk -F '\t' '$1 == "new_target" { print $2 }' "$directory/metadata.tsv")
		stamp=$(awk -F '\t' '$1 == "timestamp" { print $2 }' "$directory/metadata.tsv")
		if [[ -f "$directory/result.tsv" ]]; then
			status=$(awk -F '\t' '$1 == "health" { print $2 }' "$directory/result.tsv")
		else
			status='FAILED_OR_INCOMPLETE'
		fi
		printf ' [%d] %s\n     %s -> %s  %s\n' "$index" "$stamp" "$old" "$new" "${status:-UNKNOWN}"
		((index++))
	done < <(find "$STATE_DIR/backups" -mindepth 1 -maxdepth 1 -type d -print | sort -r)
	((${#choices[@]} > 0)) || fail 'no migration-aware v4/v5 rollback history is available'
	if [[ -n "$ROLLBACK_ID" ]]; then
		[[ "$ROLLBACK_ID" =~ ^[A-Za-z0-9._-]+$ ]] || fail 'unsafe rollback ID'
		BACKUP_DIR="$STATE_DIR/backups/$ROLLBACK_ID"
		history_is_rollback_capable "$BACKUP_DIR" || fail 'selected rollback history is incomplete'
		return
	fi
	[[ -t 0 ]] || fail '--rollback-id is required for non-interactive rollback'
	while true; do
		read -r -p "戻したい番号を選択してください [1-${#choices[@]}]: " selection
		if [[ "$selection" =~ ^[0-9]+$ ]] && (( selection >= 1 && selection <= ${#choices[@]} )); then
			BACKUP_DIR=${choices[selection - 1]}
			return
		fi
		printf '無効な選択です。\n'
	done
}

remove_manifest_managed_paths() {
	local manifest=$1 id filename description required introduced upstream sha added extra path
	[[ -f "$manifest" ]] || return 0
	while IFS=$'\t' read -r id filename description required introduced upstream sha added extra; do
		[[ "$id" == 'ID' || -z "$id" ]] && continue
		IFS=';' read -r -a paths <<< "$added"
		for path in "${paths[@]}"; do
			[[ -z "$path" ]] && continue
			safe_relative_path "$path" || fail "unsafe managed rollback path: $path"
			rm -f -- "$MISSKEY_DIR/$path"
		done
	done < "$manifest"
}

write_patch_state_files() {
	local directory=$1 manifest_name=$2 series_name=$3 count=$4 index patch
	(( count >= 0 && count <= ${#SERIES[@]} )) || fail "invalid patch-state count: $count"
	sed -n '1p' "$MANIFEST_FILE" > "$directory/$manifest_name"
	: > "$directory/$series_name"
	for ((index=0; index<count; index++)); do
		patch=${SERIES[index]}
		awk -F '\t' -v filename="$patch" '$2 == filename { print; found=1 } END { if (!found) exit 1 }' \
			"$MANIFEST_FILE" >> "$directory/$manifest_name" || fail "patch state metadata missing: $patch"
		printf '%s\n' "$patch" >> "$directory/$series_name"
	done
}

run_rollback() {
	step 'Migration-aware rollback selection'
	(( EUID == 0 )) || fail 'rollback requires root'
	select_rollback_history
	local expected_ledger="$BACKUP_DIR/pre-update-migrations.tsv" current_ledger="$BACKUP_DIR/rollback-current-migrations-$$.tsv"
	db_node ledger > "$current_ledger"
	chmod 0600 "$current_ledger"
	if ! cmp -s "$expected_ledger" "$current_ledger"; then
		printf 'DB migration差分を検出しました。sourceだけのrollbackは拒否します。\n' >&2
		fail 'migration-aware rollback refused (ledger differs)'
	fi
	local old_commit old_version expected_pnpm answer rollback_state
	old_commit=$(awk -F '\t' '$1 == "old_commit" { print $2 }' "$BACKUP_DIR/metadata.tsv")
	old_version=$(awk -F '\t' '$1 == "old_version" { print $2 }' "$BACKUP_DIR/metadata.tsv")
	[[ "$old_commit" =~ ^[0-9a-f]{40}$ ]] || fail 'rollback metadata has invalid old commit'
	SYSTEMD_MANAGED_DROPIN="/etc/systemd/system/$SERVICE_NAME.d/zz-takusuki-update5-start.conf"
	if [[ ! -f "$BACKUP_DIR/systemd-managed-dropin.state" && -e "$SYSTEMD_MANAGED_DROPIN" ]]; then
		fail 'selected history predates systemd state capture while a v5.1 managed drop-in is active'
	fi
	printf 'Rollback target: %s (%s)\nMigration ledger: IDENTICAL\n' "$old_version" "$old_commit"
	confirm_yes 'この履歴へrollbackしますか？' || { printf 'Cancelled.\n'; return 0; }
	step 'Stop service for rollback'
	systemctl stop "$SERVICE_NAME"
	step 'Restore pre-update source and user changes'
	as_misskey git -C "$MISSKEY_DIR" reset --hard HEAD
	remove_manifest_managed_paths "$STATE_DIR/current-patch-manifest.tsv"
	as_misskey git -C "$MISSKEY_DIR" checkout --detach "$old_commit"
	as_misskey git -C "$MISSKEY_DIR" reset --hard "$old_commit"
	if [[ -s "$BACKUP_DIR/pre-update-working-tree.patch" ]]; then
		as_misskey git -C "$MISSKEY_DIR" apply --binary < "$BACKUP_DIR/pre-update-working-tree.patch"
	fi
	tar -C "$MISSKEY_DIR" -xzf "$BACKUP_DIR/pre-update-untracked.tar.gz"
	expected_pnpm=$(node -e "const p=require(process.argv[1]).packageManager || ''; process.stdout.write(p.startsWith('pnpm@') ? p.slice(5) : '')" "$MISSKEY_DIR/package.json")
	[[ -n "$expected_pnpm" ]] || fail 'rollback packageManager missing'
	step 'Install and build rollback target'
	as_misskey env CI=true NODE_ENV=production corepack "pnpm@$expected_pnpm" --dir "$MISSKEY_DIR" install --frozen-lockfile --prefer-offline
	as_misskey env CI=true NODE_ENV=production corepack "pnpm@$expected_pnpm" --dir "$MISSKEY_DIR" run build
	db_node ledger > "$current_ledger"
	cmp -s "$expected_ledger" "$current_ledger" || fail 'migration ledger changed during rollback build'
	step 'Restore pre-update systemd start state'
	restore_systemd_managed_state "$BACKUP_DIR/systemd-managed-dropin.state"
	step 'Start and validate rollback target'
	systemctl start "$SERVICE_NAME"
	run_health_checks
	cp "$BACKUP_DIR/pre-update-patch-manifest.tsv" "$STATE_DIR/current-patch-manifest.tsv"
	cp "$BACKUP_DIR/pre-update-patch-series" "$STATE_DIR/current-patch-series"
	rollback_state="$STATE_DIR/rollbacks/$(date -u +%Y%m%dT%H%M%SZ)-$$-${BACKUP_DIR##*/}"
	install -d -o root -g root -m 0700 "$rollback_state"
	printf 'timestamp\t%s\nsource_history\t%s\nold_version\t%s\nold_commit\t%s\nmigration_ledger\tIDENTICAL\ninstall\tPASS\nbuild\tPASS\nservice\tPASS\nhealth\tPASS\n' \
		"$(date --iso-8601=seconds)" "$BACKUP_DIR" "$old_version" "$old_commit" > "$rollback_state/result.tsv"
	printf '\nROLLBACK COMPLETE: %s (%s)\nResult: %s\n' "$old_version" "$old_commit" "$rollback_state"
}

init_colors
if (( INTERACTIVE == 1 )); then interactive_menu; fi

if (( EUID == 0 )); then
	install -d -m 0700 "$LOG_DIR" "$STATE_DIR/backups" "$STATE_DIR/rollbacks"
else
	mkdir -p "$LOG_DIR" "$STATE_DIR/backups"
fi
if (( PATCH_ONLY == 0 )); then
	[[ ! -L "$STATE_DIR/.instance" && ! -L "$STATE_DIR/.lock" ]] || fail 'unsafe instance state marker'
	exec 9>"$STATE_DIR/.lock"
	flock -n 9 || fail 'another updater is using this state directory'
	if [[ -e "$STATE_DIR/.instance" ]]; then
		[[ "$(<"$STATE_DIR/.instance")" == "$INSTANCE_KEY" ]] || fail 'state directory belongs to a different Misskey instance'
	else
		printf '%s\n' "$INSTANCE_KEY" > "$STATE_DIR/.instance"
	fi
fi
LOG_FILE="$LOG_DIR/update-$(date -u +%Y%m%dT%H%M%SZ)-$$.log"
exec > >(tee -a "$LOG_FILE") 2>&1

printf 'Takusuki updater v%s\n' "$UPDATER_VERSION"
printf 'Mode=%s flavor=%s check=%d patch_only=%d\n' "$MODE" "$UPDATE_FLAVOR" "$CHECK_ONLY" "$PATCH_ONLY"

case "$MODE" in
	db-backup)
		resolve_service_start
		run_db_backup
		exit 0
		;;
	rollback)
		resolve_service_start
		resolve_instance_health
		run_rollback
		exit 0
		;;
esac

acquire_bundle

step 'Validate source directory and official remote'
[[ -d "$MISSKEY_DIR" ]] || fail "source directory missing: $MISSKEY_DIR"
[[ -e "$MISSKEY_DIR/.git" ]] || fail 'source directory is not a Git worktree'
[[ -f "$MISSKEY_DIR/package.json" ]] || fail 'package.json missing'
[[ -d "$MISSKEY_DIR/packages/backend" ]] || fail 'packages/backend missing'
REMOTE_URL=$(as_misskey git -C "$MISSKEY_DIR" remote get-url origin)
case "$REMOTE_URL" in
	https://github.com/misskey-dev/misskey.git|git@github.com:misskey-dev/misskey.git|ssh://git@github.com/misskey-dev/misskey.git)
		;;
	*)
		fail "unexpected origin; refusing reset: $REMOTE_URL"
		;;
esac

declare -A PATCH_ID PATCH_DESCRIPTION PATCH_REQUIRED PATCH_INTRODUCED PATCH_UPSTREAM PATCH_SHA PATCH_ADDED
declare -a SERIES
readonly TEMPORARY_PATCH=040-avatar-decoration-category-sort.patch
readonly STORAGE_PATCH=050-object-storage-consistency.patch
TEMPORARY_PRESENT=0
declare -a PATCH_MANAGED_PATHS

load_patch_metadata() {
	[[ -r "$SERIES_FILE" ]] || fail "series missing: $SERIES_FILE"
	[[ -r "$MANIFEST_FILE" ]] || fail "manifest missing: $MANIFEST_FILE"
	mapfile -t SERIES < <(sed -e 's/[[:space:]]*$//' -e '/^[[:space:]]*$/d' -e '/^[[:space:]]*#/d' "$SERIES_FILE")
	((${#SERIES[@]} > 0)) || fail 'patch series is empty'

	local id filename description required introduced upstream sha added extra
	while IFS=$'\t' read -r id filename description required introduced upstream sha added extra; do
		[[ "$id" == 'ID' ]] && continue
		[[ -z "$id" ]] && continue
		[[ -z "$extra" ]] || fail "manifest has unexpected extra field for $filename"
		safe_relative_path "$filename" || fail "unsafe patch filename: $filename"
		[[ "$sha" =~ ^[0-9a-f]{64}$ ]] || fail "invalid SHA256 for $filename"
		[[ -z "${PATCH_ID[$filename]:-}" ]] || fail "duplicate patch manifest row: $filename"
		PATCH_ID["$filename"]=$id
		PATCH_DESCRIPTION["$filename"]=$description
		PATCH_REQUIRED["$filename"]=$required
		PATCH_INTRODUCED["$filename"]=$introduced
		PATCH_UPSTREAM["$filename"]=$upstream
		PATCH_SHA["$filename"]=$sha
		PATCH_ADDED["$filename"]=$added
	done < "$MANIFEST_FILE"

	local patch actual index
	local -A seen=()
	for index in "${!SERIES[@]}"; do
		patch=${SERIES[index]}
		safe_relative_path "$patch" || fail "unsafe series entry: $patch"
		[[ -n "${PATCH_SHA[$patch]:-}" && -z "${seen[$patch]:-}" ]] || fail "invalid series entry: $patch"
		seen[$patch]=1
		[[ -r "$PATCH_DIR/$patch" ]] || fail "patch missing: $PATCH_DIR/$patch"
		actual=$(sha256sum "$PATCH_DIR/$patch" | awk '{print $1}')
		[[ "$actual" == "${PATCH_SHA[$patch]}" ]] || fail "patch SHA256 mismatch: $patch"
		if [[ "$patch" == "$TEMPORARY_PATCH" ]]; then
			if [[ "${PATCH_ID[$patch]}" != 040 || "${PATCH_REQUIRED[$patch]}" != temporary ]] \
				|| { (( index != ${#SERIES[@]} - 1 )) && [[ "${SERIES[index + 1]}" != "$STORAGE_PATCH" ]]; }; then
				fail 'unexpected temporary patch order'
			fi
			case "${PATCH_UPSTREAM[$patch]}" in pending-upstream|retired) ;; *) fail 'unknown 040 upstream status' ;; esac
			[[ -r "$PATCH_DIR/040-upstream-snapshots.txt" ]] || fail '040 snapshot allowlist missing'
			TEMPORARY_PRESENT=1
		else
			[[ "${PATCH_REQUIRED[$patch]}" == required ]] || fail "series contains a non-required patch: $patch"
		fi
	done
	(( ${#seen[@]} == ${#PATCH_ID[@]} )) || fail 'patch manifest and series inventories differ'
	if [[ "$BUNDLE_RELEASE_ID" == "$UPDATER_VERSION" ]]; then
		(( TEMPORARY_PRESENT == 1 && ${#SERIES[@]} == 6 )) || fail 'expected six patch definitions'
		[[ "${SERIES[4]}" == "$TEMPORARY_PATCH" && "${SERIES[5]}" == "$STORAGE_PATCH" ]] || fail 'unexpected final patch order'
	fi
}

load_patch_metadata

collect_patch_managed_paths() {
	local patch path existing
	PATCH_MANAGED_PATHS=()
	for patch in "${SERIES[@]}"; do
		while IFS= read -r path; do
			[[ -n "$path" && "$path" != '/dev/null' ]] || continue
			existing=0
			local known
			for known in "${PATCH_MANAGED_PATHS[@]}"; do [[ "$known" == "$path" ]] && existing=1; done
			((existing == 1)) || PATCH_MANAGED_PATHS+=("$path")
		done < <(awk '/^(---|\+\+\+) [ab]\// { value=$2; sub(/^[ab]\//, "", value); print value }' "$PATCH_DIR/$patch")
	done
}

managed_path_known() {
	local candidate=$1 path
	[[ "$candidate" == 'packages/frontend/assets/unknown.png' ]] && return 0
	for path in "${PATCH_MANAGED_PATHS[@]}"; do [[ "$path" == "$candidate" ]] && return 0; done
	return 1
}

managed_state_digest() {
	local root=$1 path
	for path in "${PATCH_MANAGED_PATHS[@]}"; do
		if [[ -L "$root/$path" ]]; then
			printf 'L\t%s\t%s\n' "$path" "$(readlink "$root/$path")"
		elif [[ -f "$root/$path" ]]; then
			printf 'F\t%s\t%s\t%s\n' "$path" "$(stat -c %a "$root/$path" | awk '{print substr($0,length($0)-2,1) % 2}')" "$(sha256sum "$root/$path" | awk '{print $1}')"
		elif [[ -e "$root/$path" ]]; then
			printf 'X\t%s\n' "$path"
		else
			printf 'A\t%s\n' "$path"
		fi
	done | sha256sum | awk '{print $1}'
}

classify_current_source() {
	step 'Classify current official base and managed patch state'
	local current_commit official_ref modified path work expected actual index match=-1
	as_misskey git -C "$MISSKEY_DIR" diff --cached --quiet || fail 'staged changes must be reviewed before updating'
	current_commit=$(as_misskey git -C "$MISSKEY_DIR" rev-parse HEAD)
	official_ref=$(as_misskey git -C "$MISSKEY_DIR" for-each-ref --format='%(refname)' --contains "$current_commit" refs/remotes/origin refs/tags | sed -n '1p')
	[[ -n "$official_ref" ]] || fail "current commit is not reachable from a fetched official ref: $current_commit"
	while IFS= read -r modified; do
		[[ -n "$modified" ]] || continue
		managed_path_known "$modified" || fail "unknown tracked source modification; preserve/review it before updating: $modified"
		if [[ "$modified" == 'packages/frontend/assets/unknown.png' ]]; then
			[[ -f "$MISSKEY_DIR/$modified" && "$(sha256sum "$MISSKEY_DIR/$modified" | awk '{print $1}')" == "$ASSET_ACTUAL" ]] \
				|| fail 'existing unknown.png differs from the managed canonical asset'
		fi
	done < <(as_misskey git -C "$MISSKEY_DIR" -c core.quotePath=false diff --name-only HEAD --)

	work=$(mktemp -d "${TMPDIR:-/tmp}/takusuki-update5-state.XXXXXXXX")
	TMP_WORKTREE=$work
	if (( EUID == 0 )); then chown "$MISSKEY_USER":"$MISSKEY_GROUP" "$work"; fi
	as_misskey git -C "$MISSKEY_DIR" worktree add --detach "$work/tree" "$current_commit" >/dev/null
	actual=$(managed_state_digest "$MISSKEY_DIR")
	for ((index=0; index<=${#SERIES[@]}; index++)); do
		expected=$(managed_state_digest "$work/tree")
		[[ "$actual" == "$expected" ]] && match=$index
		if ((index < ${#SERIES[@]})); then
			if ! as_misskey git -C "$work/tree" apply --whitespace=error-all "$PATCH_DIR/${SERIES[index]}" >"$work/apply.log" 2>&1; then
				((match >= 0)) && break
				cat "$work/apply.log" >&2
				as_misskey git -C "$MISSKEY_DIR" worktree remove --force "$work/tree" >/dev/null 2>&1 || true
				rm -rf -- "$work"
				fail "current-base patch series cannot be classified at ${SERIES[index]}"
			fi
		fi
	done
	as_misskey git -C "$MISSKEY_DIR" worktree remove --force "$work/tree" >/dev/null
	rm -rf -- "$work"
	TMP_WORKTREE=''
	((match >= 0)) || fail 'managed source paths do not match any supported contiguous patch state'
	SOURCE_PATCH_COUNT=$match
	case "$match" in
		0) SOURCE_STATE='official-unpatched' ;;
		3) SOURCE_STATE='001-010-020-applied' ;;
		4) SOURCE_STATE='001-010-020-030-applied' ;;
		5) SOURCE_STATE='001-010-020-030-040-applied' ;;
		6) SOURCE_STATE='001-010-020-030-040-050-applied' ;;
		*) SOURCE_STATE="supported-prefix-${match}-applied" ;;
	esac
	printf 'Source state: %s (%d/%d patches, base=%s via %s)\n' \
		"$SOURCE_STATE" "$SOURCE_PATCH_COUNT" "${#SERIES[@]}" "$current_commit" "$official_ref"
}

collect_patch_managed_paths

step 'Validate canonical asset'
[[ -s "$ASSET_FILE" ]] || fail "asset missing or empty: $ASSET_FILE"
[[ -r "$ASSET_HASH_FILE" ]] || fail "asset checksum file missing: $ASSET_HASH_FILE"
ASSET_EXPECTED=$(awk 'NR == 1 { print $1 }' "$ASSET_HASH_FILE")
[[ "$ASSET_EXPECTED" =~ ^[0-9a-f]{64}$ ]] || fail 'invalid asset SHA256 file'
ASSET_ACTUAL=$(sha256sum "$ASSET_FILE" | awk '{print $1}')
[[ "$ASSET_ACTUAL" == "$ASSET_EXPECTED" ]] || fail 'asset SHA256 mismatch'
[[ "$(file --brief --mime-type "$ASSET_FILE")" == 'image/png' ]] || fail 'canonical asset is not PNG'
printf 'Asset SHA256: %s (%s bytes)\n' "$ASSET_ACTUAL" "$(stat -c %s "$ASSET_FILE")"

step 'Fetch official refs and resolve target'
as_misskey git -C "$MISSKEY_DIR" fetch --prune origin '+refs/tags/*:refs/tags/*' '+refs/heads/*:refs/remotes/origin/*'
if [[ "$MODE" == 'tag-select' ]]; then
	mapfile -t STABLE_TAGS < <(as_misskey git -C "$MISSKEY_DIR" tag --list | awk '/^[0-9]{4}\.[0-9]+\.[0-9]+$/ { print }' | sort -Vr | head -n 40)
	((${#STABLE_TAGS[@]} > 0)) || fail 'no stable release tags found'
	printf '\n正式release tag（新しい順）:\n'
	for index in "${!STABLE_TAGS[@]}"; do printf ' [%2d] %s\n' "$((index + 1))" "${STABLE_TAGS[index]}"; done
	while true; do
		read -r -p "タグ番号を選んでください [1-${#STABLE_TAGS[@]}]: " selection
		if [[ "$selection" =~ ^[0-9]+$ ]] && (( selection >= 1 && selection <= ${#STABLE_TAGS[@]} )); then
			TARGET_VALUE=${STABLE_TAGS[selection - 1]}
			MODE='tag'
			break
		fi
		printf '無効な選択です。\n'
	done
fi
case "$MODE" in
	stable)
		TARGET_LABEL=$(as_misskey git -C "$MISSKEY_DIR" tag --list | awk '/^[0-9]{4}\.[0-9]+\.[0-9]+$/ { print }' | sort -V | tail -n 1)
		[[ -n "$TARGET_LABEL" ]] || fail 'no stable release tag found'
		TARGET_COMMIT=$(as_misskey git -C "$MISSKEY_DIR" rev-parse --verify "refs/tags/$TARGET_LABEL^{commit}")
		;;
	tag)
		TARGET_LABEL=$TARGET_VALUE
		TARGET_COMMIT=$(as_misskey git -C "$MISSKEY_DIR" rev-parse --verify "refs/tags/$TARGET_LABEL^{commit}") || fail "official tag not found: $TARGET_LABEL"
		;;
	master)
		TARGET_LABEL='origin/master'
		TARGET_COMMIT=$(as_misskey git -C "$MISSKEY_DIR" rev-parse --verify 'refs/remotes/origin/master^{commit}') || fail 'official origin/master not found'
		;;
	branch)
		as_misskey git check-ref-format --branch "$TARGET_VALUE" >/dev/null || fail 'invalid branch name'
		TARGET_LABEL="origin/$TARGET_VALUE"
		TARGET_COMMIT=$(as_misskey git -C "$MISSKEY_DIR" rev-parse --verify "refs/remotes/origin/$TARGET_VALUE^{commit}") || fail "official branch not found: $TARGET_VALUE"
		;;
	commit)
		TARGET_COMMIT=$(as_misskey git -C "$MISSKEY_DIR" rev-parse --verify "$TARGET_VALUE^{commit}") || fail "commit not found after official fetch: $TARGET_VALUE"
		[[ "$TARGET_COMMIT" == "$TARGET_VALUE" ]] || fail 'resolved commit differs from requested commit'
		OFFICIAL_CONTAINING_REF=$(as_misskey git -C "$MISSKEY_DIR" for-each-ref --format='%(refname)' --contains "$TARGET_COMMIT" refs/remotes/origin refs/tags | sed -n '1p')
		[[ -n "$OFFICIAL_CONTAINING_REF" ]] || fail 'commit is not reachable from any fetched official branch or tag'
		TARGET_LABEL="commit/$TARGET_COMMIT"
		printf 'Official reachability: %s\n' "$OFFICIAL_CONTAINING_REF"
		;;
esac
printf 'Resolved target: %s (%s)\n' "$TARGET_LABEL" "$TARGET_COMMIT"
CURRENT_VERSION=$(current_version)
TARGET_VERSION=$(as_misskey git -C "$MISSKEY_DIR" show "$TARGET_COMMIT:package.json" | node -e "let s=''; process.stdin.on('data', c => s += c).on('end', () => process.stdout.write(JSON.parse(s).version ?? 'UNKNOWN'))")
if [[ "$UPDATE_FLAVOR" == 'vanilla' ]]; then
	TARGET_COMPATIBILITY_STATUS='NOT_APPLICABLE_VANILLA_OFFICIAL'
elif [[ "$TARGET_VERSION" == "$BUNDLE_REFERENCE_VERSION" && "$TARGET_COMMIT" == "$BUNDLE_REFERENCE_COMMIT" ]]; then
	TARGET_COMPATIBILITY_STATUS='REFERENCE_VALIDATED'
else
	TARGET_COMPATIBILITY_STATUS='UNVERIFIED_TARGET_PATCH_PREFLIGHT_REQUIRED'
	printf '%sNOTICE: %s@%s is outside the bundle reference %s@%s.%s\n' \
		"$C_YELLOW" "$TARGET_VERSION" "$TARGET_COMMIT" "$BUNDLE_REFERENCE_VERSION" "$BUNDLE_REFERENCE_COMMIT" "$C_RESET"
	printf 'Patch applicability, build, migration, service, and health remain fail-closed gates; this is not prior compatibility validation.\n'
fi
CHANGE_DIRECTION='non-release'
if [[ "$CURRENT_VERSION" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+$ && "$TARGET_VERSION" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+$ ]]; then
	if [[ "$CURRENT_VERSION" == "$TARGET_VERSION" ]]; then
		CHANGE_DIRECTION='same-version'
	elif [[ "$(printf '%s\n%s\n' "$CURRENT_VERSION" "$TARGET_VERSION" | sort -V | head -n 1)" == "$TARGET_VERSION" ]]; then
		CHANGE_DIRECTION='downgrade'
	else
		CHANGE_DIRECTION='upgrade'
	fi
fi
printf 'Current version: %s\nTarget version : %s\nDirection      : %s\nUpdate mode    : %s\nCompatibility : %s\n' \
	"$CURRENT_VERSION" "$TARGET_VERSION" "$CHANGE_DIRECTION" "${UPDATE_FLAVOR^^}" "$TARGET_COMPATIBILITY_STATUS"
EXPECTED_PNPM=$(as_misskey git -C "$MISSKEY_DIR" show "$TARGET_COMMIT:package.json" | node -e "let s=''; process.stdin.on('data', c => s += c).on('end', () => { const p=JSON.parse(s).packageManager || ''; process.stdout.write(p.startsWith('pnpm@') ? p.slice(5) : ''); });")
[[ -n "$EXPECTED_PNPM" ]] || fail 'package.json has no pnpm packageManager'
if release_version_ge "$TARGET_VERSION" "$START_MJS_VERSION"; then
	TARGET_NODE_ENGINE=$(as_misskey git -C "$MISSKEY_DIR" show "$TARGET_COMMIT:packages/backend/package.json" \
		| node -e "let s=''; process.stdin.on('data', c => s += c).on('end', () => process.stdout.write(JSON.parse(s).engines?.node ?? ''))")
	[[ -n "$TARGET_NODE_ENGINE" ]] || fail "target $TARGET_VERSION does not declare packages/backend engines.node"
	SHELL_NODE_PATH=$(readlink -f "$(command -v node)")
	if ! node_satisfies_engine "$SHELL_NODE_PATH" "$TARGET_NODE_ENGINE"; then
		fail "Node.js $("$SHELL_NODE_PATH" --version) does not satisfy target requirement: $TARGET_NODE_ENGINE"
	fi
	printf 'Node.js requirement: %s satisfies %s\n' "$("$SHELL_NODE_PATH" --version)" "$TARGET_NODE_ENGINE"
fi

# Hash all three frontend inputs of the official Git tree before any patch.
# An unknown implementation, even one that reverse-applies, is not evidence.
avatar_sort_snapshot() {
	local tree=$1 commit=$2 path digest
	for path in utility/group-avatar-decorations.ts pages/avatar-decorations.vue pages/settings/avatar-decoration.vue; do
		digest=$(as_misskey git -C "$tree" show "$commit:packages/frontend/src/$path" | sha256sum) || return 1
		printf '%s  %s\n' "${digest%% *}" "$path"
	done
}

avatar_sort_is_upstream() {
	local snapshot digest
	snapshot=$(avatar_sort_snapshot "$1" "$2") || return 1
	digest=$(printf '%s\n' "$snapshot" | sha256sum)
	grep -Fxq "${digest%% *}" "$PATCH_DIR/040-upstream-snapshots.txt"
}

check_patch_series() {
	step 'Check target in an isolated official worktree'
	TMP_WORKTREE=$(mktemp -d "${TMPDIR:-/tmp}/takusuki-update5.XXXXXXXX")
	if (( EUID == 0 )); then
		chown "$MISSKEY_USER":"$MISSKEY_GROUP" "$TMP_WORKTREE"
	fi
	as_misskey git -C "$MISSKEY_DIR" worktree add --detach "$TMP_WORKTREE/tree" "$TARGET_COMMIT"

	local patch
	if [[ "$UPDATE_FLAVOR" == 'patched' ]]; then
		for patch in "${SERIES[@]}"; do
			printf 'Checking %s %s [%s; %s; %s]\n' \
				"${PATCH_ID[$patch]}" "$patch" "${PATCH_DESCRIPTION[$patch]}" \
				"${PATCH_INTRODUCED[$patch]}" "${PATCH_UPSTREAM[$patch]}"
			if [[ "$patch" == "$TEMPORARY_PATCH" ]]; then
				if avatar_sort_is_upstream "$TMP_WORKTREE/tree" "$TARGET_COMMIT"; then
					[[ -z "${PATCH_ID[$STORAGE_PATCH]:-}" ]] || fail '040 is upstream-equivalent. Review the bundle order before applying 050.'
					printf '040 UPSTREAM_EQUIVALENT: reviewed official frontend snapshot; skipping patch.\n'
					continue
				fi
				if [[ "${PATCH_UPSTREAM[$patch]}" == retired ]]; then
					printf '040 CONFLICT: retired patch requires a reviewed upstream snapshot.\n' >&2
					exit 20
				fi
			fi
			if [[ "$patch" == "$STORAGE_PATCH" ]] \
				&& as_misskey git -C "$TMP_WORKTREE/tree" apply --reverse --check "$PATCH_DIR/$patch" >/dev/null 2>&1; then
				fail '050 is already present in upstream. Review before retiring the patch.'
			fi
			if ! as_misskey git -C "$TMP_WORKTREE/tree" apply --check --whitespace=error-all "$PATCH_DIR/$patch"; then
				printf 'PATCH COMPATIBILITY FAILURE (CONFLICT): %s\n' "$patch" >&2
				exit 20
			fi
			as_misskey git -C "$TMP_WORKTREE/tree" apply --whitespace=error-all "$PATCH_DIR/$patch"
			((TARGET_PATCH_COUNT += 1))
		done
	else
		printf 'VANILLA: patch application and canonical asset replacement are disabled.\n'
	fi
	as_misskey git -C "$TMP_WORKTREE/tree" diff --check
	[[ -f "$TMP_WORKTREE/tree/packages/frontend/assets/unknown.png" ]] || fail 'frontend asset target path missing'
	if (( PATCH_ONLY == 0 )); then
		command -v corepack >/dev/null || fail 'corepack missing'
		# Verify the target-declared pnpm from the target worktree. Running this
		# against the live source would make cross-version updates fail when the
		# current and target packageManager/devEngines versions differ.
		# Expansion is intentionally done by the child Bash.
		# shellcheck disable=SC2016
		ACTUAL_PNPM=$(as_misskey bash -c 'cd -- "$1"; shift; exec corepack "$@"' \
			bash "$TMP_WORKTREE/tree" "pnpm@$EXPECTED_PNPM" --version)
		[[ "$ACTUAL_PNPM" == "$EXPECTED_PNPM" ]] || fail "pnpm mismatch: expected $EXPECTED_PNPM, got $ACTUAL_PNPM"
	fi
	if [[ "$UPDATE_FLAVOR" == 'patched' ]]; then
		printf 'PATCH PIPELINE CHECK PASS\n'
	else
		printf 'VANILLA TARGET CHECK PASS\n'
	fi
	as_misskey git -C "$MISSKEY_DIR" worktree remove --force "$TMP_WORKTREE/tree"
	rm -rf -- "$TMP_WORKTREE"
	TMP_WORKTREE=''
}

check_patch_series

if (( PATCH_ONLY == 1 )); then
	printf 'PATCH-ONLY CHECK COMPLETE: %s\n' "$TARGET_LABEL"
	exit 0
fi

classify_current_source

step 'Runtime preflight'
command -v node >/dev/null || fail 'node missing'
command -v corepack >/dev/null || fail 'corepack missing'
command -v git >/dev/null || fail 'git missing'
command -v curl >/dev/null || fail 'curl missing'
command -v file >/dev/null || fail 'file missing'
[[ -r /etc/os-release ]] || fail '/etc/os-release missing'
# shellcheck disable=SC1091
source /etc/os-release
[[ "${ID:-}" == 'ubuntu' ]] || fail "unsupported OS: ${ID:-UNKNOWN}; this release supports Ubuntu"
ARCHITECTURE=$(dpkg --print-architecture 2>/dev/null || uname -m)
case "$ARCHITECTURE" in amd64|arm64|x86_64|aarch64) : ;; *) fail "unsupported architecture: $ARCHITECTURE" ;; esac
AVAILABLE_KB=$(df -Pk "$MISSKEY_DIR" | awk 'NR == 2 { print $4 }')
(( AVAILABLE_KB >= MIN_FREE_KB )) || fail "insufficient disk: ${AVAILABLE_KB}KiB available, ${MIN_FREE_KB}KiB required"
printf 'Node=%s pnpm=%s free_kib=%s\n' "$(node --version)" "$ACTUAL_PNPM" "$AVAILABLE_KB"
if (( REQUIRE_ENV_FILE == 1 )); then
	[[ -r /root/.misskey.env || -r "$USER_ENV_FILE" ]] || fail 'required .misskey.env missing'
fi
validate_instance_service
build_systemd_start_plan
resolve_instance_health
if [[ -n "$TARGET_NODE_ENGINE" ]] && ! node_satisfies_engine "$SERVICE_NODE_PATH" "$TARGET_NODE_ENGINE"; then
	fail "systemd Node.js $("$SERVICE_NODE_PATH" --version) does not satisfy target requirement: $TARGET_NODE_ENGINE"
fi
printf 'systemd startup plan: %s (%s; current=%s; target=%s)\n' \
	"$SYSTEMD_PLAN_ACTION" "$SYSTEMD_PLAN_SUMMARY" "$SERVICE_START_STYLE" "$TARGET_START_STYLE"
mapfile -t DB_DIAGNOSTICS < <(db_node diagnostics)
((${#DB_DIAGNOSTICS[@]} == 5)) || fail 'PostgreSQL/PGroonga/Redis diagnostics failed'
printf 'OS=%s architecture=%s service=%s PostgreSQL/PGroonga/migrations connected\n' \
	"${PRETTY_NAME:-Ubuntu}" "$ARCHITECTURE" "$SERVICE_NAME"
printf '  %s\n' "${DB_DIAGNOSTICS[@]}"
UNTRACKED_COUNT=$(as_misskey git -C "$MISSKEY_DIR" ls-files --others --exclude-standard | wc -l)
printf 'Source=%s untracked_preserved=%s rollback_state=%s\n' "$SOURCE_STATE" "$UNTRACKED_COUNT" "$STATE_DIR"

if [[ "$(as_misskey git -C "$MISSKEY_DIR" rev-parse HEAD)" == "$TARGET_COMMIT" ]]; then
	if [[ "$UPDATE_FLAVOR" == 'patched' ]] && (( SOURCE_PATCH_COUNT == TARGET_PATCH_COUNT )); then
		printf 'ALREADY APPLIED: official %s@%s with all %d managed patches. No reset, build, migration, or service restart was performed.\n' \
			"$TARGET_VERSION" "$TARGET_COMMIT" "$TARGET_PATCH_COUNT"
		exit 0
	elif [[ "$UPDATE_FLAVOR" == 'vanilla' ]] && (( SOURCE_PATCH_COUNT == 0 )); then
		printf 'ALREADY APPLIED VANILLA: exact official %s@%s with no managed patches. No reset, build, migration, or service restart was performed.\n' \
			"$TARGET_VERSION" "$TARGET_COMMIT"
		exit 0
	fi
fi

if (( CHECK_ONLY == 1 )); then
	printf 'DRY RUN COMPLETE: no service stop, patch application, build, migration, or restart occurred.\n'
	exit 0
fi

printf '\n%sDBバックアップは自動取得しません。必要な場合はメニュー5 / --db-backupを先に実行してください。%s\n' "$C_YELLOW" "$C_RESET"
if [[ "$UPDATE_FLAVOR" == 'vanilla' ]]; then
	printf '%s更新モード: VANILLA — 現在の卓すきー独自改変を除去し、公式%sをパッチなしで構築します。%s\n' \
		"$C_YELLOW" "$TARGET_VERSION" "$C_RESET"
	for patch in "${SERIES[@]}"; do printf '  %s SKIPPED  %s\n' "${PATCH_ID[$patch]}" "${PATCH_DESCRIPTION[$patch]}"; done
	printf 'DB、Redis、.config/default.yml、uploads、無関係な未追跡ファイルは削除しません。\n'
fi
if (( BACKUP_CONFIRMED == 1 )); then printf 'NOTICE: --backup-confirmed is accepted only for v3 CLI compatibility and is not required.\n'; fi
if (( INTERACTIVE == 1 )); then
	case "$MODE:$CHANGE_DIRECTION" in
		master:*)
			printf '%sWARNING: masterはstable releaseではなく、開発中コードを含む可能性があります。%s\n' "$C_RED" "$C_RESET"
			read -r -p 'masterへ強制リセットするには「master」と入力してください: ' answer
			[[ "$answer" == 'master' ]] || fail 'master reset confirmation did not match'
			;;
		*:downgrade)
			printf '%sこれはダウングレードです。新versionで適用済みのDB migrationと古いsourceは非互換になる可能性があります。%s\n' "$C_RED" "$C_RESET"
			read -r -p '続行するには「DOWNGRADE」と入力してください: ' answer
			[[ "$answer" == 'DOWNGRADE' ]] || fail 'downgrade confirmation did not match'
			;;
		*) confirm_yes "$CURRENT_VERSION → $TARGET_VERSION (${UPDATE_FLAVOR^^}) にアップデートしますか？" || { printf 'Cancelled.\n'; exit 0; } ;;
	esac
	ASSUME_YES=1
else
	(( ASSUME_YES == 1 )) || fail 'actual non-interactive update requires --yes'
	if [[ "$CHANGE_DIRECTION" == 'downgrade' ]]; then
		(( ALLOW_DOWNGRADE == 1 )) || fail 'CLI downgrade requires --allow-downgrade together with --yes'
	fi
fi

step 'Write pre-update metadata (no secret values)'
BACKUP_DIR="$STATE_DIR/backups/$(date -u +%Y%m%dT%H%M%SZ)-$$-${TARGET_LABEL//\//_}"
install -d -o root -g "$MISSKEY_GROUP" -m 0750 "$BACKUP_DIR"
OLD_COMMIT=$(as_misskey git -C "$MISSKEY_DIR" rev-parse HEAD)
OLD_VERSION=$(node -e "process.stdout.write(require(process.argv[1]).version)" "$MISSKEY_DIR/package.json")
DEFAULT_YML_SHA=$(sha256sum "$MISSKEY_DIR/.config/default.yml" | awk '{print $1}')
{
	printf 'updater_version\t%s\n' "$UPDATER_VERSION"
	printf 'update_mode\t%s\n' "${UPDATE_FLAVOR^^}"
	printf 'timestamp\t%s\n' "$(date --iso-8601=seconds)"
	printf 'old_version\t%s\n' "$OLD_VERSION"
	printf 'old_commit\t%s\n' "$OLD_COMMIT"
	printf 'new_target\t%s\n' "$TARGET_LABEL"
	printf 'new_official_commit\t%s\n' "$TARGET_COMMIT"
	printf 'target_version\t%s\n' "$TARGET_VERSION"
	printf 'change_direction\t%s\n' "$CHANGE_DIRECTION"
	printf 'service_state\t%s\n' "$(systemctl is-active "$SERVICE_NAME" || true)"
	printf 'node\t%s\n' "$(node --version)"
	printf 'pnpm\t%s\n' "$ACTUAL_PNPM"
	printf 'bundle_asset_sha256\t%s\n' "$ASSET_ACTUAL"
	printf 'asset_install\t%s\n' "$([[ "$UPDATE_FLAVOR" == 'patched' ]] && printf MANAGED || printf SKIPPED_VANILLA)"
	printf 'default_yml_sha256\t%s\n' "$DEFAULT_YML_SHA"
	printf 'systemd_unit_sha256\t%s\n' "$(systemctl cat "$SERVICE_NAME" --no-pager | sha256sum | awk '{print $1}')"
	printf 'systemd_start_style_old\t%s\n' "$SERVICE_START_STYLE"
	printf 'systemd_start_style_new\t%s\n' "$TARGET_START_STYLE"
	printf 'systemd_plan_action\t%s\n' "$SYSTEMD_PLAN_ACTION"
	printf 'systemd_node\t%s\n' "$SERVICE_NODE_PATH"
	printf 'bundle_release_id\t%s\n' "$BUNDLE_RELEASE_ID"
	printf 'bundle_format_version\t%s\n' "$BUNDLE_FORMAT_VERSION"
	printf 'bundle_reference_version\t%s\n' "$BUNDLE_REFERENCE_VERSION"
	printf 'bundle_reference_commit\t%s\n' "$BUNDLE_REFERENCE_COMMIT"
	printf 'target_compatibility_status\t%s\n' "$TARGET_COMPATIBILITY_STATUS"
	printf 'source_state\t%s\n' "$SOURCE_STATE"
	if [[ -n "${POSTGRESQL_CONF:-}" && -r "$POSTGRESQL_CONF" ]]; then
		printf 'postgresql_conf_sha256\t%s\n' "$(sha256sum "$POSTGRESQL_CONF" | awk '{print $1}')"
	else
		printf 'postgresql_conf_sha256\tUNAVAILABLE\n'
	fi
} > "$BACKUP_DIR/metadata.tsv"
install -m 0600 "$MISSKEY_DIR/.config/default.yml" "$BACKUP_DIR/default.yml"
systemctl cat "$SERVICE_NAME" --no-pager > "$BACKUP_DIR/systemd-unit.txt"
chmod 0600 "$BACKUP_DIR/systemd-unit.txt"
backup_systemd_managed_state
if [[ -r /root/.misskey.env ]]; then install -m 0600 /root/.misskey.env "$BACKUP_DIR/root-misskey.env"; fi
if [[ -r "$USER_ENV_FILE" ]]; then install -m 0600 "$USER_ENV_FILE" "$BACKUP_DIR/user-misskey.env"; fi
cp "$SERIES_FILE" "$MANIFEST_FILE" "$BACKUP_DIR/"
# The current checkout is authoritative; an older history may describe a different prefix.
write_patch_state_files "$BACKUP_DIR" pre-update-patch-manifest.tsv pre-update-patch-series "$SOURCE_PATCH_COUNT"
# The updater is root, while Git intentionally runs as the Misskey account. Let
# the root shell own the redirection so Git never needs directory write access.
as_misskey git -C "$MISSKEY_DIR" diff --binary > "$BACKUP_DIR/pre-update-working-tree.patch"
as_misskey git -C "$MISSKEY_DIR" diff > "$BACKUP_DIR/pre-update-tracked.patch"
as_misskey git -C "$MISSKEY_DIR" diff --name-only > "$BACKUP_DIR/pre-update-tracked-paths.txt"
as_misskey git -C "$MISSKEY_DIR" ls-files --others --exclude-standard -z > "$BACKUP_DIR/pre-update-untracked.list0"
tar -C "$MISSKEY_DIR" --null --verbatim-files-from --files-from="$BACKUP_DIR/pre-update-untracked.list0" -czf "$BACKUP_DIR/pre-update-untracked.tar.gz"
db_node ledger > "$BACKUP_DIR/pre-update-migrations.tsv"
sha256sum "$BACKUP_DIR/pre-update-migrations.tsv" | awk '{ print $1 }' > "$BACKUP_DIR/pre-update-migrations.sha256"
chmod 0600 "$BACKUP_DIR"/*

step 'Final no-return checkpoint: all compatibility, recovery, DB, Redis, disk, and source-state checks passed'
printf 'The next step stops %s. Recovery metadata: %s\n' "$SERVICE_NAME" "$BACKUP_DIR"
step 'Stop service after all compatibility checks pass'
UPDATE_STARTED_EPOCH=$(date +%s)
SERVICE_STOP_EPOCH=$UPDATE_STARTED_EPOCH
systemctl stop "$SERVICE_NAME"
[[ "$(systemctl is-active "$SERVICE_NAME" || true)" != 'active' ]] || fail 'service did not stop'

step 'Restore exact official source without broad git clean'
as_misskey git -C "$MISSKEY_DIR" reset --hard HEAD
remove_manifest_managed_paths "$STATE_DIR/current-patch-manifest.tsv"
for patch in "${SERIES[@]}"; do
	IFS=';' read -r -a managed_paths <<< "${PATCH_ADDED[$patch]:-}"
	for managed_path in "${managed_paths[@]}"; do
		[[ -z "$managed_path" ]] && continue
		safe_relative_path "$managed_path" || fail "unsafe managed path: $managed_path"
		rm -f -- "$MISSKEY_DIR/$managed_path"
	done
done
as_misskey git -C "$MISSKEY_DIR" checkout --detach "$TARGET_COMMIT"
as_misskey git -C "$MISSKEY_DIR" reset --hard "$TARGET_COMMIT"
as_misskey git -C "$MISSKEY_DIR" submodule update --init --recursive
install -o "$MISSKEY_USER" -g "$MISSKEY_GROUP" -m 0600 "$BACKUP_DIR/default.yml" "$MISSKEY_DIR/.config/default.yml"
[[ "$(sha256sum "$MISSKEY_DIR/.config/default.yml" | awk '{print $1}')" == "$DEFAULT_YML_SHA" ]] || fail '.config/default.yml preservation failed'

step 'Apply selected source mode'
if [[ "$UPDATE_FLAVOR" == 'patched' ]]; then
	for ((index=0; index<TARGET_PATCH_COUNT; index++)); do
		patch=${SERIES[index]}
		as_misskey git -C "$MISSKEY_DIR" apply --check --whitespace=error-all "$PATCH_DIR/$patch" || {
			printf 'PATCH COMPATIBILITY FAILURE: %s\n' "$patch" >&2
			exit 20
		}
		as_misskey git -C "$MISSKEY_DIR" apply --whitespace=error-all "$PATCH_DIR/$patch"
		printf '%s\t%s\t%s\n' "${PATCH_ID[$patch]}" "$patch" "${PATCH_SHA[$patch]}" | tee -a "$BACKUP_DIR/applied-patches.tsv"
	done
else
	printf 'VANILLA\tSKIPPED_ALL_PATCHES\tOFFICIAL_SOURCE_ONLY\n' > "$BACKUP_DIR/applied-patches.tsv"
fi
as_misskey git -C "$MISSKEY_DIR" diff --check
as_misskey git -C "$MISSKEY_DIR" status --short
as_misskey git -C "$MISSKEY_DIR" diff --stat
classify_current_source
if [[ "$UPDATE_FLAVOR" == 'patched' ]]; then
	(( SOURCE_PATCH_COUNT == TARGET_PATCH_COUNT )) || fail 'partial patch state detected after application'
else
	(( SOURCE_PATCH_COUNT == 0 )) || fail 'managed patch residue detected in Vanilla source'
fi

if [[ "$UPDATE_FLAVOR" == 'patched' ]]; then
	step 'Install canonical asset'
	install -o "$MISSKEY_USER" -g "$MISSKEY_GROUP" -m 0644 "$ASSET_FILE" "$MISSKEY_DIR/packages/frontend/assets/unknown.png"
	[[ "$(sha256sum "$MISSKEY_DIR/packages/frontend/assets/unknown.png" | awk '{print $1}')" == "$ASSET_ACTUAL" ]] || fail 'installed asset checksum mismatch'
else
	step 'Retain exact official Vanilla asset'
	as_misskey git -C "$MISSKEY_DIR" diff --quiet -- packages/frontend/assets/unknown.png || fail 'Vanilla asset differs from official target'
fi

step 'Install dependencies and build'
as_misskey env CI=true NODE_ENV=production corepack "pnpm@$EXPECTED_PNPM" --dir "$MISSKEY_DIR" install --frozen-lockfile --prefer-offline
as_misskey env CI=true NODE_ENV=production corepack "pnpm@$EXPECTED_PNPM" --dir "$MISSKEY_DIR" run build
[[ -f "$MISSKEY_DIR/packages/backend/built/config.js" ]] || fail 'packages/backend/built/config.js missing after build'

step 'Run migration (fail-closed; DB backup is an independent operation)'
MIGRATION_STARTED=1
as_misskey env CI=true NODE_ENV=production corepack "pnpm@$EXPECTED_PNPM" --dir "$MISSKEY_DIR" run migrate

step 'Apply the verified version-aware systemd start plan'
apply_systemd_start_plan

step 'Start service and perform bounded health checks'
systemctl start "$SERVICE_NAME"
systemctl is-active --quiet "$SERVICE_NAME" || fail 'systemd service is not active'
run_health_checks
SERVICE_START_EPOCH=$(date +%s)
DOWNTIME_SECONDS=$((SERVICE_START_EPOCH - SERVICE_STOP_EPOCH))

if [[ "$UPDATE_FLAVOR" == 'patched' ]]; then
	write_patch_state_files "$STATE_DIR" current-patch-manifest.tsv current-patch-series "$TARGET_PATCH_COUNT"
else
	write_patch_state_files "$STATE_DIR" current-patch-manifest.tsv current-patch-series 0
fi
db_node ledger > "$BACKUP_DIR/post-update-migrations.tsv"
sha256sum "$BACKUP_DIR/post-update-migrations.tsv" | awk '{ print $1 }' > "$BACKUP_DIR/post-update-migrations.sha256"
{
	printf 'timestamp\t%s\n' "$(date --iso-8601=seconds)"
	printf 'old_version\t%s\n' "$OLD_VERSION"
	printf 'new_version\t%s\n' "$(node -e "process.stdout.write(require(process.argv[1]).version)" "$MISSKEY_DIR/package.json")"
	printf 'old_commit\t%s\n' "$OLD_COMMIT"
	printf 'new_official_commit\t%s\n' "$TARGET_COMMIT"
	printf 'update_mode\t%s\n' "${UPDATE_FLAVOR^^}"
	printf 'target_compatibility_status\t%s\n' "$TARGET_COMPATIBILITY_STATUS"
	printf 'bundle_asset_sha256\t%s\n' "$ASSET_ACTUAL"
	printf 'default_yml_preserved\tPASS\n'
	printf 'install\tPASS\n'
	printf 'build\tPASS\n'
	printf 'migration\tPASS\n'
	printf 'service\tPASS\n'
	printf 'health\tPASS\n'
	printf 'service_downtime_seconds\t%s\n' "$DOWNTIME_SECONDS"
} > "$BACKUP_DIR/result.tsv"

printf '\n============================================================\n 更新完了\n============================================================\n'
printf '旧Version : %s\n新Version : %s\nMode        : %s\nCompatibility: %s\n\n' \
	"$OLD_VERSION" "$(current_version)" "${UPDATE_FLAVOR^^}" "$TARGET_COMPATIBILITY_STATUS"
if [[ "$UPDATE_FLAVOR" == 'patched' ]]; then
	for patch in "${SERIES[@]}"; do printf 'Patch [OK] %s %s\n' "${PATCH_ID[$patch]}" "${PATCH_DESCRIPTION[$patch]}"; done
else
	printf 'Patch [SKIPPED] Vanilla official source\n'
fi
printf '\nInstall   : PASS\nBuild     : PASS\nMigration : PASS\nService   : PASS\nHealth    : PASS\n停止時間 : %s秒\nMetadata : %s\nLog      : %s\n' "$DOWNTIME_SECONDS" "$BACKUP_DIR" "$LOG_FILE"

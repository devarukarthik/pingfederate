#!/usr/bin/env bash
# =============================================================================
#  pingfed-upgrade.sh
#  Production-grade in-place upgrade: PingFederate 11.x  ->  12.3
#
#  Steps performed:
#    1. Pre-flight (root/user, disk, paths)
#    2. Java version check (JDK 17 required for PF 12.x)
#    3. Detect running PingFederate service
#    4. Graceful stop with hard-kill fallback
#    5. Timestamped, checksummed backup of source PF_HOME
#    6. Run the destination-version upgrade utility against the source
#    7. Post-upgrade verification (version, ports, logs)
#
#  Usage:
#     sudo ./pingfed-upgrade.sh
#
#  All knobs are environment variables (see Configuration block below).
#  Exits non-zero on any failure. Every step is logged to LOG_FILE.
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'
umask 027

# -----------------------------------------------------------------------------
# Configuration (override via env vars; safe defaults for prod-style layout)
# -----------------------------------------------------------------------------
SOURCE_PF_HOME="${SOURCE_PF_HOME:-/opt/pingfederate-11.3/pingfederate}"
TARGET_PF_HOME="${TARGET_PF_HOME:-/opt/pingfederate-12.3/pingfederate}"
BACKUP_DIR="${BACKUP_DIR:-/opt/pingfederate-backups}"
LOG_DIR="${LOG_DIR:-/var/log/pingfederate-upgrade}"

# PF 12.x mandates Java 17. Bump only if Ping releases a new requirement.
REQUIRED_JAVA_MAJOR="${REQUIRED_JAVA_MAJOR:-17}"

# Service / process discovery
SERVICE_NAME="${SERVICE_NAME:-pingfederate}"
PF_RUN_USER="${PF_RUN_USER:-pingfederate}"
ADMIN_PORT="${ADMIN_PORT:-9999}"
RUNTIME_PORT="${RUNTIME_PORT:-9031}"
HEARTBEAT_PATH="${HEARTBEAT_PATH:-/pf/heartbeat.ping}"

# Stop / start tunables
STOP_TIMEOUT_SECS="${STOP_TIMEOUT_SECS:-180}"
START_VERIFY_TIMEOUT_SECS="${START_VERIFY_TIMEOUT_SECS:-300}"

# Behavior toggles
SKIP_BACKUP="${SKIP_BACKUP:-false}"        # not recommended in prod
START_AFTER_UPGRADE="${START_AFTER_UPGRADE:-false}"
DRY_RUN="${DRY_RUN:-false}"
NON_INTERACTIVE="${NON_INTERACTIVE:-false}"

# Free-disk-space guard for backup target (in MB). Default 2 GB.
MIN_FREE_MB="${MIN_FREE_MB:-2048}"

# -----------------------------------------------------------------------------
# Derived
# -----------------------------------------------------------------------------
TS="$(date +%Y%m%d-%H%M%S)"
LOG_FILE="${LOG_DIR}/pingfed-upgrade-${TS}.log"
BACKUP_FILE="${BACKUP_DIR}/pingfederate-$(basename "$(dirname "${SOURCE_PF_HOME}")")-${TS}.tar.gz"
UPGRADE_TOOL="${TARGET_PF_HOME}/upgrade/bin/upgrade.sh"

# -----------------------------------------------------------------------------
# Logging helpers
# -----------------------------------------------------------------------------
mkdir -p "${LOG_DIR}" 2>/dev/null || true
: > "${LOG_FILE}" 2>/dev/null || { echo "Cannot write to ${LOG_FILE}" >&2; exit 1; }

_log()  { printf '[%s] [%-5s] %s\n' "$(date '+%F %T')" "$1" "${*:2}" | tee -a "${LOG_FILE}"; }
log()   { _log INFO  "$*"; }
warn()  { _log WARN  "$*" >&2; }
err()   { _log ERROR "$*" >&2; }
die()   { err "$*"; exit 1; }

banner() {
  log "============================================================"
  log "  $*"
  log "============================================================"
}

run() {
  if [[ "${DRY_RUN}" == "true" ]]; then
    log "[DRY-RUN] $*"
  else
    log "RUN: $*"
    eval "$@"
  fi
}

confirm() {
  [[ "${NON_INTERACTIVE}" == "true" ]] && return 0
  local prompt="${1:-Proceed?} [y/N] "
  read -r -p "${prompt}" reply
  [[ "${reply}" =~ ^[Yy]$ ]] || die "Aborted by operator."
}

on_error() {
  local exit_code=$?
  err "Upgrade FAILED at line ${BASH_LINENO[0]} (exit=${exit_code})."
  err "Inspect log: ${LOG_FILE}"
  if [[ -f "${BACKUP_FILE}" ]]; then
    err "Source backup retained at: ${BACKUP_FILE}"
    err "Rollback: stop new install, restore tarball over ${SOURCE_PF_HOME}, restart."
  fi
  exit "${exit_code}"
}
trap on_error ERR

# =============================================================================
# Step 0: Pre-flight
# =============================================================================
preflight() {
  banner "Step 0/6  Pre-flight checks"

  log "Source PF_HOME : ${SOURCE_PF_HOME}"
  log "Target PF_HOME : ${TARGET_PF_HOME}"
  log "Backup dir     : ${BACKUP_DIR}"
  log "Log file       : ${LOG_FILE}"
  log "Dry run        : ${DRY_RUN}"

  [[ -d "${SOURCE_PF_HOME}" ]] || die "Source PF_HOME not found: ${SOURCE_PF_HOME}"
  [[ -d "${TARGET_PF_HOME}" ]] || die "Target PF_HOME not found: ${TARGET_PF_HOME}"
  [[ -x "${UPGRADE_TOOL}"   ]] || die "Upgrade utility missing or not executable: ${UPGRADE_TOOL}"

  # Same major-family check: refuse if source already at 12+
  local src_ver
  src_ver="$(detect_pf_version "${SOURCE_PF_HOME}" || true)"
  log "Detected source version: ${src_ver:-unknown}"
  if [[ "${src_ver}" =~ ^12\. ]]; then
    die "Source already on 12.x — nothing to upgrade."
  fi

  local tgt_ver
  tgt_ver="$(detect_pf_version "${TARGET_PF_HOME}" || true)"
  log "Detected target version: ${tgt_ver:-unknown}"
  [[ "${tgt_ver}" =~ ^12\. ]] || warn "Target version does not look like 12.x (got '${tgt_ver}')."

  # Free-space guard on backup volume
  mkdir -p "${BACKUP_DIR}"
  local free_mb
  free_mb="$(df -Pm "${BACKUP_DIR}" | awk 'NR==2{print $4}')"
  log "Free space on ${BACKUP_DIR}: ${free_mb} MB (min required ${MIN_FREE_MB} MB)"
  (( free_mb >= MIN_FREE_MB )) || die "Insufficient free space on ${BACKUP_DIR}."

  # Require running as the PF service user OR root (so we can stop/start)
  if [[ "$(id -un)" != "${PF_RUN_USER}" && "$(id -u)" -ne 0 ]]; then
    warn "Running as '$(id -un)'. Recommended: '${PF_RUN_USER}' or root."
  fi

  log "Pre-flight OK."
}

# =============================================================================
# Step 1: Java version check
# =============================================================================
check_java() {
  banner "Step 1/6  Java version check (require JDK ${REQUIRED_JAVA_MAJOR})"

  command -v java >/dev/null 2>&1 || die "java not on PATH. Install JDK ${REQUIRED_JAVA_MAJOR}."

  # Capture full -version output for the audit trail
  java -version 2>&1 | tee -a "${LOG_FILE}" >/dev/null

  # Parse major version (handles 1.8.x and 11+, 17+ schemes)
  local raw major
  raw="$(java -version 2>&1 | awk -F\" '/version/ {print $2; exit}')"
  if [[ "${raw}" =~ ^1\.([0-9]+) ]]; then
    major="${BASH_REMATCH[1]}"
  else
    major="${raw%%.*}"
  fi

  log "Detected Java major version: ${major} (full: ${raw})"
  (( major == REQUIRED_JAVA_MAJOR )) \
    || die "Java ${REQUIRED_JAVA_MAJOR} is required for PingFederate 12.x; found ${major}."

  if [[ -z "${JAVA_HOME:-}" ]]; then
    warn "JAVA_HOME is not set. PingFederate start scripts work better with it exported."
  else
    log "JAVA_HOME = ${JAVA_HOME}"
  fi
}

# =============================================================================
# Step 2: Detect current PF service
# =============================================================================
check_service_status() {
  banner "Step 2/6  Detect running PingFederate"

  PF_RUNNING=false
  PF_PID=""

  # 2a. systemd
  if command -v systemctl >/dev/null 2>&1 \
     && systemctl list-unit-files 2>/dev/null | grep -q "^${SERVICE_NAME}\.service"; then
    log "Found systemd unit '${SERVICE_NAME}.service'."
    if systemctl is-active --quiet "${SERVICE_NAME}"; then
      PF_RUNNING=true
      log "systemd reports ${SERVICE_NAME}: ACTIVE"
    else
      log "systemd reports ${SERVICE_NAME}: inactive"
    fi
  fi

  # 2b. Process scan as a backup (covers init.d / manual run.sh starts)
  local pids
  pids="$(pgrep -f "run.properties.*${SOURCE_PF_HOME}|${SOURCE_PF_HOME}/bin/run\.sh" 2>/dev/null || true)"
  if [[ -n "${pids}" ]]; then
    PF_RUNNING=true
    PF_PID="$(echo "${pids}" | head -n1)"
    log "PingFederate process(es) found: ${pids// /, } (using primary PID ${PF_PID})"
  fi

  # 2c. Port probe
  for p in "${ADMIN_PORT}" "${RUNTIME_PORT}"; do
    if (echo > "/dev/tcp/127.0.0.1/${p}") >/dev/null 2>&1; then
      log "Port ${p} is OPEN — service appears to be listening."
      PF_RUNNING=true
    else
      log "Port ${p} is closed."
    fi
  done

  if [[ "${PF_RUNNING}" == "true" ]]; then
    log "Status: PingFederate IS RUNNING."
  else
    log "Status: PingFederate is NOT running."
  fi
}

# =============================================================================
# Step 3: Stop service
# =============================================================================
stop_service() {
  banner "Step 3/6  Stop PingFederate"

  if [[ "${PF_RUNNING}" != "true" ]]; then
    log "Nothing to stop."
    return 0
  fi

  confirm "About to stop PingFederate at ${SOURCE_PF_HOME}. Continue?"

  # Prefer systemd if available
  if command -v systemctl >/dev/null 2>&1 \
     && systemctl list-unit-files 2>/dev/null | grep -q "^${SERVICE_NAME}\.service"; then
    run "systemctl stop ${SERVICE_NAME}"
  elif [[ -x "${SOURCE_PF_HOME}/sbin/pingfederate.sh" ]]; then
    run "sudo -n -u ${PF_RUN_USER} '${SOURCE_PF_HOME}/sbin/pingfederate.sh' stop || '${SOURCE_PF_HOME}/sbin/pingfederate.sh' stop"
  elif [[ -n "${PF_PID}" ]]; then
    run "kill -TERM ${PF_PID}"
  else
    warn "No stop hook found — relying on port-close polling."
  fi

  # Wait for ports to close
  local waited=0
  while (( waited < STOP_TIMEOUT_SECS )); do
    local open=0
    for p in "${ADMIN_PORT}" "${RUNTIME_PORT}"; do
      (echo > "/dev/tcp/127.0.0.1/${p}") >/dev/null 2>&1 && open=1
    done
    [[ "${open}" -eq 0 ]] && { log "Service stopped after ${waited}s."; return 0; }
    sleep 5
    waited=$((waited + 5))
    log "  ...waiting (${waited}/${STOP_TIMEOUT_SECS}s)"
  done

  # Hard kill as last resort
  warn "Graceful stop timed out after ${STOP_TIMEOUT_SECS}s. Sending SIGKILL."
  local stragglers
  stragglers="$(pgrep -f "${SOURCE_PF_HOME}" || true)"
  [[ -n "${stragglers}" ]] && run "kill -9 ${stragglers}"
  sleep 5
  pgrep -f "${SOURCE_PF_HOME}" >/dev/null 2>&1 \
    && die "PingFederate processes still alive after SIGKILL." \
    || log "All PingFederate processes terminated."
}

# =============================================================================
# Step 4: Backup
# =============================================================================
backup_source() {
  banner "Step 4/6  Backup source PF_HOME"

  if [[ "${SKIP_BACKUP}" == "true" ]]; then
    warn "SKIP_BACKUP=true — skipping backup. NOT RECOMMENDED IN PRODUCTION."
    return 0
  fi

  mkdir -p "${BACKUP_DIR}"

  log "Creating backup: ${BACKUP_FILE}"
  # -C parent so the tarball expands cleanly back into place
  local parent base
  parent="$(dirname "${SOURCE_PF_HOME}")"
  base="$(basename "${SOURCE_PF_HOME}")"

  run "tar -czf '${BACKUP_FILE}' -C '${parent}' '${base}'"

  if [[ "${DRY_RUN}" != "true" ]]; then
    [[ -s "${BACKUP_FILE}" ]] || die "Backup file is missing or empty: ${BACKUP_FILE}"
    local size sha
    size="$(du -h "${BACKUP_FILE}" | awk '{print $1}')"
    sha="$(sha256sum "${BACKUP_FILE}" | awk '{print $1}')"
    echo "${sha}  $(basename "${BACKUP_FILE}")" > "${BACKUP_FILE}.sha256"
    log "Backup OK — size=${size}  sha256=${sha}"
    log "Checksum file: ${BACKUP_FILE}.sha256"
  fi
}

# =============================================================================
# Step 5: Run upgrade utility
# =============================================================================
run_upgrade() {
  banner "Step 5/6  Run PingFederate 12.3 upgrade utility"

  log "Tool   : ${UPGRADE_TOOL}"
  log "Source : ${SOURCE_PF_HOME}"
  log "Target : ${TARGET_PF_HOME}"

  confirm "Proceed with the PF 11.x -> 12.3 upgrade?"

  # The PF upgrade utility is interactive by default (asks for source path,
  # admin creds, etc.). For automation, Ping ships a -s/-u/-p flag set;
  # exact flags vary by minor version, so we feed responses on stdin and
  # also accept a pre-built answer file via UPGRADE_ANSWER_FILE.
  local upgrade_log="${LOG_DIR}/upgrade-tool-${TS}.log"

  if [[ -n "${UPGRADE_ANSWER_FILE:-}" && -f "${UPGRADE_ANSWER_FILE}" ]]; then
    log "Using answer file: ${UPGRADE_ANSWER_FILE}"
    run "'${UPGRADE_TOOL}' < '${UPGRADE_ANSWER_FILE}' | tee '${upgrade_log}'"
  else
    log "No answer file supplied; running utility interactively."
    if [[ "${DRY_RUN}" == "true" ]]; then
      log "[DRY-RUN] Would invoke: ${UPGRADE_TOOL} ${SOURCE_PF_HOME}"
    else
      "${UPGRADE_TOOL}" "${SOURCE_PF_HOME}" 2>&1 | tee "${upgrade_log}"
    fi
  fi

  log "Upgrade utility log: ${upgrade_log}"

  # The utility writes its own report under target/upgrade/log/
  local report_dir="${TARGET_PF_HOME}/upgrade/log"
  if [[ -d "${report_dir}" ]]; then
    log "Upgrade reports written to: ${report_dir}"
    ls -lt "${report_dir}" | tee -a "${LOG_FILE}" >/dev/null || true
  fi
}

# =============================================================================
# Step 6: Verification
# =============================================================================
detect_pf_version() {
  local home="$1"
  # PingFederate ships a version.txt-ish marker under server/default/conf/
  if [[ -f "${home}/server/default/conf/META-INF/version.conf" ]]; then
    awk -F= '/^pf.version/{print $2}' "${home}/server/default/conf/META-INF/version.conf" | tr -d '[:space:]"'
  elif [[ -f "${home}/server/default/conf/pf-version.txt" ]]; then
    tr -d '[:space:]' < "${home}/server/default/conf/pf-version.txt"
  else
    # Fallback: parse from the install root directory name
    basename "$(dirname "${home}")" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' || true
  fi
}

verify_upgrade() {
  banner "Step 6/6  Post-upgrade verification"

  # 6a. Version stamp on the new home should be 12.x
  local new_ver
  new_ver="$(detect_pf_version "${TARGET_PF_HOME}" || true)"
  log "Target version after upgrade: ${new_ver:-unknown}"
  [[ "${new_ver}" =~ ^12\. ]] || die "Target home does not report a 12.x version."

  # 6b. Critical files migrated?
  local critical=(
    "server/default/conf/pingfederate.lic"
    "server/default/data/config-store"
    "server/default/data/sourceid-saml2-local"
  )
  for rel in "${critical[@]}"; do
    if [[ -e "${TARGET_PF_HOME}/${rel}" ]]; then
      log "OK  ${rel}"
    else
      warn "MISSING ${rel} (may be intentional depending on your topology)"
    fi
  done

  # 6c. Log scan: any FATAL / ERROR from the upgrade tool itself
  local report_dir="${TARGET_PF_HOME}/upgrade/log"
  if [[ -d "${report_dir}" ]]; then
    local err_count
    err_count="$(grep -RIE '(\[ERROR\]|FATAL)' "${report_dir}" 2>/dev/null | wc -l | tr -d ' ')"
    if (( err_count > 0 )); then
      warn "Upgrade reports contain ${err_count} ERROR/FATAL line(s) — review:"
      grep -RInE '(\[ERROR\]|FATAL)' "${report_dir}" 2>/dev/null \
        | head -50 | tee -a "${LOG_FILE}" >/dev/null
    else
      log "Upgrade reports clean (no ERROR/FATAL lines)."
    fi
  fi

  # 6d. Optional: start new instance and verify heartbeat
  if [[ "${START_AFTER_UPGRADE}" == "true" ]]; then
    log "Starting upgraded instance for smoke test..."
    if [[ -x "${TARGET_PF_HOME}/sbin/pingfederate.sh" ]]; then
      run "'${TARGET_PF_HOME}/sbin/pingfederate.sh' start"
    else
      run "nohup '${TARGET_PF_HOME}/bin/run.sh' >'${LOG_DIR}/run-${TS}.out' 2>&1 &"
    fi

    # Poll heartbeat
    local waited=0
    local hb_url="http://127.0.0.1:${RUNTIME_PORT}${HEARTBEAT_PATH}"
    log "Polling ${hb_url} (timeout ${START_VERIFY_TIMEOUT_SECS}s)..."
    while (( waited < START_VERIFY_TIMEOUT_SECS )); do
      if curl -fsS -o /dev/null -m 5 "${hb_url}"; then
        log "Heartbeat OK after ${waited}s."
        break
      fi
      sleep 10
      waited=$((waited + 10))
      log "  ...waiting for heartbeat (${waited}/${START_VERIFY_TIMEOUT_SECS}s)"
    done
    (( waited < START_VERIFY_TIMEOUT_SECS )) \
      || die "Upgraded instance did not become healthy in ${START_VERIFY_TIMEOUT_SECS}s."
  else
    log "START_AFTER_UPGRADE=false — leaving service stopped for operator validation."
  fi
}

# =============================================================================
# Summary
# =============================================================================
summary() {
  banner "UPGRADE COMPLETE"
  log "From            : ${SOURCE_PF_HOME}"
  log "To              : ${TARGET_PF_HOME}"
  log "Backup          : ${BACKUP_FILE}"
  log "Backup checksum : ${BACKUP_FILE}.sha256"
  log "Run log         : ${LOG_FILE}"
  cat <<EOF | tee -a "${LOG_FILE}"

Next steps:
  1. Smoke-test the admin console:  https://<host>:${ADMIN_PORT}/pingfederate/app
  2. Validate runtime endpoints:    https://<host>:${RUNTIME_PORT}${HEARTBEAT_PATH}
  3. Diff the upgrade report:       ${TARGET_PF_HOME}/upgrade/log/
  4. Update systemd unit (if any) to point at ${TARGET_PF_HOME}.
  5. Once validated, archive the backup tarball off-host.

Rollback (if needed):
  systemctl stop ${SERVICE_NAME} || true
  rm -rf ${SOURCE_PF_HOME}
  tar -xzf ${BACKUP_FILE} -C $(dirname "${SOURCE_PF_HOME}")
  systemctl start ${SERVICE_NAME}
EOF
}

# =============================================================================
# main
# =============================================================================
main() {
  banner "PingFederate Upgrade  11.x -> 12.3   (${TS})"
  preflight
  check_java
  check_service_status
  stop_service
  backup_source
  run_upgrade
  verify_upgrade
  summary
}

main "$@"

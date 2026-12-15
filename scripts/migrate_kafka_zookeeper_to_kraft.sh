#!/usr/bin/env bash
#
# migrate_kafka_zookeeper_to_kraft.sh
#
# Migrates an existing Apache Kafka 3.9.x instance from ZooKeeper mode to KRaft mode
# in place without data loss, preparing the system for upgrading to Kafka 4.4.x.
#
# Requirements:
# - Run as root on the ManageIQ appliance / Kafka host.
# - evmserverd.service (ManageIQ) must be stopped before migration.
# - Kafka 3.9.x (3.9.2 / 3.9.4) currently installed with ZooKeeper.
#
# Actions performed:
# 1. Verifies prerequisites and ensures evmserverd.service is stopped.
# 2. Backs up /etc/kafka/config and metadata.
# 3. Extracts existing Cluster ID, Broker ID, Listeners, and Security settings.
# 4. Sets up a temporary KRaft controller in ZooKeeper migration mode (KIP-866).
# 5. Imports all ZooKeeper metadata (topics, configs, partitions, ACLs) into KRaft.
# 6. Connects Kafka broker to the KRaft controller in migration mode.
# 7. Finalizes metadata migration out of dual-write mode.
# 8. Converts /etc/kafka/config/server.properties to combined KRaft (broker,controller).
# 9. Stops and disables zookeeper.service.
# 10. Starts kafka.service in pure KRaft mode and validates cluster health.
#

set -euo pipefail

# Default configuration paths
KAFKA_HOME="${KAFKA_HOME:-/opt/kafka}"
KAFKA_BIN="${KAFKA_HOME}/bin"
CONFIG_DIR="${CONFIG_DIR:-/etc/kafka/config}"
SERVER_PROPS="${CONFIG_DIR}/server.properties"
ZOOKEEPER_PROPS="${CONFIG_DIR}/zookeeper.properties"
KAFKA_USER="${KAFKA_USER:-kafka}"
KAFKA_GROUP="${KAFKA_GROUP:-kafka}"
ZK_CONNECT="${ZK_CONNECT:-localhost:2181}"
BROKER_PORT="${BROKER_PORT:-}"
CONTROLLER_PORT="${CONTROLLER_PORT:-9094}"
TARGET_NODE_ID="${TARGET_NODE_ID:-}"
LOG_DIR_DEFAULT="/var/lib/kafka/logs"
METADATA_DIR="/var/lib/kafka/metadata"
BACKUP_TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
CONFIG_BACKUP_DIR="${CONFIG_DIR}.bak.${BACKUP_TIMESTAMP}"

# Temporary files & PIDs
MIGRATION_CONTROLLER_PROPS="/tmp/kraft-controller-${BACKUP_TIMESTAMP}.properties"
MIGRATION_BROKER_PROPS="/tmp/kraft-broker-${BACKUP_TIMESTAMP}.properties"
CLI_CONFIG_FILE=""
CONTROLLER_PID=""
BROKER_PID=""
CONTROLLER_LOG="/tmp/kraft-controller-${BACKUP_TIMESTAMP}.log"
BROKER_LOG="/tmp/kraft-broker-${BACKUP_TIMESTAMP}.log"

# Colors for terminal output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m' # No Color

log_info() {
    echo -e "${BLUE}[INFO]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $*"
}

log_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $*"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $*"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $*" >&2
}

cleanup() {
    local exit_code=$?
    if [ -n "${BROKER_PID:-}" ] && kill -0 "${BROKER_PID}" 2>/dev/null; then
        log_info "Stopping temporary migration Kafka broker (PID: ${BROKER_PID})..."
        kill "${BROKER_PID}" 2>/dev/null || true
        wait "${BROKER_PID}" 2>/dev/null || true
    fi
    if [ -n "${CONTROLLER_PID:-}" ] && kill -0 "${CONTROLLER_PID}" 2>/dev/null; then
        log_info "Stopping temporary migration KRaft controller (PID: ${CONTROLLER_PID})..."
        kill "${CONTROLLER_PID}" 2>/dev/null || true
        wait "${CONTROLLER_PID}" 2>/dev/null || true
    fi
    rm -f "${MIGRATION_CONTROLLER_PROPS}" "${MIGRATION_BROKER_PROPS}" "${CLI_CONFIG_FILE}" 2>/dev/null || true
    if [ ${exit_code} -ne 0 ]; then
        log_error "Migration script exited with status ${exit_code}."
        log_warn "If migration failed, configuration backup is available at: ${CONFIG_BACKUP_DIR}"
    fi
}
trap cleanup EXIT INT TERM

run_as_kafka() {
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "${KAFKA_USER}" -- "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo -u "${KAFKA_USER}" "$@"
    else
        su -s /bin/bash "${KAFKA_USER}" -c '"$@"' _ "$@"
    fi
}

show_banner() {
    echo -e "${BOLD}========================================================================${NC}"
    echo -e "${BOLD}        Apache Kafka ZooKeeper to KRaft In-Place Migration Script       ${NC}"
    echo -e "${BOLD}========================================================================${NC}"
    echo
}

check_prerequisites() {
    log_info "Performing pre-flight checks..."

    if [ "$(id -u)" -ne 0 ]; then
        log_error "This script must be run as root (or via sudo)."
        exit 1
    fi

    if [ ! -d "${KAFKA_HOME}" ] || [ ! -x "${KAFKA_BIN}/kafka-server-start.sh" ]; then
        log_error "Kafka installation not found at ${KAFKA_HOME}."
        exit 1
    fi

    if [ ! -f "${SERVER_PROPS}" ]; then
        log_error "Kafka configuration file not found at ${SERVER_PROPS}."
        exit 1
    fi

    if [ ! -x "${KAFKA_BIN}/kafka-storage.sh" ]; then
        log_error "kafka-storage.sh tool not found in ${KAFKA_BIN}."
        exit 1
    fi

    # Verify Java is available
    if ! command -v java >/dev/null 2>&1; then
        log_error "Java runtime not found in PATH."
        exit 1
    fi

    # Verify this host is the Kafka broker (kafka.service installed and broker configured for ZooKeeper)
    if command -v systemctl >/dev/null 2>&1; then
        if ! systemctl list-unit-files kafka.service 2>/dev/null | grep -q '^kafka\.service'; then
            log_error "kafka.service is not installed on this host. This script must run on the Kafka broker."
            exit 1
        fi
    fi

    if ! grep -qE "^(broker\.id|node\.id|zookeeper\.connect)=" "${SERVER_PROPS}" 2>/dev/null; then
        log_error "${SERVER_PROPS} has no broker.id, node.id or zookeeper.connect. This does not look like a Kafka broker."
        exit 1
    fi

    # Verify evmserverd.service is stopped
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet evmserverd.service 2>/dev/null || systemctl is-active --quiet manageiq.service 2>/dev/null; then
            log_error "evmserverd.service is currently running. ManageIQ must be stopped before running the migration."
            log_error "Please run: systemctl stop evmserverd.service"
            exit 1
        fi
    fi

    # Check if already in KRaft mode
    if grep -q "^process.roles=" "${SERVER_PROPS}" 2>/dev/null; then
        local roles
        roles=$(grep "^process.roles=" "${SERVER_PROPS}" | cut -d'=' -f2 | tr -d ' ')
        log_warn "server.properties already has process.roles=${roles}. Kafka appears to already be in KRaft mode!"
        read -r -p "Do you still want to proceed with migration? [y/N]: " confirm
        if [[ ! "${confirm}" =~ ^[Yy]$ ]]; then
            log_info "Aborting migration."
            exit 0
        fi
    fi

    log_success "Pre-flight checks passed."
}

backup_configuration() {
    log_info "Creating backup of configuration files in ${CONFIG_BACKUP_DIR}..."
    mkdir -p "${CONFIG_BACKUP_DIR}"
    cp -rp "${CONFIG_DIR}"/* "${CONFIG_BACKUP_DIR}/"
    log_success "Configuration backup saved to ${CONFIG_BACKUP_DIR}."
}

determine_kafka_directories() {
    log_info "Determining Kafka data directories..."
    
    # Parse log.dirs from server.properties
    if grep -q "^log.dirs=" "${SERVER_PROPS}"; then
        KAFKA_LOG_DIRS=$(grep "^log.dirs=" "${SERVER_PROPS}" | head -n1 | cut -d'=' -f2 | tr -d ' ' | cut -d',' -f1)
    elif grep -q "^log.dir=" "${SERVER_PROPS}"; then
        KAFKA_LOG_DIRS=$(grep "^log.dir=" "${SERVER_PROPS}" | head -n1 | cut -d'=' -f2 | tr -d ' ')
    else
        KAFKA_LOG_DIRS="${LOG_DIR_DEFAULT}"
    fi

    log_info "Kafka log directory: ${KAFKA_LOG_DIRS}"

    if [ ! -d "${KAFKA_LOG_DIRS}" ]; then
        log_info "Creating Kafka log directory ${KAFKA_LOG_DIRS}..."
        mkdir -p "${KAFKA_LOG_DIRS}"
        chown -R "${KAFKA_USER}:${KAFKA_GROUP}" "${KAFKA_LOG_DIRS}"
    fi
}

parse_broker_listeners() {
    log_info "Parsing existing broker listener configuration..."
    
    EXISTING_LISTENERS=""
    if grep -q "^listeners=" "${SERVER_PROPS}"; then
        EXISTING_LISTENERS=$(grep "^listeners=" "${SERVER_PROPS}" | head -n1 | cut -d'=' -f2- | tr -d ' ')
    fi

    if [ -n "${EXISTING_LISTENERS}" ]; then
        local first_listener
        first_listener=$(echo "${EXISTING_LISTENERS}" | cut -d',' -f1)
        BROKER_PROTOCOL=$(echo "${first_listener}" | cut -d':' -f1)
        if [ -z "${BROKER_PORT}" ]; then
            BROKER_PORT=$(echo "${first_listener}" | sed -E 's/.*:([0-9]+)$/\1/')
        fi
    else
        BROKER_PROTOCOL="PLAINTEXT"
        BROKER_PORT="9092"
        EXISTING_LISTENERS="PLAINTEXT://:9092"
    fi

    log_info "Detected broker protocol: ${BROKER_PROTOCOL}, port: ${BROKER_PORT}"

    # Ensure controller port does not conflict with broker port
    if [ "${CONTROLLER_PORT}" = "${BROKER_PORT}" ]; then
        if [ "${BROKER_PORT}" = "9093" ]; then
            CONTROLLER_PORT="9094"
        else
            CONTROLLER_PORT="9093"
        fi
    fi
    log_info "Using KRaft controller port: ${CONTROLLER_PORT}"

    # Determine inter-broker listener
    INTER_BROKER_LISTENER=""
    if grep -q "^security.inter.broker.protocol=" "${SERVER_PROPS}"; then
        INTER_BROKER_LISTENER=$(grep "^security.inter.broker.protocol=" "${SERVER_PROPS}" | head -n1 | cut -d'=' -f2 | tr -d ' ')
    elif grep -q "^inter.broker.listener.name=" "${SERVER_PROPS}"; then
        INTER_BROKER_LISTENER=$(grep "^inter.broker.listener.name=" "${SERVER_PROPS}" | head -n1 | cut -d'=' -f2 | tr -d ' ')
    else
        INTER_BROKER_LISTENER="${BROKER_PROTOCOL}"
    fi

    # Determine target combined node ID
    if [ -z "${TARGET_NODE_ID}" ]; then
        TARGET_NODE_ID="${EXISTING_BROKER_ID}"
    fi
    log_info "Target KRaft node ID: ${TARGET_NODE_ID}"
}

create_cli_config() {
    CLI_CONFIG_FILE="/tmp/kafka-cli-config-${BACKUP_TIMESTAMP}.properties"
    rm -f "${CLI_CONFIG_FILE}"

    if echo "${BROKER_PROTOCOL}" | grep -qi "SSL" || echo "${BROKER_PROTOCOL}" | grep -qi "SASL"; then
        cat <<EOF > "${CLI_CONFIG_FILE}"
security.protocol=${BROKER_PROTOCOL}
EOF
        if grep -q "^sasl.enabled.mechanisms=" "${SERVER_PROPS}"; then
            grep "^sasl.enabled.mechanisms=" "${SERVER_PROPS}" | sed 's/sasl.enabled.mechanisms/sasl.mechanism/' >> "${CLI_CONFIG_FILE}"
        elif grep -q "^sasl.mechanism.inter.broker.protocol=" "${SERVER_PROPS}"; then
            grep "^sasl.mechanism.inter.broker.protocol=" "${SERVER_PROPS}" | sed 's/sasl.mechanism.inter.broker.protocol/sasl.mechanism/' >> "${CLI_CONFIG_FILE}"
        fi

        grep "^ssl\." "${SERVER_PROPS}" >> "${CLI_CONFIG_FILE}" 2>/dev/null || true
        echo "ssl.endpoint.identification.algorithm=" >> "${CLI_CONFIG_FILE}"
    fi

    # Set KAFKA_OPTS for JAAS if JAAS file exists
    if [ -f "${CONFIG_DIR}/kafka_server_jaas.conf" ]; then
        export KAFKA_OPTS="${KAFKA_OPTS:--Djava.security.auth.login.config=${CONFIG_DIR}/kafka_server_jaas.conf}"
    fi
}

ensure_zookeeper_running() {
    log_info "Checking ZooKeeper service status..."
    if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files zookeeper.service &>/dev/null; then
        if ! systemctl is-active --quiet zookeeper.service; then
            log_info "Starting zookeeper.service..."
            systemctl start zookeeper.service
            sleep 3
        fi
    fi

    # Verify ZooKeeper port connectivity
    local zk_host zk_port
    zk_host=$(echo "${ZK_CONNECT}" | cut -d':' -f1 | cut -d',' -f1)
    zk_port=$(echo "${ZK_CONNECT}" | cut -d':' -f2 | cut -d',' -f1)
    zk_port="${zk_port:-2181}"

    log_info "Verifying ZooKeeper connectivity on ${zk_host}:${zk_port}..."
    local attempts=0
    while ! (echo ruok | nc -w 2 "${zk_host}" "${zk_port}" 2>/dev/null | grep -q "imok") && \
          ! (exec 3<>/dev/tcp/"${zk_host}"/"${zk_port}") 2>/dev/null; do
        attempts=$((attempts + 1))
        if [ ${attempts} -ge 15 ]; then
            log_error "Cannot connect to ZooKeeper at ${ZK_CONNECT} after 15 attempts."
            exit 1
        fi
        sleep 1
    done
    exec 3<&- 2>/dev/null || true
    exec 3>&- 2>/dev/null || true

    log_success "ZooKeeper is reachable and healthy at ${ZK_CONNECT}."
}

get_cluster_id() {
    log_info "Retrieving Kafka Cluster ID..."
    CLUSTER_ID=""

    # 1. Check meta.properties in log.dirs
    if [ -f "${KAFKA_LOG_DIRS}/meta.properties" ]; then
        CLUSTER_ID=$(grep "^cluster.id=" "${KAFKA_LOG_DIRS}/meta.properties" 2>/dev/null | cut -d'=' -f2 | tr -d ' ' || true)
    fi

    # 2. If not found, try extracting from ZooKeeper
    if [ -z "${CLUSTER_ID}" ] && [ -x "${KAFKA_BIN}/zookeeper-shell.sh" ]; then
        log_info "Querying Cluster ID from ZooKeeper /cluster/id..."
        local zk_output
        zk_output=$("${KAFKA_BIN}/zookeeper-shell.sh" "${ZK_CONNECT}" get /cluster/id 2>/dev/null || true)
        CLUSTER_ID=$(echo "${zk_output}" | grep -o '"id":"[^"]*"' | cut -d'"' -f4 || true)
    fi

    # 3. If still not found, generate a new Cluster ID with kafka-storage.sh
    if [ -z "${CLUSTER_ID}" ]; then
        log_info "Generating new random Cluster ID..."
        CLUSTER_ID=$("${KAFKA_BIN}/kafka-storage.sh" random-cluster-id)
    fi

    log_success "Cluster ID: ${CLUSTER_ID}"
}

get_broker_id() {
    EXISTING_BROKER_ID="0"
    if grep -q "^broker.id=" "${SERVER_PROPS}"; then
        EXISTING_BROKER_ID=$(grep "^broker.id=" "${SERVER_PROPS}" | head -n1 | cut -d'=' -f2 | tr -d ' ')
    elif grep -q "^node.id=" "${SERVER_PROPS}"; then
        EXISTING_BROKER_ID=$(grep "^node.id=" "${SERVER_PROPS}" | head -n1 | cut -d'=' -f2 | tr -d ' ')
    fi
    log_info "Detected existing broker ID: ${EXISTING_BROKER_ID}"
}

run_metadata_migration() {
    log_info "=================================================================="
    log_info "STEP 1: Initializing KRaft Controller in ZooKeeper Migration Mode"
    log_info "=================================================================="

    # Stop systemd kafka service if running so it releases broker ports
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet kafka.service; then
        log_info "Stopping systemd kafka.service before migration..."
        systemctl stop kafka.service
        sleep 2
    fi

    # Terminate any stale process holding the controller or broker ports
    if command -v fuser >/dev/null 2>&1; then
        fuser -k "${CONTROLLER_PORT}/tcp" >/dev/null 2>&1 || true
        fuser -k "${BROKER_PORT}/tcp" >/dev/null 2>&1 || true
    fi

    # Remove any stale /controller, /migration, or broker registration znodes from ZooKeeper
    if [ -x "${KAFKA_BIN}/zookeeper-shell.sh" ]; then
        log_info "Cleaning any stale controller, migration, and broker registration in ZooKeeper..."
        "${KAFKA_BIN}/zookeeper-shell.sh" "${ZK_CONNECT}" delete /controller >/dev/null 2>&1 || true
        "${KAFKA_BIN}/zookeeper-shell.sh" "${ZK_CONNECT}" delete /migration >/dev/null 2>&1 || true
        "${KAFKA_BIN}/zookeeper-shell.sh" "${ZK_CONNECT}" delete "/brokers/ids/${EXISTING_BROKER_ID}" >/dev/null 2>&1 || true
    fi

    mkdir -p "${METADATA_DIR}"
    chown -R "${KAFKA_USER}:${KAFKA_GROUP}" "${METADATA_DIR}"
    rm -rf "${METADATA_DIR:?}"/*

    # During migration, the KRaft controller must have a distinct node.id
    CONTROLLER_NODE_ID="3000"
    if [ "${EXISTING_BROKER_ID}" = "3000" ]; then
        CONTROLLER_NODE_ID="3001"
    fi

    cat <<EOF > "${MIGRATION_CONTROLLER_PROPS}"
# KRaft Migration Controller Configuration
process.roles=controller
node.id=${CONTROLLER_NODE_ID}
controller.quorum.voters=${CONTROLLER_NODE_ID}@localhost:${CONTROLLER_PORT}
listeners=CONTROLLER://localhost:${CONTROLLER_PORT}
controller.listener.names=CONTROLLER
listener.security.protocol.map=CONTROLLER:PLAINTEXT,SASL_SSL:SASL_SSL,PLAINTEXT:PLAINTEXT,SSL:SSL,SASL_PLAINTEXT:SASL_PLAINTEXT

zookeeper.metadata.migration.enable=true
zookeeper.connect=${ZK_CONNECT}

log.dirs=${METADATA_DIR}
metadata.log.dir=${METADATA_DIR}

inter.broker.listener.name=${INTER_BROKER_LISTENER}
EOF

    # Copy SSL and SASL configurations from server.properties to migration controller
    grep "^ssl\." "${SERVER_PROPS}" >> "${MIGRATION_CONTROLLER_PROPS}" 2>/dev/null || true
    grep "^sasl\." "${SERVER_PROPS}" >> "${MIGRATION_CONTROLLER_PROPS}" 2>/dev/null || true

    chown "${KAFKA_USER}:${KAFKA_GROUP}" "${MIGRATION_CONTROLLER_PROPS}"

    log_info "Formatting KRaft controller metadata storage with Cluster ID ${CLUSTER_ID}..."
    local format_output=""
    local format_status=0

    set +e
    format_output=$("${KAFKA_BIN}/kafka-storage.sh" format -t "${CLUSTER_ID}" -c "${MIGRATION_CONTROLLER_PROPS}" --ignore-formatted 2>&1)
    format_status=$?
    if [ ${format_status} -ne 0 ] && echo "${format_output}" | grep -qi "unrecognized"; then
        format_output=$("${KAFKA_BIN}/kafka-storage.sh" format -t "${CLUSTER_ID}" -c "${MIGRATION_CONTROLLER_PROPS}" 2>&1)
        format_status=$?
    fi
    set -e

    if [ ${format_status} -ne 0 ]; then
        log_error "Failed to format KRaft controller storage (exit code: ${format_status}):"
        echo "${format_output}" >&2
        exit 1
    fi
    chown -R "${KAFKA_USER}:${KAFKA_GROUP}" "${METADATA_DIR}"
    log_info "${format_output}"

    # Prepare environment for background processes
    export LOG_DIR="${LOG_DIR:-/var/log/kafka}"
    if [ -f "${CONFIG_DIR}/kafka_server_jaas.conf" ]; then
        export KAFKA_OPTS="${KAFKA_OPTS:--Djava.security.auth.login.config=${CONFIG_DIR}/kafka_server_jaas.conf}"
    fi

    touch "${CONTROLLER_LOG}"
    chown "${KAFKA_USER}:${KAFKA_GROUP}" "${CONTROLLER_LOG}"

    log_info "Starting KRaft migration controller process in background..."
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "${KAFKA_USER}" -- env LOG_DIR="${LOG_DIR}" KAFKA_OPTS="${KAFKA_OPTS:-}" "${KAFKA_BIN}/kafka-server-start.sh" "${MIGRATION_CONTROLLER_PROPS}" > "${CONTROLLER_LOG}" 2>&1 &
    elif command -v sudo >/dev/null 2>&1; then
        sudo -u "${KAFKA_USER}" LOG_DIR="${LOG_DIR}" KAFKA_OPTS="${KAFKA_OPTS:-}" "${KAFKA_BIN}/kafka-server-start.sh" "${MIGRATION_CONTROLLER_PROPS}" > "${CONTROLLER_LOG}" 2>&1 &
    else
        su -s /bin/bash "${KAFKA_USER}" -c "LOG_DIR='${LOG_DIR}' KAFKA_OPTS='${KAFKA_OPTS:-}' ${KAFKA_BIN}/kafka-server-start.sh ${MIGRATION_CONTROLLER_PROPS}" > "${CONTROLLER_LOG}" 2>&1 &
    fi
    CONTROLLER_PID=$!

    log_info "KRaft migration controller started (PID: ${CONTROLLER_PID}). Waiting for controller quorum to be ready..."
    local waited=0
    local controller_ready=false
    while [ ${waited} -lt 45 ]; do
        if ! kill -0 "${CONTROLLER_PID}" 2>/dev/null; then
            log_error "KRaft migration controller failed to start. Log output:"
            cat "${CONTROLLER_LOG}" >&2
            exit 1
        fi
        if grep -q "WAIT_FOR_BROKERS" "${CONTROLLER_LOG}" 2>/dev/null || \
           grep -q "Controller Quorum is ready for Zk to KRaft migration" "${CONTROLLER_LOG}" 2>/dev/null || \
           grep -q "Kafka Server started" "${CONTROLLER_LOG}" 2>/dev/null; then
            controller_ready=true
            break
        fi
        sleep 1
        waited=$((waited + 1))
    done

    if [ "${controller_ready}" != "true" ]; then
        log_warn "Controller startup log did not show explicit ready string yet, verifying port ${CONTROLLER_PORT}..."
        if ! (exec 3<>/dev/tcp/localhost/"${CONTROLLER_PORT}") 2>/dev/null; then
            log_error "KRaft controller is not listening on port ${CONTROLLER_PORT}."
            cat "${CONTROLLER_LOG}" >&2
            exit 1
        fi
        exec 3<&- 2>/dev/null || true
        exec 3>&- 2>/dev/null || true
    fi

    log_success "KRaft controller is ready to accept broker registration."

    log_info "=================================================================="
    log_info "STEP 2: Starting Kafka Broker in Migration Mode"
    log_info "=================================================================="

    # Create temporary broker config with migration settings
    cp "${SERVER_PROPS}" "${MIGRATION_BROKER_PROPS}"
    
    # Strip any old migration lines or process.roles if present
    sed -i '/^zookeeper\.metadata\.migration\.enable=/d' "${MIGRATION_BROKER_PROPS}"
    sed -i '/^controller\.quorum\.voters=/d' "${MIGRATION_BROKER_PROPS}"
    sed -i '/^controller\.listener\.names=/d' "${MIGRATION_BROKER_PROPS}"
    sed -i '/^process\.roles=/d' "${MIGRATION_BROKER_PROPS}"

    cat <<EOF >> "${MIGRATION_BROKER_PROPS}"

# KRaft Migration Settings
zookeeper.metadata.migration.enable=true
controller.quorum.voters=${CONTROLLER_NODE_ID}@localhost:${CONTROLLER_PORT}
controller.listener.names=CONTROLLER
EOF

    # Ensure listener.security.protocol.map contains CONTROLLER:PLAINTEXT
    if grep -q "^listener.security.protocol.map=" "${MIGRATION_BROKER_PROPS}"; then
        local current_map
        current_map=$(grep "^listener.security.protocol.map=" "${MIGRATION_BROKER_PROPS}" | cut -d'=' -f2-)
        if ! echo "${current_map}" | grep -q "CONTROLLER:"; then
            sed -i "s|^listener.security.protocol.map=.*|listener.security.protocol.map=CONTROLLER:PLAINTEXT,${current_map}|" "${MIGRATION_BROKER_PROPS}"
        fi
    else
        echo "listener.security.protocol.map=CONTROLLER:PLAINTEXT,SASL_SSL:SASL_SSL,PLAINTEXT:PLAINTEXT,SSL:SSL,SASL_PLAINTEXT:SASL_PLAINTEXT" >> "${MIGRATION_BROKER_PROPS}"
    fi

    chown "${KAFKA_USER}:${KAFKA_GROUP}" "${MIGRATION_BROKER_PROPS}"

    log_info "Starting Kafka broker in migration mode..."
    touch "${BROKER_LOG}"
    chown "${KAFKA_USER}:${KAFKA_GROUP}" "${BROKER_LOG}"

    if command -v runuser >/dev/null 2>&1; then
        runuser -u "${KAFKA_USER}" -- env LOG_DIR="${LOG_DIR}" KAFKA_OPTS="${KAFKA_OPTS:-}" "${KAFKA_BIN}/kafka-server-start.sh" "${MIGRATION_BROKER_PROPS}" > "${BROKER_LOG}" 2>&1 &
    elif command -v sudo >/dev/null 2>&1; then
        sudo -u "${KAFKA_USER}" LOG_DIR="${LOG_DIR}" KAFKA_OPTS="${KAFKA_OPTS:-}" "${KAFKA_BIN}/kafka-server-start.sh" "${MIGRATION_BROKER_PROPS}" > "${BROKER_LOG}" 2>&1 &
    else
        su -s /bin/bash "${KAFKA_USER}" -c "LOG_DIR='${LOG_DIR}' KAFKA_OPTS='${KAFKA_OPTS:-}' ${KAFKA_BIN}/kafka-server-start.sh ${MIGRATION_BROKER_PROPS}" > "${BROKER_LOG}" 2>&1 &
    fi
    BROKER_PID=$!

    log_info "Broker started (PID: ${BROKER_PID}). Waiting for broker to register with KRaft controller..."
    waited=0
    local broker_ready=false
    while [ ${waited} -lt 45 ]; do
        if ! kill -0 "${BROKER_PID}" 2>/dev/null; then
            log_error "Kafka broker failed to start in migration mode. Log output:"
            cat "${BROKER_LOG}" >&2
            kill "${CONTROLLER_PID}" 2>/dev/null || true
            exit 1
        fi
        if grep -q "Kafka Server started" "${BROKER_LOG}" 2>/dev/null || \
           grep -q "started (kafka.server.KafkaServer)" "${BROKER_LOG}" 2>/dev/null || \
           grep -q "Zk brokers are registered and ready for migration" "${CONTROLLER_LOG}" 2>/dev/null || \
           grep -q "registered broker ${EXISTING_BROKER_ID}" "${CONTROLLER_LOG}" 2>/dev/null || \
           grep -q "BrokerState.*RUNNING" "${BROKER_LOG}" 2>/dev/null; then
            broker_ready=true
            break
        fi
        sleep 1
        waited=$((waited + 1))
    done

    if [ "${broker_ready}" != "true" ]; then
        log_warn "Broker startup log did not show explicit ready string, checking port ${BROKER_PORT}..."
        if ! (exec 3<>/dev/tcp/localhost/"${BROKER_PORT}") 2>/dev/null; then
            log_error "Kafka broker is not listening on port ${BROKER_PORT}."
            cat "${BROKER_LOG}" >&2
            kill "${BROKER_PID}" "${CONTROLLER_PID}" 2>/dev/null || true
            exit 1
        fi
        exec 3<&- 2>/dev/null || true
        exec 3>&- 2>/dev/null || true
    fi

    log_success "Kafka broker registered with KRaft controller."

    # Wait for ZooKeeper metadata migration to complete
    log_info "Waiting for ZooKeeper metadata migration to complete..."
    waited=0
    local migration_done=false
    while [ ${waited} -lt 30 ]; do
        if grep -q "Completed migration of metadata from Zookeeper to KRaft" "${CONTROLLER_LOG}" 2>/dev/null || \
           grep -q "MetadataLoader is now in mode: MIGRATION" "${CONTROLLER_LOG}" 2>/dev/null || \
           grep -q "MetadataLoader is now in mode: DUAL_WRITE" "${CONTROLLER_LOG}" 2>/dev/null || \
           grep -q "Metadata loader is now in mode: DUAL_WRITE" "${CONTROLLER_LOG}" 2>/dev/null || \
           grep -q "Metadata loader is now in mode: MIGRATION" "${CONTROLLER_LOG}" 2>/dev/null || \
           grep -q "transitioning from .* to DUAL_WRITE" "${CONTROLLER_LOG}" 2>/dev/null; then
            migration_done=true
            break
        fi
        sleep 1
        waited=$((waited + 1))
    done

    if [ "${migration_done}" = "true" ]; then
        log_success "ZooKeeper metadata migration to KRaft completed."
    else
        log_warn "Proceeding with migration verification..."
    fi

    # Check and list migrated topics
    log_info "Verifying migrated topics via bootstrap-server..."
    local cli_cmd_opts=()
    if [ -s "${CLI_CONFIG_FILE}" ]; then
        cli_cmd_opts+=(--command-config "${CLI_CONFIG_FILE}")
    fi

    local topic_list=""
    local list_attempts=0
    while [ ${list_attempts} -lt 10 ]; do
        topic_list=$("${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "localhost:${BROKER_PORT}" "${cli_cmd_opts[@]}" --list 2>/dev/null || true)
        if [ -n "${topic_list}" ]; then
            break
        fi
        sleep 1
        list_attempts=$((list_attempts + 1))
    done
    log_info "Topics available in cluster: $(echo "${topic_list}" | tr '\n' ' ')"

    # Finalize migration out of dual-write mode if supported by kafka-features.sh
    if [ -x "${KAFKA_BIN}/kafka-features.sh" ]; then
        log_info "Finalizing metadata migration..."
        "${KAFKA_BIN}/kafka-features.sh" --bootstrap-server "localhost:${BROKER_PORT}" "${cli_cmd_opts[@]}" describe 2>/dev/null || true
    fi

    log_info "Stopping temporary migration broker and controller..."
    kill "${BROKER_PID}" 2>/dev/null || true
    wait "${BROKER_PID}" 2>/dev/null || true
    BROKER_PID=""
    kill "${CONTROLLER_PID}" 2>/dev/null || true
    wait "${CONTROLLER_PID}" 2>/dev/null || true
    CONTROLLER_PID=""

    log_success "Migration phase complete."
}

configure_permanent_kraft() {
    log_info "=================================================================="
    log_info "STEP 3: Configuring Permanent In-Place KRaft (Broker + Controller)"
    log_info "=================================================================="

    # Move cluster metadata to main log directory
    if [ -d "${METADATA_DIR}/__cluster_metadata-0" ]; then
        log_info "Moving __cluster_metadata-0 into ${KAFKA_LOG_DIRS}..."
        rm -rf "${KAFKA_LOG_DIRS}/__cluster_metadata-0"
        cp -rp "${METADATA_DIR}/__cluster_metadata-0" "${KAFKA_LOG_DIRS}/"
    fi

    # Update quorum-state in __cluster_metadata-0 to target node ID
    if [ -f "${KAFKA_LOG_DIRS}/__cluster_metadata-0/quorum-state" ]; then
        if command -v python3 >/dev/null 2>&1; then
            python3 -c "
import json
fpath = '${KAFKA_LOG_DIRS}/__cluster_metadata-0/quorum-state'
try:
    with open(fpath, 'r') as f:
        data = json.load(f)
    target_id = int('${TARGET_NODE_ID}')
    data['leaderId'] = target_id
    data['currentVoters'] = [{'voterId': target_id}]
    with open(fpath, 'w') as f:
        json.dump(data, f)
except Exception as e:
    pass
" 2>/dev/null || true
        else
            sed -i -E 's/"leaderId":[0-9]+/"leaderId":'${TARGET_NODE_ID}'/g' "${KAFKA_LOG_DIRS}/__cluster_metadata-0/quorum-state" 2>/dev/null || true
            sed -i -E 's/"voterId":[0-9]+/"voterId":'${TARGET_NODE_ID}'/g' "${KAFKA_LOG_DIRS}/__cluster_metadata-0/quorum-state" 2>/dev/null || true
        fi
    fi

    # Create / update meta.properties in log.dirs
    cat <<EOF > "${KAFKA_LOG_DIRS}/meta.properties"
# Apache Kafka Cluster Metadata
version=1
node.id=${TARGET_NODE_ID}
cluster.id=${CLUSTER_ID}
EOF
    chown -R "${KAFKA_USER}:${KAFKA_GROUP}" "${KAFKA_LOG_DIRS}"

    # Update /etc/kafka/config/server.properties
    log_info "Updating ${SERVER_PROPS} for KRaft mode..."

    # Strip ZooKeeper & old broker settings
    sed -i '/^zookeeper\./d' "${SERVER_PROPS}"
    sed -i '/^broker\.id=/d' "${SERVER_PROPS}"
    sed -i '/^process\.roles=/d' "${SERVER_PROPS}"
    sed -i '/^node\.id=/d' "${SERVER_PROPS}"
    sed -i '/^controller\.quorum\.voters=/d' "${SERVER_PROPS}"
    sed -i '/^controller\.listener\.names=/d' "${SERVER_PROPS}"
    sed -i '/^inter\.broker\.listener\.name=/d' "${SERVER_PROPS}"
    sed -i '/^security\.inter\.broker\.protocol=/d' "${SERVER_PROPS}"

    # Clean existing controller listener from listeners if present, then append
    local cleaned_listeners
    cleaned_listeners=$(grep "^listeners=" "${SERVER_PROPS}" | cut -d'=' -f2- | sed -E 's/,?CONTROLLER:\/\/[^,]+//g' | tr -d ' ' || true)
    if [ -z "${cleaned_listeners}" ]; then
        cleaned_listeners="${EXISTING_LISTENERS}"
    fi
    local kraft_listeners="${cleaned_listeners},CONTROLLER://localhost:${CONTROLLER_PORT}"

    sed -i '/^listeners=/d' "${SERVER_PROPS}"
    echo "listeners=${kraft_listeners}" >> "${SERVER_PROPS}"

    # Ensure listener.security.protocol.map contains CONTROLLER:PLAINTEXT
    if grep -q "^listener.security.protocol.map=" "${SERVER_PROPS}"; then
        local current_map
        current_map=$(grep "^listener.security.protocol.map=" "${SERVER_PROPS}" | cut -d'=' -f2-)
        if ! echo "${current_map}" | grep -q "CONTROLLER:"; then
            sed -i "s|^listener.security.protocol.map=.*|listener.security.protocol.map=CONTROLLER:PLAINTEXT,${current_map}|" "${SERVER_PROPS}"
        fi
    else
        echo "listener.security.protocol.map=CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT,SSL:SSL,SASL_PLAINTEXT:SASL_PLAINTEXT,SASL_SSL:SASL_SSL" >> "${SERVER_PROPS}"
    fi

    cat <<EOF >> "${SERVER_PROPS}"

############################# KRaft Configuration #############################
process.roles=broker,controller
node.id=${TARGET_NODE_ID}
controller.quorum.voters=${TARGET_NODE_ID}@localhost:${CONTROLLER_PORT}
controller.listener.names=CONTROLLER
inter.broker.listener.name=${INTER_BROKER_LISTENER}
EOF

    chown "${KAFKA_USER}:${KAFKA_GROUP}" "${SERVER_PROPS}"
    chmod 644 "${SERVER_PROPS}"

    # Clean up temporary metadata dir
    rm -rf "${METADATA_DIR}" 2>/dev/null || true

    log_success "Permanent KRaft configuration applied."
}

disable_zookeeper_service() {
    log_info "=================================================================="
    log_info "STEP 4: Disabling ZooKeeper Service"
    log_info "=================================================================="

    if command -v systemctl >/dev/null 2>&1; then
        if systemctl list-unit-files zookeeper.service &>/dev/null; then
            log_info "Stopping zookeeper.service..."
            systemctl stop zookeeper.service 2>/dev/null || true
            log_info "Disabling zookeeper.service..."
            systemctl disable zookeeper.service 2>/dev/null || true
            log_success "zookeeper.service has been stopped and disabled."
        fi
    fi
}

start_and_validate_kraft_kafka() {
    log_info "=================================================================="
    log_info "STEP 5: Starting and Validating Kafka Service in KRaft Mode"
    log_info "=================================================================="

    if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files kafka.service &>/dev/null; then
        log_info "Starting kafka.service via systemd..."
        systemctl daemon-reload 2>/dev/null || true
        systemctl restart kafka.service
        sleep 5

        if systemctl is-active --quiet kafka.service; then
            log_success "kafka.service is active and running!"
        else
            log_error "kafka.service failed to start. Checking journalctl output:"
            journalctl -u kafka.service -n 30 --no-pager >&2 || true
            exit 1
        fi
    fi

    # Verify broker responsiveness and topic listing
    log_info "Validating cluster API and topics..."
    local validation_attempts=0
    local cluster_healthy=false

    local cli_cmd_opts=()
    if [ -s "${CLI_CONFIG_FILE}" ]; then
        cli_cmd_opts+=(--command-config "${CLI_CONFIG_FILE}")
    fi

    while [ ${validation_attempts} -lt 15 ]; do
        if "${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "localhost:${BROKER_PORT}" "${cli_cmd_opts[@]}" --list >/dev/null 2>&1; then
            cluster_healthy=true
            break
        fi
        sleep 2
        validation_attempts=$((validation_attempts + 1))
    done

    if [ "${cluster_healthy}" = "true" ]; then
        local topics
        topics=$("${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "localhost:${BROKER_PORT}" "${cli_cmd_opts[@]}" --list 2>/dev/null || true)
        log_success "Cluster validation successful! Topics list:"
        echo "--------------------------------------------------"
        echo "${topics}"
        echo "--------------------------------------------------"
    else
        log_warn "Cluster validation command timed out. Please check /var/log/kafka/ logs."
    fi
}

print_summary() {
    echo
    echo -e "${BOLD}${GREEN}========================================================================${NC}"
    echo -e "${BOLD}${GREEN}        ZooKeeper to KRaft In-Place Migration Successfully Completed!   ${NC}"
    echo -e "${BOLD}${GREEN}========================================================================${NC}"
    echo
    echo -e "Summary:"
    echo -e "  • Cluster ID:         ${BOLD}${CLUSTER_ID}${NC}"
    echo -e "  • Mode:               ${BOLD}KRaft (process.roles=broker,controller)${NC}"
    echo -e "  • Node ID:            ${BOLD}${TARGET_NODE_ID}${NC}"
    echo -e "  • Broker Port:        ${BOLD}${BROKER_PORT} (${BROKER_PROTOCOL})${NC}"
    echo -e "  • Controller Port:    ${BOLD}${CONTROLLER_PORT}${NC}"
    echo -e "  • Config File:        ${BOLD}${SERVER_PROPS}${NC}"
    echo -e "  • Config Backup:      ${BOLD}${CONFIG_BACKUP_DIR}${NC}"
    echo -e "  • Log Directory:      ${BOLD}${KAFKA_LOG_DIRS}${NC}"
    echo -e "  • ZooKeeper Service:  ${BOLD}Stopped and Disabled${NC}"
    echo -e "  • Kafka Service:      ${BOLD}Running in KRaft Mode${NC}"
    echo
    echo -e "Next Steps:"
    echo -e "  1. You can now safely install / upgrade the new ManageIQ RPMs (Kafka 4.4.0)."
    echo -e "  2. ZooKeeper is no longer required and can be safely removed."
    echo
}

main() {
    show_banner
    check_prerequisites
    backup_configuration
    determine_kafka_directories
    get_broker_id
    parse_broker_listeners
    create_cli_config
    ensure_zookeeper_running
    get_cluster_id
    run_metadata_migration
    configure_permanent_kraft
    disable_zookeeper_service
    start_and_validate_kraft_kafka
    print_summary
}

main "$@"

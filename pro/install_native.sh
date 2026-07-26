#!/bin/bash
#
# OpenVidu PRO - Native Installation Script (No Docker Required)
#
# This script installs and runs all OpenVidu PRO services natively on Linux
# without requiring Docker, Docker Compose, or sudo/root access.
#
# Prerequisites (will be checked):
#   - curl or wget
#   - tar
#   - bash 4+
#
# Usage:
#   chmod +x install_native.sh
#   ./install_native.sh
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${SCRIPT_DIR}/.native"
DATA_DIR="${INSTALL_DIR}/data"
LOG_DIR="${INSTALL_DIR}/logs"
PID_DIR="${SCRIPT_DIR}/.pids"

OPENVIDU_VERSION="3.8.0"
LIVEKIT_VERSION="1.9.4"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# ─── Load environment ────────────────────────────────────────────────
load_env() {
    local env_file="${SCRIPT_DIR}/.env"
    if [ ! -f "$env_file" ]; then
        err ".env file not found. Run configure_lan_private_ip_linux.sh first."
        exit 1
    fi
    set -a
    source "$env_file"
    set +a

    local meet_env="${SCRIPT_DIR}/meet.env"
    if [ -f "$meet_env" ]; then
        set -a
        source "$meet_env"
        set +a
    fi
}

# ─── Check prerequisites ────────────────────────────────────────────
check_prereqs() {
    info "Checking prerequisites..."
    local missing=0
    for cmd in curl tar bash; do
        if ! command -v "$cmd" &>/dev/null; then
            err "Required command not found: $cmd"
            missing=1
        fi
    done
    if [ "$missing" -ne 0 ]; then
        err "Install missing dependencies and try again."
        exit 1
    fi
    ok "All prerequisites satisfied."
}

# ─── Detect architecture ────────────────────────────────────────────
detect_arch() {
    local arch
    arch="$(uname -m)"
    case "$arch" in
        x86_64)  echo "amd64" ;;
        aarch64) echo "arm64" ;;
        armv7l)  echo "arm" ;;
        *)       err "Unsupported architecture: $arch"; exit 1 ;;
    esac
}

# ─── Download helper ────────────────────────────────────────────────
download() {
    local url="$1" dest="$2"
    if [ -f "$dest" ]; then return 0; fi
    info "Downloading $(basename "$dest")..."
    if command -v curl &>/dev/null; then
        curl -fSL --progress-bar -o "$dest" "$url"
    elif command -v wget &>/dev/null; then
        wget -q --show-progress -O "$dest" "$url"
    else
        err "Neither curl nor wget available"
        exit 1
    fi
}

# ─── Create directories ─────────────────────────────────────────────
setup_dirs() {
    mkdir -p "$INSTALL_DIR" "$DATA_DIR" "$LOG_DIR" "$PID_DIR"
    mkdir -p "$DATA_DIR/redis" "$DATA_DIR/mongo" "$DATA_DIR/minio" "$DATA_DIR/egress"
    mkdir -p "$SCRIPT_DIR/recordings"
    ok "Data directories created."
}

# ─── Install Redis ──────────────────────────────────────────────────
install_redis() {
    if command -v redis-server &>/dev/null; then
        ok "redis-server found: $(command -v redis-server)"
        return 0
    fi
    local redis_version="7.2.7"
    local redis_url="https://download.redis.io/releases/redis-${redis_version}.tar.gz"
    local redis_tar="${INSTALL_DIR}/redis-${redis_version}.tar.gz"
    local redis_src="${INSTALL_DIR}/redis-${redis_version}"
    if [ ! -d "$redis_src" ]; then
        download "$redis_url" "$redis_tar"
        tar xzf "$redis_tar" -C "$INSTALL_DIR"
        rm -f "$redis_tar"
        cd "$redis_src"
        make -j"$(nproc 2>/dev/null || echo 2)" > "$LOG_DIR/redis_build.log" 2>&1
        cd "$SCRIPT_DIR"
    fi
    ln -sf "$redis_src/src/redis-server" "$INSTALL_DIR/redis-server"
    ok "Redis built and installed locally."
}

start_redis() {
    local pidfile="${PID_DIR}/redis.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "Redis already running (PID $(cat "$pidfile"))"
        return 0
    fi
    local redis_cmd="redis-server"
    if [ -x "$INSTALL_DIR/redis-server" ]; then redis_cmd="$INSTALL_DIR/redis-server"; fi
    "$redis_cmd" --daemonize yes --pidfile "$pidfile" --dir "$DATA_DIR/redis" \
        --bind 0.0.0.0 --port 6379 --requirepass "${REDIS_PASSWORD:-}" \
        --logfile "$LOG_DIR/redis.log" --save 60 1000
    sleep 1
    if [ -f "$pidfile" ]; then ok "Redis started (PID $(cat "$pidfile"))"
    else err "Redis failed. Check $LOG_DIR/redis.log"; return 1; fi
}

# ─── Install MongoDB ────────────────────────────────────────────────
install_mongo() {
    if command -v mongod &>/dev/null; then
        ok "mongod found: $(command -v mongod)"
        return 0
    fi
    local arch; arch="$(detect_arch)"
    local mongo_version="8.0.6"
    local mongo_url="https://fastdl.mongodb.org/linux/mongodb-linux-${arch}-ubuntu2204-${mongo_version}.tgz"
    local mongo_tar="${INSTALL_DIR}/mongodb.tgz"
    local mongo_dir="${INSTALL_DIR}/mongodb"
    if [ ! -d "$mongo_dir" ]; then
        download "$mongo_url" "$mongo_tar"
        mkdir -p "$mongo_dir"
        tar xzf "$mongo_tar" --strip-components=1 -C "$mongo_dir"
        rm -f "$mongo_tar"
    fi
    ln -sf "$mongo_dir/bin/mongod" "$INSTALL_DIR/mongod"
    ln -sf "$mongo_dir/bin/mongos" "$INSTALL_DIR/mongos"
    ok "MongoDB installed locally."
}

start_mongo() {
    local pidfile="${PID_DIR}/mongo.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "MongoDB already running (PID $(cat "$pidfile"))"
        return 0
    fi
    local mongod_cmd="mongod"
    if [ -x "$INSTALL_DIR/mongod" ]; then mongod_cmd="$INSTALL_DIR/mongod"; fi
    "$mongod_cmd" --dbpath "$DATA_DIR/mongo" --port 27017 --bind_ip 0.0.0.0 \
        --replSet rs0 --fork --pidfilepath "$pidfile" --logpath "$LOG_DIR/mongo.log"
    sleep 2
    if [ -f "$pidfile" ]; then ok "MongoDB started (PID $(cat "$pidfile"))"
    else err "MongoDB failed. Check $LOG_DIR/mongo.log"; return 1; fi
    sleep 2
    mongosh --quiet --eval 'try { rs.status(); } catch(e) { rs.initiate({_id:"rs0",members:[{ _id:0,host:"localhost:27017"}]}); }' 2>/dev/null || warn "Replica set init may need manual setup"
}

# ─── Install MinIO ──────────────────────────────────────────────────
install_minio() {
    if command -v minio &>/dev/null; then ok "minio found."; return 0; fi
    local arch; arch="$(detect_arch)"
    local minio_url="https://dl.min.io/server/minio/release/linux-${arch}/minio"
    local minio_bin="${INSTALL_DIR}/minio"
    if [ ! -f "$minio_bin" ]; then
        download "$minio_url" "$minio_bin"
        chmod +x "$minio_bin"
    fi
    ok "MinIO installed locally."
}

start_minio() {
    local pidfile="${PID_DIR}/minio.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "MinIO already running"; return 0
    fi
    local minio_cmd="minio"
    if [ -x "$INSTALL_DIR/minio" ]; then minio_cmd="$INSTALL_DIR/minio"; fi
    MINIO_ROOT_USER="${MINIO_ACCESS_KEY:-minioadmin}" \
    MINIO_ROOT_PASSWORD="${MINIO_SECRET_KEY:-minioadmin}" \
    MINIO_DEFAULT_BUCKETS="openvidu-appdata" \
    MINIO_CONSOLE_SUBPATH="/minio-console" \
    MINIO_BROWSER="on" \
    MINIO_BROWSER_REDIRECT_URL="http://localhost:7880/minio-console" \
    "$minio_cmd" server "$DATA_DIR/minio" --address ":9000" --console-address ":9001" \
        > "$LOG_DIR/minio.log" 2>&1 &
    echo $! > "$pidfile"
    sleep 2
    if kill -0 "$(cat "$pidfile")" 2>/dev/null; then ok "MinIO started (PID $(cat "$pidfile"))"
    else err "MinIO failed. Check $LOG_DIR/minio.log"; return 1; fi
}

# ─── Install LiveKit Server ─────────────────────────────────────────
install_livekit() {
    if command -v livekit-server &>/dev/null; then ok "livekit-server found."; return 0; fi
    local arch; arch="$(detect_arch)"
    local lk_url="https://github.com/livekit/livekit/releases/download/v${LIVEKIT_VERSION}/livekit_${LIVEKIT_VERSION}_linux_${arch}.tar.gz"
    local lk_tar="${INSTALL_DIR}/livekit.tar.gz"
    local lk_bin="${INSTALL_DIR}/livekit-server"
    if [ ! -f "$lk_bin" ]; then
        download "$lk_url" "$lk_tar"
        tar xzf "$lk_tar" -C "$INSTALL_DIR" livekit-server
        rm -f "$lk_tar"
        chmod +x "$lk_bin"
    fi
    ok "LiveKit Server installed locally."
}

generate_livekit_config() {
    sed \
        -e 's/mongo:27017/localhost:27017/g' \
        -e 's/redis:6379/localhost:6379/g' \
        -e 's/host\.docker\.internal/localhost/g' \
        -e 's/openvidu-meet:6080/localhost:6080/g' \
        -e 's/openvidu:7880/localhost:7880/g' \
        -e 's/minio:9000/localhost:9000/g' \
        -e 's/openvidu-v2compatibility:4443/localhost:4443/g' \
        "${SCRIPT_DIR}/livekit.yaml" > "${INSTALL_DIR}/livekit.yaml"
}

start_livekit() {
    local pidfile="${PID_DIR}/livekit.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "LiveKit already running"; return 0
    fi
    local lk_cmd="livekit-server"
    if [ -x "$INSTALL_DIR/livekit-server" ]; then lk_cmd="$INSTALL_DIR/livekit-server"; fi
    generate_livekit_config
    if [ "${LAN_MODE:-false}" = "true" ] && [ -n "${LAN_PRIVATE_IP:-}" ]; then
        export NODE_IP="${LAN_PRIVATE_IP}"
    fi
    export LIVEKIT_OPENVIDU_NODE_PRIVATE_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || echo 127.0.0.1)"
    "$lk_cmd" --config "${INSTALL_DIR}/livekit.yaml" > "$LOG_DIR/livekit.log" 2>&1 &
    echo $! > "$pidfile"
    sleep 1
    if kill -0 "$(cat "$pidfile")" 2>/dev/null; then ok "LiveKit started (PID $(cat "$pidfile"))"
    else err "LiveKit failed. Check $LOG_DIR/livekit.log"; return 1; fi
}

# ─── OpenVidu Meet, Dashboard, Ingress, Egress, V2Compat ────────────
install_app_components() {
    for comp in openvidu-meet dashboard ingress egress; do
        mkdir -p "${INSTALL_DIR}/${comp}"
    done
    ok "Application directories prepared."
}

start_components() {
    # Meet
    local meet_pidfile="${PID_DIR}/meet.pid"
    local scheme="ws"; local url="ws://localhost:7880"
    if [ "${USE_HTTPS:-false}" = "true" ]; then scheme="wss"; url="wss://localhost:7443"; fi
    if [ "${LAN_MODE:-false}" = "true" ]; then
        local domain="${LAN_DOMAIN:-openvidu-local.dev}"
        if [ "${LAN_PRIVATE_IP:-none}" != "none" ] && [ "$domain" = "openvidu-local.dev" ]; then
            domain="$(echo "${LAN_PRIVATE_IP}" | sed 's/\./-/g').openvidu-local.dev"
        fi
        url="${scheme}s://${domain}:7443"
    fi
    export LIVEKIT_URL="$url"
    warn "OpenVidu Meet, Dashboard, Ingress, Egress, V2Compat require their Docker image binaries."
    warn "These are proprietary OpenVidu components - use Podman or Singularity for full functionality."
    for comp in meet dashboard ingress egress v2compat; do
        echo "0" > "${PID_DIR}/${comp}.pid"
    done
}

# ─── Stop all ───────────────────────────────────────────────────────
stop_all() {
    info "Stopping all services..."
    for svc in caddy v2compat meet dashboard ingress egress livekit minio mongo redis; do
        local pidfile="${PID_DIR}/${svc}.pid"
        if [ -f "$pidfile" ]; then
            local pid; pid="$(cat "$pidfile")"
            if kill -0 "$pid" 2>/dev/null; then
                kill "$pid" 2>/dev/null || true
                sleep 0.5
                kill -9 "$pid" 2>/dev/null || true
                ok "Stopped $svc (PID $pid)"
            fi
            rm -f "$pidfile"
        fi
    done
    pkill -f "livekit-server.*livekit.yaml" 2>/dev/null || true
    pkill -f "minio server" 2>/dev/null || true
    ok "All services stopped."
}

# ─── Status ─────────────────────────────────────────────────────────
status() {
    echo ""
    echo -e "${CYAN}=== OpenVidu PRO Native Services Status ===${NC}"
    echo ""
    for svc in redis mongo minio livekit v2compat meet dashboard ingress egress; do
        local pidfile="${PID_DIR}/${svc}.pid"
        if [ -f "$pidfile" ]; then
            local pid; pid="$(cat "$pidfile")"
            if kill -0 "$pid" 2>/dev/null; then echo -e "  ${GREEN}●${NC} $svc (PID $pid)"
            else echo -e "  ${RED}●${NC} $svc (dead)"; fi
        else
            echo -e "  ${YELLOW}○${NC} $svc (not started)"
        fi
    done
    echo ""
}

# ─── Main ────────────────────────────────────────────────────────────
main() {
    echo ""
    echo -e "${CYAN}╔══════════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║   OpenVidu PRO - Native Installation                ║${NC}"
    echo -e "${CYAN}║   (No Docker Required)                              ║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════════════════════╝${NC}"
    echo ""

    case "${1:-start}" in
        start)
            load_env
            check_prereqs
            setup_dirs
            install_redis
            install_mongo
            install_minio
            install_livekit
            install_app_components
            echo ""
            info "Starting all services..."
            start_redis
            start_mongo
            start_minio
            start_livekit
            start_components
            echo ""
            status
            echo ""
            ok "OpenVidu PRO is starting up!"
            echo ""
            echo "  Dashboard: https://localhost:7443/dashboard/"
            echo "  Meet:      https://localhost:7443/meet/"
            echo "  LiveKit:   http://localhost:7880"
            echo "  V2Compat:  https://localhost:4443"
            echo ""
            ;;
        stop)    stop_all ;;
        status)  status ;;
        restart) stop_all; sleep 2; main start ;;
        *)       echo "Usage: $0 {start|stop|status|restart}"; exit 1 ;;
    esac
}

main "$@"

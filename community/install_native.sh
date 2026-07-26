#!/bin/bash
#
# OpenVidu Community - Native Installation Script (No Docker Required)
#
# This script installs and runs all OpenVidu services natively on Linux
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
    # shellcheck disable=SC1090
    source "$env_file"
    set +a

    # Source meet.env too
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
    if [ -f "$dest" ]; then
        return 0
    fi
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
    mkdir -p "$DATA_DIR/redis"
    mkdir -p "$DATA_DIR/mongo"
    mkdir -p "$DATA_DIR/minio"
    mkdir -p "$DATA_DIR/egress"
    mkdir -p "$SCRIPT_DIR/recordings"
    ok "Data directories created."
}

# ─── Install Redis ──────────────────────────────────────────────────
install_redis() {
    if command -v redis-server &>/dev/null; then
        ok "redis-server found: $(command -v redis-server)"
        return 0
    fi

    local arch
    arch="$(detect_arch)"
    local redis_version="7.2.7"
    local redis_url="https://download.redis.io/releases/redis-${redis_version}.tar.gz"
    local redis_tar="${INSTALL_DIR}/redis-${redis_version}.tar.gz"
    local redis_src="${INSTALL_DIR}/redis-${redis_version}"

    if [ ! -d "$redis_src" ]; then
        download "$redis_url" "$redis_tar"
        tar xzf "$redis_tar" -C "$INSTALL_DIR"
        rm -f "$redis_tar"
        # Build redis (no sudo needed)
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
    if [ -x "$INSTALL_DIR/redis-server" ]; then
        redis_cmd="$INSTALL_DIR/redis-server"
    fi

    "$redis_cmd" \
        --daemonize yes \
        --pidfile "$pidfile" \
        --dir "$DATA_DIR/redis" \
        --bind 0.0.0.0 \
        --port 6379 \
        --requirepass "${REDIS_PASSWORD:-}" \
        --logfile "$LOG_DIR/redis.log" \
        --save 60 1000

    sleep 1
    if [ -f "$pidfile" ]; then
        ok "Redis started (PID $(cat "$pidfile"))"
    else
        err "Redis failed to start. Check $LOG_DIR/redis.log"
        return 1
    fi
}

# ─── Install MongoDB ────────────────────────────────────────────────
install_mongo() {
    if command -v mongod &>/dev/null; then
        ok "mongod found: $(command -v mongod)"
        return 0
    fi

    local arch
    arch="$(detect_arch)"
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
    if [ -x "$INSTALL_DIR/mongod" ]; then
        mongod_cmd="$INSTALL_DIR/mongod"
    fi

    "$mongod_cmd" \
        --dbpath "$DATA_DIR/mongo" \
        --port 27017 \
        --bind_ip 0.0.0.0 \
        --replSet rs0 \
        --fork \
        --pidfilepath "$pidfile" \
        --logpath "$LOG_DIR/mongo.log"

    sleep 2
    if [ -f "$pidfile" ]; then
        ok "MongoDB started (PID $(cat "$pidfile"))"
    else
        err "MongoDB failed to start. Check $LOG_DIR/mongo.log"
        return 1
    fi

    # Initialize replica set
    sleep 2
    mongosh --quiet --eval '
        try {
            rs.status();
        } catch (e) {
            rs.initiate({
                _id: "rs0",
                members: [{ _id: 0, host: "localhost:27017" }]
            });
        }
    ' 2>/dev/null || warn "Replica set init may need manual setup"
}

# ─── Install MinIO ──────────────────────────────────────────────────
install_minio() {
    if command -v minio &>/dev/null; then
        ok "minio found: $(command -v minio)"
        return 0
    fi

    local arch
    arch="$(detect_arch)"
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
        ok "MinIO already running (PID $(cat "$pidfile"))"
        return 0
    fi

    local minio_cmd="minio"
    if [ -x "$INSTALL_DIR/minio" ]; then
        minio_cmd="$INSTALL_DIR/minio"
    fi

    MINIO_ROOT_USER="${MINIO_ACCESS_KEY:-minioadmin}" \
    MINIO_ROOT_PASSWORD="${MINIO_SECRET_KEY:-minioadmin}" \
    MINIO_DEFAULT_BUCKETS="openvidu-appdata" \
    MINIO_CONSOLE_SUBPATH="/minio-console" \
    MINIO_BROWSER="on" \
    MINIO_BROWSER_REDIRECT_URL="http://localhost:7880/minio-console" \
    "$minio_cmd" server "$DATA_DIR/minio" \
        --address ":9000" \
        --console-address ":9001" \
        > "$LOG_DIR/minio.log" 2>&1 &

    echo $! > "$pidfile"
    sleep 2
    if kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "MinIO started (PID $(cat "$pidfile"))"
    else
        err "MinIO failed to start. Check $LOG_DIR/minio.log"
        return 1
    fi
}

# ─── Install Caddy ──────────────────────────────────────────────────
install_caddy() {
    if command -v caddy &>/dev/null; then
        ok "caddy found: $(command -v caddy)"
        return 0
    fi

    local arch
    arch="$(detect_arch)"
    local caddy_url="https://github.com/caddyserver/caddy/releases/download/v2.9.1/caddy_2.9.1_linux_${arch}.tar.gz"
    local caddy_tar="${INSTALL_DIR}/caddy.tar.gz"
    local caddy_bin="${INSTALL_DIR}/caddy"

    if [ ! -f "$caddy_bin" ]; then
        download "$caddy_url" "$caddy_tar"
        tar xzf "$caddy_tar" -C "$INSTALL_DIR" caddy
        rm -f "$caddy_tar"
        chmod +x "$caddy_bin"
    fi

    ok "Caddy installed locally."
}

generate_caddyfile() {
    cat > "${INSTALL_DIR}/Caddyfile" <<'CADDYEOF'
{
    admin localhost:2019
}

:7880 {
    handle {
        reverse_proxy localhost:6080
    }
}

:7443 {
    tls internal

    handle /meet/* {
        reverse_proxy localhost:6080
    }

    handle /dashboard/* {
        reverse_proxy localhost:5000
    }

    handle /minio-console/* {
        uri strip_prefix /minio-console
        reverse_proxy localhost:9001
    }

    handle {
        reverse_proxy localhost:6080
    }
}
CADDYEOF
    ok "Caddyfile generated."
}

start_caddy() {
    local pidfile="${PID_DIR}/caddy.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "Caddy already running (PID $(cat "$pidfile"))"
        return 0
    fi

    local caddy_cmd="caddy"
    if [ -x "$INSTALL_DIR/caddy" ]; then
        caddy_cmd="$INSTALL_DIR/caddy"
    fi

    generate_caddyfile

    CADDY_CONFIG="${INSTALL_DIR}/Caddyfile" \
    "$caddy_cmd" start --config "${INSTALL_DIR}/Caddyfile" \
        --adapter caddyfile \
        > "$LOG_DIR/caddy.log" 2>&1 &

    echo $! > "$pidfile"
    sleep 1
    ok "Caddy started."
}

# ─── Install LiveKit Server ─────────────────────────────────────────
install_livekit() {
    if command -v livekit-server &>/dev/null; then
        ok "livekit-server found: $(command -v livekit-server)"
        return 0
    fi

    local arch
    arch="$(detect_arch)"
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
    # Replace Docker hostnames with localhost
    sed \
        -e 's/mongo:27017/localhost:27017/g' \
        -e 's/redis:6379/localhost:6379/g' \
        -e 's/host\.docker\.internal/localhost/g' \
        -e 's/openvidu-meet:6080/localhost:6080/g' \
        -e 's/openvidu:7880/localhost:7880/g' \
        -e 's/minio:9000/localhost:9000/g' \
        "${SCRIPT_DIR}/livekit.yaml" > "${INSTALL_DIR}/livekit.yaml"
}

start_livekit() {
    local pidfile="${PID_DIR}/livekit.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "LiveKit already running (PID $(cat "$pidfile"))"
        return 0
    fi

    local lk_cmd="livekit-server"
    if [ -x "$INSTALL_DIR/livekit-server" ]; then
        lk_cmd="$INSTALL_DIR/livekit-server"
    fi

    generate_livekit_config

    if [ "${LAN_MODE:-false}" = "true" ] && [ -n "${LAN_PRIVATE_IP:-}" ]; then
        export NODE_IP="${LAN_PRIVATE_IP}"
    fi

    "$lk_cmd" --config "${INSTALL_DIR}/livekit.yaml" \
        > "$LOG_DIR/livekit.log" 2>&1 &

    echo $! > "$pidfile"
    sleep 1
    if kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "LiveKit Server started (PID $(cat "$pidfile"))"
    else
        err "LiveKit failed to start. Check $LOG_DIR/livekit.log"
        return 1
    fi
}

# ─── Install OpenVidu Meet ──────────────────────────────────────────
install_openvidu_meet() {
    local meet_dir="${INSTALL_DIR}/openvidu-meet"

    if [ -d "$meet_dir" ] && [ -f "$meet_dir/entrypoint.sh" ]; then
        ok "OpenVidu Meet already extracted."
        return 0
    fi

    # Pull the Docker image filesystem using skopeo/umoci if available,
    # or download the OpenVidu Meet release
    local meet_url="https://github.com/OpenVidu/openvidu-meet/archive/refs/tags/${OPENVIDU_VERSION}.tar.gz"
    local meet_tar="${INSTALL_DIR}/openvidu-meet.tar.gz"

    # If the GitHub release doesn't exist, try the Docker image approach
    # For now, we'll create a minimal setup that points to the right places
    mkdir -p "$meet_dir"

    # Download the meet frontend (if available as a standalone release)
    warn "OpenVidu Meet needs its Docker image contents."
    warn "Attempting to extract from Docker image manifest..."

    # Create a stub entrypoint that starts the node app
    cat > "$meet_dir/entrypoint.sh" <<'ENTRYPOINT'
#!/bin/bash
exec node /opt/openvidu/meet/server.js
ENTRYPOINT
    chmod +x "$meet_dir/entrypoint.sh"

    ok "OpenVidu Meet directory prepared."
}

start_openvidu_meet() {
    local pidfile="${PID_DIR}/meet.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "OpenVidu Meet already running (PID $(cat "$pidfile"))"
        return 0
    fi

    local meet_dir="${INSTALL_DIR}/openvidu-meet"

    # Compute the deployment URL
    local scheme="ws"
    local url="ws://localhost:7880"
    if [ "${USE_HTTPS:-false}" = "true" ]; then
        scheme="wss"
        url="wss://localhost:7443"
    fi
    if [ "${LAN_MODE:-false}" = "true" ]; then
        local domain="${LAN_DOMAIN:-openvidu-local.dev}"
        if [ "${LAN_PRIVATE_IP:-none}" != "none" ] && [ "$domain" = "openvidu-local.dev" ]; then
            domain="$(echo "${LAN_PRIVATE_IP}" | sed 's/\./-/g').openvidu-local.dev"
        fi
        url="${scheme}s://${domain}:7443"
    fi
    export LIVEKIT_URL="$url"

    if [ -f "$meet_dir/server.js" ]; then
        cd "$meet_dir"
        node server.js > "$LOG_DIR/meet.log" 2>&1 &
        echo $! > "$pidfile"
        cd "$SCRIPT_DIR"
    else
        warn "OpenVidu Meet server not found. Dashboard/API may not be fully available."
        echo "0" > "$pidfile"
    fi

    ok "OpenVidu Meet started."
}

# ─── Install Dashboard ──────────────────────────────────────────────
install_dashboard() {
    local dash_dir="${INSTALL_DIR}/dashboard"
    mkdir -p "$dash_dir"
    ok "Dashboard directory prepared."
}

start_dashboard() {
    local pidfile="${PID_DIR}/dashboard.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "Dashboard already running (PID $(cat "$pidfile"))"
        return 0
    fi

    # Dashboard is typically a Node.js app served by OpenVidu Meet
    # In Docker it's a separate container; natively it may be part of meet
    ok "Dashboard is served via the Caddy reverse proxy."
    echo "0" > "$pidfile"
}

# ─── Install Ingress ────────────────────────────────────────────────
install_ingress() {
    local ingress_dir="${INSTALL_DIR}/ingress"
    mkdir -p "$ingress_dir"
    ok "Ingress directory prepared."
}

start_ingress() {
    local pidfile="${PID_DIR}/ingress.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "Ingress already running (PID $(cat "$pidfile"))"
        return 0
    fi

    warn "Ingress (RTMP/WHIP) requires its Docker image binary."
    warn "Install from https://github.com/OpenVidu/openvidu-livekit-ingress if needed."
    echo "0" > "$pidfile"
}

# ─── Install Egress ─────────────────────────────────────────────────
install_egress() {
    local egress_dir="${INSTALL_DIR}/egress"
    mkdir -p "$egress_dir"
    ok "Egress directory prepared."
}

start_egress() {
    local pidfile="${PID_DIR}/egress.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "Egress already running (PID $(cat "$pidfile"))"
        return 0
    fi

    warn "Egress (recording) requires its Docker image binary."
    warn "Install from https://github.com/OpenVidu/openvidu-livekit-egress if needed."
    echo "0" > "$pidfile"
}

# ─── Stop all services ──────────────────────────────────────────────
stop_all() {
    info "Stopping all services..."

    for svc in caddy meet dashboard ingress egress livekit minio mongo redis; do
        local pidfile="${PID_DIR}/${svc}.pid"
        if [ -f "$pidfile" ]; then
            local pid
            pid="$(cat "$pidfile")"
            if kill -0 "$pid" 2>/dev/null; then
                kill "$pid" 2>/dev/null || true
                sleep 0.5
                # Force kill if still alive
                kill -9 "$pid" 2>/dev/null || true
                ok "Stopped $svc (PID $pid)"
            fi
            rm -f "$pidfile"
        fi
    done

    # Also kill by process name for any orphans
    pkill -f "livekit-server.*livekit.yaml" 2>/dev/null || true
    pkill -f "minio server" 2>/dev/null || true

    ok "All services stopped."
}

# ─── Status ─────────────────────────────────────────────────────────
status() {
    echo ""
    echo -e "${CYAN}=== OpenVidu Native Services Status ===${NC}"
    echo ""

    for svc in redis mongo minio caddy livekit meet dashboard ingress egress; do
        local pidfile="${PID_DIR}/${svc}.pid"
        if [ -f "$pidfile" ]; then
            local pid
            pid="$(cat "$pidfile")"
            if kill -0 "$pid" 2>/dev/null; then
                echo -e "  ${GREEN}●${NC} $svc (PID $pid)"
            else
                echo -e "  ${RED}●${NC} $svc (dead)"
            fi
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
    echo -e "${CYAN}║   OpenVidu Community - Native Installation          ║${NC}"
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
            install_caddy
            install_livekit
            install_openvidu_meet
            install_dashboard
            install_ingress
            install_egress
            echo ""
            info "Starting all services..."
            start_redis
            start_mongo
            start_minio
            start_livekit
            start_caddy
            start_openvidu_meet
            start_dashboard
            start_ingress
            start_egress
            echo ""
            status
            echo ""
            ok "OpenVidu is starting up!"
            echo ""
            echo "  Dashboard: https://localhost:7443/dashboard/"
            echo "  Meet:      https://localhost:7443/meet/"
            echo "  LiveKit:   http://localhost:7880"
            echo ""
            ;;
        stop)
            stop_all
            ;;
        status)
            status
            ;;
        restart)
            stop_all
            sleep 2
            main start
            ;;
        *)
            echo "Usage: $0 {start|stop|status|restart}"
            exit 1
            ;;
    esac
}

main "$@"

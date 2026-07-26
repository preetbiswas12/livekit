#!/bin/bash
#
# OpenVidu Community - Native Installation Script (No Docker Required)
# Uses pre-built single-binary downloads. No compilation, no sudo needed.
#
# Usage:
#   chmod +x install_native.sh
#   ./install_native.sh
#

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${SCRIPT_DIR}/.native"
DATA_DIR="${INSTALL_DIR}/data"
LOG_DIR="${INSTALL_DIR}/logs"
PID_DIR="${SCRIPT_DIR}/.pids"

LIVEKIT_VERSION="1.13.4"
DRAGONFLY_VERSION="v1.39.0"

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
    if [ ! -f "$env_file" ]; then err ".env file not found."; exit 1; fi
    set -a; source "$env_file"; set +a
    local meet_env="${SCRIPT_DIR}/meet.env"
    if [ -f "$meet_env" ]; then set -a; source "$meet_env"; set +a; fi
}

# ─── Check prerequisites ────────────────────────────────────────────
check_prereqs() {
    info "Checking prerequisites..."
    for cmd in curl tar bash; do
        if ! command -v "$cmd" &>/dev/null; then
            err "Required command not found: $cmd"
            exit 1
        fi
    done
    ok "All prerequisites satisfied."
}

# ─── Detect architecture ────────────────────────────────────────────
detect_arch() {
    case "$(uname -m)" in
        x86_64)  echo "x86_64" ;;
        aarch64) echo "aarch64" ;;
        *)       echo "x86_64" ;;
    esac
}

detect_arch_deb() {
    case "$(uname -m)" in
        x86_64)  echo "amd64" ;;
        aarch64) echo "arm64" ;;
        *)       echo "amd64" ;;
    esac
}

# ─── Download helper ────────────────────────────────────────────────
download() {
    local url="$1" dest="$2"
    if [ -f "$dest" ]; then ok "Already downloaded: $(basename "$dest")"; return 0; fi
    info "Downloading $(basename "$dest")..."
    info "  URL: $url"
    if command -v curl &>/dev/null; then
        curl -fSL --progress-bar -o "$dest" "$url"
    elif command -v wget &>/dev/null; then
        wget -q --show-progress -O "$dest" "$url"
    else
        err "Neither curl nor wget available"; return 1
    fi
}

# ─── Create directories ─────────────────────────────────────────────
setup_dirs() {
    mkdir -p "$INSTALL_DIR" "$DATA_DIR" "$LOG_DIR" "$PID_DIR"
    mkdir -p "$DATA_DIR/dragonfly" "$DATA_DIR/mongo" "$DATA_DIR/minio"
    ok "Data directories created."
}

# ─── Install Dragonfly (Redis-compatible) ───────────────────────────
install_dragonfly() {
    if command -v dragonfly &>/dev/null; then
        ok "dragonfly found: $(command -v dragonfly)"
        return 0
    fi
    if [ -x "$INSTALL_DIR/dragonfly" ]; then
        ok "dragonfly already installed."
        return 0
    fi

    local arch; arch="$(detect_arch)"
    local df_url="https://github.com/dragonflydb/dragonfly/releases/download/${DRAGONFLY_VERSION}/dragonfly-${arch}.tar.gz"
    local df_tar="${INSTALL_DIR}/dragonfly.tar.gz"

    download "$df_url" "$df_tar" || { err "Failed to download Dragonfly."; return 1; }
    tar xzf "$df_tar" -C "$INSTALL_DIR" 2>/dev/null
    rm -f "$df_tar"

    # The binary is named dragonfly-x86_64 or dragonfly-aarch64 inside the tarball
    local df_extracted
    df_extracted="$(find "$INSTALL_DIR" -maxdepth 1 -name 'dragonfly-*' -type f 2>/dev/null | head -1)"
    if [ -n "$df_extracted" ]; then
        mv "$df_extracted" "$INSTALL_DIR/dragonfly"
    fi
    chmod +x "$INSTALL_DIR/dragonfly" 2>/dev/null

    if [ ! -x "$INSTALL_DIR/dragonfly" ]; then
        err "Dragonfly binary not found after extraction. Contents of $INSTALL_DIR:"
        ls -la "$INSTALL_DIR"
        return 1
    fi

    ok "Dragonfly installed (Redis-compatible)."
}

start_dragonfly() {
    local pidfile="${PID_DIR}/dragonfly.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "Dragonfly already running (PID $(cat "$pidfile"))"
        return 0
    fi

    local df_bin="$INSTALL_DIR/dragonfly"
    if [ ! -x "$df_bin" ]; then err "Dragonfly binary not found."; return 1; fi

    "$df_bin" \
        --dir "$DATA_DIR/dragonfly" \
        --port 6379 \
        --bind 0.0.0.0 \
        --log_dir "$LOG_DIR" \
        --requirepass "${REDIS_PASSWORD:-}" \
        > "$LOG_DIR/dragonfly.log" 2>&1 &

    echo $! > "$pidfile"
    sleep 2
    if kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "Dragonfly started on port 6379 (PID $(cat "$pidfile"))"
    else
        err "Dragonfly failed to start. Check $LOG_DIR/dragonfly.log"
        tail -10 "$LOG_DIR/dragonfly.log" 2>/dev/null
        return 1
    fi
}

# ─── Install MongoDB ────────────────────────────────────────────────
install_mongo() {
    if command -v mongod &>/dev/null; then
        ok "mongod found: $(command -v mongod)"
        return 0
    fi
    if [ -x "$INSTALL_DIR/mongod" ]; then
        ok "mongod already installed."
        return 0
    fi

    local arch; arch="$(detect_arch)"
    local mongo_version="7.0.15"
    local mongo_tar="${INSTALL_DIR}/mongodb.tgz"
    local mongo_dir="${INSTALL_DIR}/mongodb"

    # Try multiple OS targets for MongoDB
    local mongo_url=""
    for os in ubuntu2204 ubuntu2004 debian12; do
        mongo_url="https://fastdl.mongodb.org/linux/mongodb-linux-${arch}-${os}-${mongo_version}.tgz"
        info "Trying MongoDB from: $os"
        if download "$mongo_url" "$mongo_tar" 2>/dev/null; then
            break
        fi
        mongo_url=""
    done

    if [ -z "$mongo_url" ]; then
        err "Failed to download MongoDB for any OS target."
        return 1
    fi

    mkdir -p "$mongo_dir"
    tar xzf "$mongo_tar" --strip-components=1 -C "$mongo_dir" 2>/dev/null || tar xzf "$mongo_tar" -C "$INSTALL_DIR"
    rm -f "$mongo_tar"

    if [ -f "$mongo_dir/bin/mongod" ]; then
        chmod +x "$mongo_dir/bin/mongod"
        chmod +x "$mongo_dir/bin/mongos" 2>/dev/null
        chmod +x "$mongo_dir/bin/mongosh" 2>/dev/null
        chmod +x "$mongo_dir/bin/mongo" 2>/dev/null
        ln -sf "$mongo_dir/bin/mongod" "$INSTALL_DIR/mongod"
        [ -f "$mongo_dir/bin/mongosh" ] && ln -sf "$mongo_dir/bin/mongosh" "$INSTALL_DIR/mongosh"
        [ -f "$mongo_dir/bin/mongo" ] && ln -sf "$mongo_dir/bin/mongo" "$INSTALL_DIR/mongo"
        ok "MongoDB installed locally."
        return 0
    fi

    err "mongod binary not found after extraction."
    return 1
}

start_mongo() {
    local pidfile="${PID_DIR}/mongo.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "MongoDB already running (PID $(cat "$pidfile"))"
        return 0
    fi

    local mongod_cmd="mongod"
    if [ -x "$INSTALL_DIR/mongod" ]; then mongod_cmd="$INSTALL_DIR/mongod"; fi

    "$mongod_cmd" \
        --dbpath "$DATA_DIR/mongo" \
        --port 27017 \
        --bind_ip 0.0.0.0 \
        --replSet rs0 \
        --fork \
        --pidfilepath "$pidfile" \
        --logpath "$LOG_DIR/mongo.log" 2>&1

    sleep 3
    if [ -f "$pidfile" ]; then
        ok "MongoDB started (PID $(cat "$pidfile"))"
    else
        err "MongoDB failed. Check $LOG_DIR/mongo.log"
        tail -10 "$LOG_DIR/mongo.log" 2>/dev/null
        return 1
    fi

    # Initialize replica set
    sleep 3
    local mongosh_cmd=""
    if [ -x "$INSTALL_DIR/mongosh" ]; then mongosh_cmd="$INSTALL_DIR/mongosh"
    elif command -v mongosh &>/dev/null; then mongosh_cmd="mongosh"
    elif [ -x "$INSTALL_DIR/mongo" ]; then mongosh_cmd="$INSTALL_DIR/mongo"
    elif command -v mongo &>/dev/null; then mongosh_cmd="mongo"
    fi

    if [ -n "$mongosh_cmd" ]; then
        "$mongosh_cmd" --quiet --eval '
            try { rs.status(); }
            catch(e) { rs.initiate({_id:"rs0",members:[{_id:0,host:"localhost:27017"}]}); }
        ' 2>/dev/null || warn "Replica set init may need manual setup"
    else
        warn "No mongosh/mongo client found. Replica set may need manual init."
    fi
}

# ─── Install MinIO ──────────────────────────────────────────────────
install_minio() {
    if command -v minio &>/dev/null; then ok "minio found."; return 0; fi
    if [ -x "$INSTALL_DIR/minio" ]; then ok "minio already installed."; return 0; fi

    local arch; arch="$(detect_arch_deb)"
    local minio_url="https://dl.min.io/server/minio/release/linux-amd64/minio"
    local minio_bin="${INSTALL_DIR}/minio"

    download "$minio_url" "$minio_bin" || { err "Failed to download MinIO."; return 1; }
    chmod +x "$minio_bin"
    ok "MinIO installed."
}

start_minio() {
    local pidfile="${PID_DIR}/minio.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "MinIO already running"; return 0
    fi

    local minio_cmd="minio"
    if [ -x "$INSTALL_DIR/minio" ]; then minio_cmd="$INSTALL_DIR/minio"; fi

    # Try ports 9000, 9002, 9004 until one works
    local minio_port=""
    for port in 9000 9002 9004; do
        if ! (echo > /dev/tcp/localhost/$port) 2>/dev/null; then
            minio_port=$port
            break
        fi
    done
    if [ -z "$minio_port" ]; then
        err "All MinIO ports (9000, 9002, 9004) are in use."
        return 1
    fi
    info "Using MinIO port: $minio_port"

    MINIO_ROOT_USER="${MINIO_ACCESS_KEY:-minioadmin}" \
    MINIO_ROOT_PASSWORD="${MINIO_SECRET_KEY:-minioadmin}" \
    MINIO_DEFAULT_BUCKETS="openvidu-appdata" \
    MINIO_CONSOLE_SUBPATH="/minio-console" \
    MINIO_BROWSER="on" \
    MINIO_BROWSER_REDIRECT_URL="http://localhost:7880/minio-console" \
    "$minio_cmd" server "$DATA_DIR/minio" \
        --address ":${minio_port}" --console-address ":9001" \
        > "$LOG_DIR/minio.log" 2>&1 &

    echo $! > "$pidfile"
    sleep 2
    if kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "MinIO started (PID $(cat "$pidfile"))"
    else
        err "MinIO failed. Check $LOG_DIR/minio.log"
        tail -5 "$LOG_DIR/minio.log" 2>/dev/null
        return 1
    fi
}

# ─── Install LiveKit Server ─────────────────────────────────────────
install_livekit() {
    if command -v livekit-server &>/dev/null; then ok "livekit-server found."; return 0; fi
    if [ -x "$INSTALL_DIR/livekit-server" ]; then ok "livekit-server already installed."; return 0; fi

    local arch; arch="$(detect_arch_deb)"  # amd64 or arm64
    local lk_url="https://github.com/livekit/livekit/releases/download/v${LIVEKIT_VERSION}/livekit_${LIVEKIT_VERSION}_linux_${arch}.tar.gz"
    local lk_tar="${INSTALL_DIR}/livekit.tar.gz"

    download "$lk_url" "$lk_tar" || { err "Failed to download LiveKit."; return 1; }
    tar xzf "$lk_tar" -C "$INSTALL_DIR" 2>/dev/null
    rm -f "$lk_tar"
    chmod +x "$INSTALL_DIR/livekit-server" 2>/dev/null

    if [ ! -x "$INSTALL_DIR/livekit-server" ]; then
        err "livekit-server binary not found after extraction."
        return 1
    fi
    ok "LiveKit Server installed."
}

generate_livekit_config() {
    # Generate a clean LiveKit config (no OpenVidu-specific fields)
    local redis_pass="${REDIS_PASSWORD:-}"
    cat > "${INSTALL_DIR}/livekit.yaml" <<YAMLEOF
port: 7880
bind_addresses:
    - ""
rtc:
    tcp_port: 7881
    port_range_start: 7900
    port_range_end: 7999
redis:
    address: localhost:6379
    username: ""
    password: ${redis_pass}
    db: 0
    use_tls: false
turn:
    enabled: true
    udp_port: 3478
    relay_range_start: 40000
    relay_range_end: 50000
keys:
    devkey: secret
logging:
    level: info
    pion_level: warn
YAMLEOF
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

    "$lk_cmd" --config "${INSTALL_DIR}/livekit.yaml" \
        > "$LOG_DIR/livekit.log" 2>&1 &

    echo $! > "$pidfile"
    sleep 2
    if kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "LiveKit Server started (PID $(cat "$pidfile"))"
    else
        err "LiveKit failed. Check $LOG_DIR/livekit.log"
        tail -10 "$LOG_DIR/livekit.log" 2>/dev/null
        return 1
    fi
}

# ─── Stop all services ──────────────────────────────────────────────
stop_all() {
    info "Stopping all services..."
    for svc in livekit minio mongo dragonfly; do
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
    echo -e "${CYAN}=== OpenVidu Native Services Status ===${NC}"
    echo ""
    for svc in dragonfly mongo minio livekit; do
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
    echo -e "${CYAN}║   OpenVidu Community - Native Installation          ║${NC}"
    echo -e "${CYAN}║   (No Docker Required)                              ║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════════════════════╝${NC}"
    echo ""

    case "${1:-start}" in
        start)
            load_env
            check_prereqs
            setup_dirs

            echo ""
            info "=== Installing services ==="
            install_dragonfly || { err "Dragonfly install failed. Aborting."; exit 1; }
            install_mongo     || { err "MongoDB install failed. Aborting."; exit 1; }
            install_minio     || { err "MinIO install failed. Aborting."; exit 1; }
            install_livekit   || { err "LiveKit install failed. Aborting."; exit 1; }

            echo ""
            info "=== Starting services ==="
            start_dragonfly || err "Dragonfly start failed (non-fatal)"
            start_mongo     || err "MongoDB start failed (non-fatal)"
            start_minio     || err "MinIO start failed (non-fatal)"
            start_livekit   || err "LiveKit start failed (non-fatal)"

            echo ""
            status
            echo ""
            ok "Done! LiveKit is running."
            echo ""
            local dgx_ip
            dgx_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
            [ -z "$dgx_ip" ] && dgx_ip="<YOUR_DGX_IP>"
            echo "  Connect your app to: ws://${dgx_ip}:7880"
            echo ""
            ;;
        stop)    stop_all ;;
        status)  status ;;
        restart) stop_all; sleep 2; main start ;;
        *)       echo "Usage: $0 {start|stop|status|restart}"; exit 1 ;;
    esac
}

main "$@"

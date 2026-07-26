#!/bin/bash
#
# OpenVidu Community - Native Installation Script (No Docker Required)
# Uses pre-built binaries and conda - no compilation needed.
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

LIVEKIT_VERSION="1.8.1"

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
        err ".env file not found."
        exit 1
    fi
    set -a
    source "$env_file"
    set +a
    local meet_env="${SCRIPT_DIR}/meet.env"
    if [ -f "$meet_env" ]; then
        set -a; source "$meet_env"; set +a
    fi
}

# ─── Detect conda ────────────────────────────────────────────────────
find_conda() {
    # Try common conda locations on DGX
    for candidate in \
        "$HOME/miniconda3/bin/conda" \
        "$HOME/anaconda3/bin/conda" \
        "$HOME/mambaforge/bin/conda" \
        "/opt/conda/bin/conda" \
        "/usr/local/miniconda3/bin/conda" \
        "$HOME/miniforge3/bin/conda" \
        ; do
        if [ -x "$candidate" ]; then
            echo "$candidate"
            return 0
        fi
    done
    # Try PATH
    if command -v conda &>/dev/null; then
        command -v conda
        return 0
    fi
    return 1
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
    if [ "$missing" -ne 0 ]; then exit 1; fi
    ok "All prerequisites satisfied."
}

# ─── Detect architecture ────────────────────────────────────────────
detect_arch() {
    case "$(uname -m)" in
        x86_64)  echo "amd64" ;;
        aarch64) echo "arm64" ;;
        *)       echo "amd64" ;;
    esac
}

# ─── Download helper ────────────────────────────────────────────────
download() {
    local url="$1" dest="$2"
    if [ -f "$dest" ]; then return 0; fi
    info "Downloading $(basename "$dest")..."
    if command -v curl &>/dev/null; then
        curl -fSL --progress-bar -o "$dest" "$url" || { err "Download failed: $url"; return 1; }
    elif command -v wget &>/dev/null; then
        wget -q --show-progress -O "$dest" "$url" || { err "Download failed: $url"; return 1; }
    else
        err "Neither curl nor wget available"; return 1
    fi
}

# ─── Create directories ─────────────────────────────────────────────
setup_dirs() {
    mkdir -p "$INSTALL_DIR" "$DATA_DIR" "$LOG_DIR" "$PID_DIR"
    mkdir -p "$DATA_DIR/redis" "$DATA_DIR/mongo" "$DATA_DIR/minio" "$DATA_DIR/egress"
    ok "Data directories created."
}

# ─── Install Redis ──────────────────────────────────────────────────
install_redis() {
    if command -v redis-server &>/dev/null; then
        ok "redis-server found: $(command -v redis-server)"
        return 0
    fi

    # Try conda first
    local conda_bin
    if conda_bin="$(find_conda)"; then
        info "Installing Redis via conda..."
        local conda_env="${INSTALL_DIR}/conda_env"
        if [ ! -d "$conda_env" ]; then
            "$conda_bin" create -y -p "$conda_env" redis -c conda-forge > "$LOG_DIR/conda_redis.log" 2>&1
        fi
        if [ -f "$conda_env/bin/redis-server" ]; then
            ln -sf "$conda_env/bin/redis-server" "$INSTALL_DIR/redis-server"
            ok "Redis installed via conda."
            return 0
        fi
        warn "Conda Redis install failed, trying pre-built binary..."
    fi

    # Pre-built Redis from GitHub (valkey/redis fork has static builds)
    local arch; arch="$(detect_arch)"
    local redis_url="https://github.com/valkey-io/valkey/releases/download/8.0.2/valkey-8.0.2-${arch}.tar.gz"
    local redis_tar="${INSTALL_DIR}/valkey.tar.gz"
    local redis_dir="${INSTALL_DIR}/valkey"

    if [ ! -d "$redis_dir" ]; then
        download "$redis_url" "$redis_tar" || {
            # Fallback: try downloading redis from another source
            redis_url="https://download.redis.io/releases/redis-7.2.7.tar.gz"
            download "$redis_url" "$redis_tar" || { err "Cannot download Redis."; return 1; }
        }
        mkdir -p "$redis_dir"
        tar xzf "$redis_tar" --strip-components=1 -C "$redis_dir" 2>/dev/null || tar xzf "$redis_tar" -C "$INSTALL_DIR"
        rm -f "$redis_tar"
    fi

    # Find the redis-server binary in the extracted directory
    local redis_bin
    redis_bin="$(find "$redis_dir" -name "redis-server" -type f 2>/dev/null | head -1)"
    if [ -n "$redis_bin" ]; then
        chmod +x "$redis_bin"
        ln -sf "$redis_bin" "$INSTALL_DIR/redis-server"
        ok "Redis installed from pre-built binary."
        return 0
    fi

    err "Could not find redis-server binary after extraction."
    return 1
}

start_redis() {
    local pidfile="${PID_DIR}/redis.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "Redis already running (PID $(cat "$pidfile"))"
        return 0
    fi

    local redis_cmd="redis-server"
    if [ -x "$INSTALL_DIR/redis-server" ]; then redis_cmd="$INSTALL_DIR/redis-server"; fi

    "$redis_cmd" \
        --daemonize yes \
        --pidfile "$pidfile" \
        --dir "$DATA_DIR/redis" \
        --bind 0.0.0.0 \
        --port 6379 \
        --requirepass "${REDIS_PASSWORD:-}" \
        --logfile "$LOG_DIR/redis.log" \
        --save 60 1000 2>&1

    sleep 1
    if [ -f "$pidfile" ]; then
        ok "Redis started (PID $(cat "$pidfile"))"
    else
        err "Redis failed. Check $LOG_DIR/redis.log"
        cat "$LOG_DIR/redis.log" 2>/dev/null | tail -5
        return 1
    fi
}

# ─── Install MongoDB ────────────────────────────────────────────────
install_mongo() {
    if command -v mongod &>/dev/null; then
        ok "mongod found: $(command -v mongod)"
        return 0
    fi

    # Try conda first
    local conda_bin
    if conda_bin="$(find_conda)"; then
        info "Installing MongoDB via conda..."
        local conda_env="${INSTALL_DIR}/conda_env"
        if [ ! -d "$conda_env" ]; then
            "$conda_bin" create -y -p "$conda_env" pymongo -c conda-forge > "$LOG_DIR/conda_mongo.log" 2>&1
        fi
    fi

    local arch; arch="$(detect_arch)"
    local mongo_version="7.0.15"
    local mongo_url="https://fastdl.mongodb.org/linux/mongodb-linux-${arch}-ubuntu2204-${mongo_version}.tgz"
    local mongo_tar="${INSTALL_DIR}/mongodb.tgz"
    local mongo_dir="${INSTALL_DIR}/mongodb"

    if [ ! -d "$mongo_dir" ]; then
        download "$mongo_url" "$mongo_tar" || {
            # Try older version
            mongo_version="6.0.19"
            mongo_url="https://fastdl.mongodb.org/linux/mongodb-linux-${arch}-ubuntu2204-${mongo_version}.tgz"
            download "$mongo_url" "$mongo_tar" || { err "Cannot download MongoDB."; return 1; }
        }
        mkdir -p "$mongo_dir"
        tar xzf "$mongo_tar" --strip-components=1 -C "$mongo_dir" 2>/dev/null || tar xzf "$mongo_tar" -C "$INSTALL_DIR"
        rm -f "$mongo_tar"
    fi

    if [ -f "$mongo_dir/bin/mongod" ]; then
        chmod +x "$mongo_dir/bin/mongod"
        ln -sf "$mongo_dir/bin/mongod" "$INSTALL_DIR/mongod"
        [ -f "$mongo_dir/bin/mongosh" ] && ln -sf "$mongo_dir/bin/mongosh" "$INSTALL_DIR/mongosh"
        [ -f "$mongo_dir/bin/mongo" ] && ln -sf "$mongo_dir/bin/mongo" "$INSTALL_DIR/mongo"
        ok "MongoDB installed locally."
        return 0
    fi

    err "Could not find mongod binary."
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
        warn "mongosh/mongo client not found. Replica set may need manual init."
    fi
}

# ─── Install MinIO ──────────────────────────────────────────────────
install_minio() {
    if command -v minio &>/dev/null; then ok "minio found."; return 0; fi
    local arch; arch="$(detect_arch)"
    local minio_bin="${INSTALL_DIR}/minio"

    if [ ! -f "$minio_bin" ]; then
        local minio_url="https://dl.min.io/server/minio/release/linux-${arch}/minio"
        download "$minio_url" "$minio_bin" || { err "Cannot download MinIO."; return 1; }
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
    "$minio_cmd" server "$DATA_DIR/minio" \
        --address ":9000" --console-address ":9001" \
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
    local arch; arch="$(detect_arch)"
    local lk_bin="${INSTALL_DIR}/livekit-server"

    if [ ! -f "$lk_bin" ]; then
        local lk_url="https://github.com/livekit/livekit/releases/download/v${LIVEKIT_VERSION}/livekit_${LIVEKIT_VERSION}_linux_${arch}.tar.gz"
        local lk_tar="${INSTALL_DIR}/livekit.tar.gz"
        download "$lk_url" "$lk_tar" || { err "Cannot download LiveKit."; return 1; }
        tar xzf "$lk_tar" -C "$INSTALL_DIR" livekit-server 2>/dev/null || tar xzf "$lk_tar" -C "$INSTALL_DIR"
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

    "$lk_cmd" --config "${INSTALL_DIR}/livekit.yaml" \
        > "$LOG_DIR/livekit.log" 2>&1 &

    echo $! > "$pidfile"
    sleep 1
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
    for svc in caddy livekit minio mongo redis; do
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
    for svc in redis mongo minio livekit; do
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
            install_redis  || { err "Redis install failed. Aborting."; exit 1; }
            install_mongo  || { err "MongoDB install failed. Aborting."; exit 1; }
            install_minio  || { err "MinIO install failed. Aborting."; exit 1; }
            install_livekit || { err "LiveKit install failed. Aborting."; exit 1; }
            echo ""
            info "Starting all services..."
            start_redis    || err "Redis start failed (non-fatal)"
            start_mongo    || err "MongoDB start failed (non-fatal)"
            start_minio    || err "MinIO start failed (non-fatal)"
            start_livekit  || err "LiveKit start failed (non-fatal)"
            echo ""
            status
            echo ""
            ok "Services started!"
            echo ""
            echo "  LiveKit: http://$(hostname -I 2>/dev/null | awk '{print $1}'):7880"
            echo "  (Connect your app to this address)"
            echo ""
            ;;
        stop)    stop_all ;;
        status)  status ;;
        restart) stop_all; sleep 2; main start ;;
        *)       echo "Usage: $0 {start|stop|status|restart}"; exit 1 ;;
    esac
}

main "$@"

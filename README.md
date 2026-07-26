# OpenVidu Local Deployment
Docker Compose files to run OpenVidu locally for development purposes.

## Requirements
On **Windows** and **MacOS**:
- **Docker Desktop**

On **Linux**:
- **Docker**
- **Docker Compose**

---

## No Docker? Use These Alternatives

If you **cannot install Docker** (e.g., no sudo/root access on a college DGX or shared server), you have three options:

### Option 1: Podman (Recommended - Drop-in Docker Replacement)

Podman runs containers rootless (no sudo needed). It uses the same images as Docker.

```sh
# Ask your admin to install podman (one-time):
sudo apt-get install -y podman podman-compose

# Or install podman-compose yourself:
pip3 install --user podman-compose
```

Then for **Community**:
```sh
cd community
./configure_lan_private_ip_linux.sh    # or set LAN_PRIVATE_IP in .env manually
./setup_podman.sh                     # generates podman-compose.yaml
podman-compose up
```

Or for **PRO**:
```sh
cd pro
./configure_lan_private_ip_linux.sh    # or set LAN_PRIVATE_IP in .env manually
./setup_podman.sh                     # generates podman-compose.yaml
podman-compose up
```

> **Note:** The `setup_podman.sh` scripts generate a `podman-compose.yaml` with Podman-specific fixes (e.g., `host.containers.internal` instead of `host.docker.internal`).

### Option 2: Native Installation (No Containers At All)

Installs Redis, MongoDB, MinIO, LiveKit, and Caddy directly on the host. No container runtime needed.

```sh
cd community    # or pro
chmod +x install_native.sh
./install_native.sh
```

Management:
```sh
./install_native.sh start    # Start all services
./install_native.sh stop     # Stop all services
./install_native.sh status   # Show service status
./install_native.sh restart  # Restart all services
```

> **Limitation:** The OpenVidu Meet, Dashboard, Ingress, and Egress services are proprietary Docker images. The native script installs the open-source components (Redis, MongoDB, MinIO, LiveKit, Caddy) but the proprietary services need the Docker images. For full functionality, use **Option 1 (Podman)**.

### Option 3: Ask Your Admin

Ask your DGX admin to pre-install Docker or Podman system-wide:
```sh
# For Docker (requires admin):
sudo apt-get install -y docker.io docker-compose-plugin

# For Podman (requires admin):
sudo apt-get install -y podman podman-compose
```

---

## OpenVidu COMMUNITY

### Install OpenVidu COMMUNITY

#### Windows

```sh
git clone https://github.com/OpenVidu/openvidu-local-deployment
cd openvidu-local-deployment/community
.\configure_lan_private_ip_windows.bat
```

#### Mac

```sh
git clone https://github.com/OpenVidu/openvidu-local-deployment
cd openvidu-local-deployment/community
./configure_lan_private_ip_mac.sh
```

#### Linux

```sh
git clone https://github.com/OpenVidu/openvidu-local-deployment
cd openvidu-local-deployment/community
./configure_lan_private_ip_linux.sh
```

### Run OpenVidu COMMUNITY

```sh
docker compose up
```

---

## OpenVidu PRO (Evaluation Mode)

> OpenVidu PRO can be executed locally in evaluation mode for free for development and testing purposes.
> Some limits apply: max 8 Participants across all Rooms and max 5 minutes duration per Room.

### Install OpenVidu PRO

#### Windows

```sh
git clone https://github.com/OpenVidu/openvidu-local-deployment
cd openvidu-local-deployment/pro
.\configure_lan_private_ip_windows.bat
```

#### Mac

```sh
git clone https://github.com/OpenVidu/openvidu-local-deployment
cd openvidu-local-deployment/pro
./configure_lan_private_ip_mac.sh
```

#### Linux

```sh
git clone https://github.com/OpenVidu/openvidu-local-deployment
cd openvidu-local-deployment/pro
./configure_lan_private_ip_linux.sh
```

### Run OpenVidu PRO

```sh
docker compose up
```

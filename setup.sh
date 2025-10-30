cat > setup.sh <<'EOF'
#!/bin/bash
set -euxo pipefail

LOGFILE=/var/log/attack-setup.log
exec > >(tee -a "$LOGFILE") 2>&1

# Args: GITLAB_EXTERNAL_URL GITLAB_ROOT_PASSWORD TIMEZONE SPLUNK_UF_URL SPLUNK_INDEXER_HOST SPLUNK_INDEXER_PORT
GITLAB_EXTERNAL_URL="${1:-http://127.0.0.1}"
GITLAB_ROOT_PASSWORD="${2:-}"
TIMEZONE="${3:-UTC}"
SPLUNK_UF_URL="${4:-}"
SPLUNK_INDEXER_HOST="${5:-}"
SPLUNK_INDEXER_PORT="${6:-9997}"

info(){ echo "[INFO] $*"; }
warn(){ echo "[WARN] $*"; }
err(){ echo "[ERROR] $*"; }

info "Starting Attack Lab setup: $(date)"
export DEBIAN_FRONTEND=noninteractive

# Basic update and small set of tools
apt-get update -y
apt-get install -y --no-install-recommends \
  curl wget git ca-certificates apt-transport-https gnupg lsb-release \
  unzip htop net-tools jq sudo python3-pip

# Ensure timezone
timedatectl set-timezone "${TIMEZONE}" || true

# Create attacker user
if ! id -u attacker >/dev/null 2>&1; then
  useradd -m -s /bin/bash attacker
  echo 'attacker:AttackLab123!' | chpasswd
  usermod -aG sudo attacker || true
fi

# Install Docker (convenience script)
if ! command -v docker >/dev/null 2>&1; then
  curl -fsSL https://get.docker.com | sh
fi
# Ensure docker service running and attacker in group
systemctl enable --now docker || true
if getent group docker >/dev/null 2>&1; then
  usermod -aG docker attacker || true
fi

# Lightweight GitLab CE: use the official image but run with minimal host mapping
info "Pulling & starting gitlab/gitlab-ce container (may take some minutes)..."
mkdir -p /srv/gitlab/{config,logs,data}
chown -R 1000:1000 /srv/gitlab || true

docker pull gitlab/gitlab-ce:latest || true
docker rm -f gitlab-ce >/dev/null 2>&1 || true
docker run -d --name gitlab-ce \
  --hostname gitlab \
  -p 8080:80 -p 8443:443 -p 2222:22 \
  -v /srv/gitlab/config:/etc/gitlab \
  -v /srv/gitlab/logs:/var/log/gitlab \
  -v /srv/gitlab/data:/var/opt/gitlab \
  --shm-size=256m \
  gitlab/gitlab-ce:latest || true

# Install PowerShell (best-effort) and Atomic module
if ! command -v pwsh >/dev/null 2>&1; then
  # Using snap as a broadly supported fallback
  if command -v snap >/dev/null 2>&1; then
    snap install powershell --classic || true
  else
    # try apt repository method (best-effort)
    curl -fsSL https://packages.microsoft.com/keys/microsoft.asc | gpg --dearmor > /usr/share/keyrings/microsoft.gpg || true
    DISTRO=$(lsb_release -is | tr '[:upper:]' '[:lower:]' || echo ubuntu)
    CODENAME=$(lsb_release -cs || echo focal)
    echo "deb [signed-by=/usr/share/keyrings/microsoft.gpg] https://packages.microsoft.com/repos/microsoft-${DISTRO}-${CODENAME} ${CODENAME} main" > /etc/apt/sources.list.d/microsoft.list || true
    apt-get update -y || true
    apt-get install -y powershell || true
  fi
fi

if command -v pwsh >/dev/null 2>&1; then
  pwsh -Command 'Set-PSRepository -Name "PSGallery" -InstallationPolicy Trusted -ErrorAction SilentlyContinue; Install-Module -Name Invoke-AtomicRedTeam -Force -Scope AllUsers' || warn "pwsh module install may have issues"
fi

# Clone atomic-red-team repo
if [ ! -d /opt/atomic-red-team ]; then
  git clone https://github.com/redcanaryco/atomic-red-team.git /opt/atomic-red-team || true
  chmod -R 755 /opt/atomic-red-team || true
fi

# Splunk Universal Forwarder installation & basic config
if [ -n "${SPLUNK_UF_URL}" ]; then
  TMP_PKG="/tmp/splunkuf.pkg"
  info "Downloading Splunk UF from ${SPLUNK_UF_URL}"
  if curl -fsSL -o "${TMP_PKG}" "${SPLUNK_UF_URL}"; then
    dpkg -i "${TMP_PKG}" || apt-get -f install -y || true
    if [ -x /opt/splunkforwarder/bin/splunk ]; then
      SPLUNK_BIN=/opt/splunkforwarder/bin/splunk
    elif [ -x /opt/splunk/bin/splunk ]; then
      SPLUNK_BIN=/opt/splunk/bin/splunk
    else
      SPLUNK_BIN=""
    fi

    if [ -n "${SPLUNK_BIN}" ]; then
      ${SPLUNK_BIN} enable boot-start --accept-license --answer-yes || true
      ${SPLUNK_BIN} start --accept-license --answer-yes || true

      UF_ETC="$(dirname $(dirname "${SPLUNK_BIN}"))/etc"
      UF_LOCAL="${UF_ETC}/system/local"
      mkdir -p "${UF_LOCAL}"
      cat > "${UF_LOCAL}/outputs.conf" <<OUT
[tcpout]
defaultGroup = default-autolb-group

[tcpout:default-autolb-group]
server = ${SPLUNK_INDEXER_HOST}:${SPLUNK_INDEXER_PORT}

[tcpout-server://${SPLUNK_INDEXER_HOST}:${SPLUNK_INDEXER_PORT}]
OUT

      cat > "${UF_LOCAL}/inputs.conf" <<INP
[default]
host = $(hostname -f)

[monitor:///var/log/syslog]
disabled = false
sourcetype = syslog

[monitor:///var/log/auth.log]
disabled = false
sourcetype = linux_secure
INP

      chown -R splunk:splunk "${UF_ETC}" || true
      ${SPLUNK_BIN} restart || true
      info "Splunk UF configured to forward to ${SPLUNK_INDEXER_HOST}:${SPLUNK_INDEXER_PORT}"
    else
      warn "Splunk binary not found after install; check package type."
    fi
  else
    warn "Failed to download Splunk UF from ${SPLUNK_UF_URL}"
  fi
else
  warn "No Splunk UF URL provided; skipping UF install"
fi

info "Setup script finished: $(date)"
EOF

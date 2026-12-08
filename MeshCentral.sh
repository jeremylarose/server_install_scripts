#!/usr/bin/env bash
set -Eeuo pipefail

# Run as root or with sudo.
if [[ "${EUID}" -eq 0 ]]; then
  SUDO=""
elif command -v sudo >/dev/null 2>&1; then
  SUDO="sudo"
else
  echo "ERROR: Run as root or install sudo." >&2
  exit 1
fi

MC_VERSION="${MC_VERSION:-1.3.2}"
MONGODB_VERSION="${MONGODB_VERSION:-9.0}"
NODE_MAJOR="${NODE_MAJOR:-26}"

if [[ ! -r /etc/os-release ]]; then
  echo "ERROR: Cannot identify the operating system." >&2
  exit 1
fi

# shellcheck disable=SC1091
source /etc/os-release

if [[ "${ID}" != "ubuntu" && "${ID}" != "debian" ]]; then
  echo "ERROR: This installer supports Ubuntu and Debian only." >&2
  exit 1
fi

CODENAME="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
if [[ -z "${CODENAME}" ]]; then
  echo "ERROR: Could not determine the OS codename." >&2
  exit 1
fi

ARCH="$(dpkg --print-architecture)"
case "${ARCH}" in
  amd64|arm64) ;;
  *)
    echo "ERROR: Unsupported architecture: ${ARCH}" >&2
    exit 1
    ;;
esac

export DEBIAN_FRONTEND=noninteractive

# Install base packages before adding third-party repositories.
${SUDO} apt-get install -y ca-certificates curl gnupg
${SUDO} mkdir -p /etc/apt/keyrings

# NodeSource repository.
NODE_KEYRING="/etc/apt/keyrings/nodesource.gpg"
curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
  | ${SUDO} gpg --dearmor --batch --yes -o "${NODE_KEYRING}"
${SUDO} chmod 0644 "${NODE_KEYRING}"
printf 'deb [signed-by=%s] https://deb.nodesource.com/node_%s.x nodistro main\n' \
  "${NODE_KEYRING}" "${NODE_MAJOR}" \
  | ${SUDO} tee /etc/apt/sources.list.d/nodesource.list >/dev/null

# Install MongoDB only when mongod is not already installed.
if command -v mongod >/dev/null 2>&1; then
  echo "MongoDB is already installed: $(mongod --version | head -n 1)"
else
  MONGODB_MAJOR="${MONGODB_VERSION%%.*}"
  MONGO_KEYRING="/usr/share/keyrings/mongodb-server-${MONGODB_MAJOR}.gpg"
  MONGO_KEY_URL="https://pgp.mongodb.com/server-${MONGODB_MAJOR}.asc"
  MONGO_SOURCE="/etc/apt/sources.list.d/mongodb-org-${MONGODB_VERSION}.list"
  MONGO_KEY_TMP="$(mktemp)"
  trap 'rm -f "${MONGO_KEY_TMP}"' EXIT

  # Remove stale MongoDB repository definitions/keyrings before apt update.
  # This prevents an old source from failing the update with NO_PUBKEY.
  ${SUDO} rm -f /etc/apt/sources.list.d/mongodb-org-*.list
  ${SUDO} rm -f /usr/share/keyrings/mongodb-server-*.gpg

  curl --fail --silent --show-error --location "${MONGO_KEY_URL}" \
    -o "${MONGO_KEY_TMP}"
  [[ -s "${MONGO_KEY_TMP}" ]] || {
    echo "ERROR: MongoDB signing-key download was empty." >&2
    exit 1
  }

  ${SUDO} gpg --dearmor --batch --yes \
    -o "${MONGO_KEYRING}" "${MONGO_KEY_TMP}"
  ${SUDO} chmod 0644 "${MONGO_KEYRING}"

  if [[ "${ID}" == "ubuntu" ]]; then
    REPO_COMPONENT="multiverse"
    REPO_ARCH="arch=${ARCH} "
  else
    REPO_COMPONENT="main"
    REPO_ARCH=""
  fi

  printf 'deb [%ssigned-by=%s] https://repo.mongodb.org/apt/%s %s/mongodb-org/%s %s\n' \
    "${REPO_ARCH}" "${MONGO_KEYRING}" "${ID}" "${CODENAME}" \
    "${MONGODB_VERSION}" "${REPO_COMPONENT}" \
    | ${SUDO} tee "${MONGO_SOURCE}" >/dev/null
fi

${SUDO} apt-get update

if ! command -v mongod >/dev/null 2>&1; then
  ${SUDO} apt-get install -y mongodb-org
  ${SUDO} systemctl daemon-reload
  ${SUDO} systemctl enable --now mongod
fi

# Allow Node.js to bind to ports below 1024.
${SUDO} setcap cap_net_bind_service=+ep /usr/bin/node

# Create the MeshCentral service account and directories.
if ! id meshcentral >/dev/null 2>&1; then
  ${SUDO} useradd -r -m -s /usr/sbin/nologin meshcentral
fi

${SUDO} mkdir -p /opt/meshcentral
${SUDO} chown -R meshcentral:meshcentral /opt/meshcentral

# Run npm as meshcentral with its own HOME/cache, never /root.
MC_HOME="$(getent passwd meshcentral | cut -d: -f6)"
if [[ -z "${MC_HOME}" || ! -d "${MC_HOME}" ]]; then
  echo "ERROR: Could not determine the meshcentral user's home directory." >&2
  exit 1
fi

${SUDO} mkdir -p "${MC_HOME}/.npm"
${SUDO} chown -R meshcentral:meshcentral "${MC_HOME}"

if [[ -n "${SUDO}" ]]; then
  ${SUDO} -H -u meshcentral env \
    HOME="${MC_HOME}" npm_config_cache="${MC_HOME}/.npm" \
    bash -c "cd /opt/meshcentral && npm install meshcentral@${MC_VERSION}"
else
  runuser -u meshcentral -- env \
    HOME="${MC_HOME}" npm_config_cache="${MC_HOME}/.npm" \
    bash -c "cd /opt/meshcentral && npm install meshcentral@${MC_VERSION}"
fi

${SUDO} mkdir -p /opt/meshcentral/meshcentral-files \
  /opt/meshcentral/meshcentral-data
${SUDO} chown -R meshcentral:meshcentral /opt/meshcentral
${SUDO} chmod -R 755 /opt/meshcentral/meshcentral-files

if [[ ! -f /opt/meshcentral/meshcentral-data/config.json ]]; then
  ${SUDO} cp /opt/meshcentral/node_modules/meshcentral/sample-config.json \
    /opt/meshcentral/meshcentral-data/config.json
  ${SUDO} sed -i 's/_MongoDb/MongoDb/' \
    /opt/meshcentral/meshcentral-data/config.json
  ${SUDO} sed -i 's/_MongoDbName/MongoDbName/' \
    /opt/meshcentral/meshcentral-data/config.json
  ${SUDO} sed -i 's/MongoDbChangeStream/_MongoDbChangeStream/' \
    /opt/meshcentral/meshcentral-data/config.json
fi

${SUDO} tee /etc/systemd/system/meshcentral.service >/dev/null <<'EOF'
[Unit]
Description=MeshCentral Server

[Service]
Type=simple
LimitNOFILE=1000000
ExecStart=/usr/bin/node /opt/meshcentral/node_modules/meshcentral
WorkingDirectory=/opt/meshcentral
Environment=NODE_ENV=production
User=meshcentral
Group=meshcentral
Restart=always
RestartSec=10
AmbientCapabilities=cap_net_bind_service

[Install]
WantedBy=multi-user.target
EOF

${SUDO} systemctl daemon-reload
${SUDO} systemctl enable --now meshcentral.service

sleep 30
echo "Installation of MeshCentral version ${MC_VERSION} complete."
echo "Go to https://localhost to access the site."

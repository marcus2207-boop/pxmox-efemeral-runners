#!/usr/bin/env bash

set -euo pipefail

RUNNER_ARCH="${RUNNER_ARCH:-x64}"
ACTIONS_RUNNER_VERSION="${ACTIONS_RUNNER_VERSION:-2.334.0}"
PYTHON_TOOLCACHE_VERSION="${PYTHON_TOOLCACHE_VERSION:-3.14.6}"
NODE_TOOLCACHE_VERSION="${NODE_TOOLCACHE_VERSION:-22.17.0}"
RUNNER_USER="${RUNNER_USER:-runner}"
RUNNER_HOME="/home/${RUNNER_USER}"
RUNNER_DIR="/opt/actions-runner"
TOOLCACHE_DIR="/opt/hostedtoolcache"

export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y --no-install-recommends \
  bash \
  build-essential \
  ca-certificates \
  curl \
  libbz2-dev \
  libffi-dev \
  liblzma-dev \
  libncursesw5-dev \
  libreadline-dev \
  libsqlite3-dev \
  libssl-dev \
  libxml2-dev \
  libxmlsec1-dev \
  lsb-release \
  zlib1g-dev \
  gpg \
  gzip \
  git \
  iproute2 \
  jq \
  python3 \
  python3-venv \
  python3-pip \
  tar \
  uidmap

apt-get install -y --no-install-recommends libicu72 \
  || apt-get install -y --no-install-recommends libicu74 \
  || apt-get install -y --no-install-recommends libicu70

install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg
. /etc/os-release
case "${ID}" in
  debian|ubuntu)
    docker_os="${ID}"
    ;;
  *)
    echo "Unsupported OS for Docker apt repository: ${ID}" >&2
    exit 1
    ;;
esac
printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/%s %s stable\n' "$(dpkg --print-architecture)" "${docker_os}" "${VERSION_CODENAME}" >/etc/apt/sources.list.d/docker.list

apt-get update
apt-get install -y --no-install-recommends \
  containerd.io \
  docker-buildx-plugin \
  docker-ce \
  docker-ce-cli \
  docker-compose-plugin

systemctl enable docker

if ! id -u "${RUNNER_USER}" >/dev/null 2>&1; then
  useradd --create-home --home-dir "${RUNNER_HOME}" --shell /bin/bash "${RUNNER_USER}"
fi
usermod -aG docker "${RUNNER_USER}"

install -d -m 0755 "${RUNNER_DIR}"
curl -fL "https://github.com/actions/runner/releases/download/v${ACTIONS_RUNNER_VERSION}/actions-runner-linux-${RUNNER_ARCH}-${ACTIONS_RUNNER_VERSION}.tar.gz" \
  -o /tmp/actions-runner.tar.gz
tar -xzf /tmp/actions-runner.tar.gz -C "${RUNNER_DIR}"
rm -f /tmp/actions-runner.tar.gz
chown -R "${RUNNER_USER}:${RUNNER_USER}" "${RUNNER_DIR}"

python_toolcache_prefix="${TOOLCACHE_DIR}/Python/${PYTHON_TOOLCACHE_VERSION}/x64"
if [[ ! -x "${python_toolcache_prefix}/bin/python3" ]]; then
  curl -fL "https://www.python.org/ftp/python/${PYTHON_TOOLCACHE_VERSION}/Python-${PYTHON_TOOLCACHE_VERSION}.tgz" \
    -o /tmp/python-toolcache.tgz
  install -d -m 0755 /tmp/python-toolcache-src "${python_toolcache_prefix}"
  tar -xzf /tmp/python-toolcache.tgz -C /tmp/python-toolcache-src --strip-components=1
  cd /tmp/python-toolcache-src
  ./configure \
    --prefix="${python_toolcache_prefix}" \
    --enable-shared \
    --with-ensurepip=install
  make -j"$(nproc)"
  make install
  echo "${python_toolcache_prefix}/lib" >/etc/ld.so.conf.d/python-${PYTHON_TOOLCACHE_VERSION}.conf
  ldconfig
  "${python_toolcache_prefix}/bin/python3" -m pip install --upgrade pip setuptools wheel
  touch "${TOOLCACHE_DIR}/Python/${PYTHON_TOOLCACHE_VERSION}/x64.complete"
  rm -rf /tmp/python-toolcache.tgz /tmp/python-toolcache-src
fi

node_toolcache_prefix="${TOOLCACHE_DIR}/node/${NODE_TOOLCACHE_VERSION}/x64"
if [[ ! -x "${node_toolcache_prefix}/bin/node" ]]; then
  curl -fL "https://nodejs.org/dist/v${NODE_TOOLCACHE_VERSION}/node-v${NODE_TOOLCACHE_VERSION}-linux-x64.tar.gz" \
    -o /tmp/node-toolcache.tar.gz
  install -d -m 0755 "${node_toolcache_prefix}"
  tar -xzf /tmp/node-toolcache.tar.gz -C "${node_toolcache_prefix}" --strip-components=1
  touch "${TOOLCACHE_DIR}/node/${NODE_TOOLCACHE_VERSION}/x64.complete"
  rm -f /tmp/node-toolcache.tar.gz
fi

chown -R "${RUNNER_USER}:${RUNNER_USER}" "${TOOLCACHE_DIR}"
chmod -R u+rwX,go+rX "${TOOLCACHE_DIR}"
ln -sf "${node_toolcache_prefix}/bin/node" /usr/local/bin/node
ln -sf "${node_toolcache_prefix}/bin/npm" /usr/local/bin/npm
ln -sf "${node_toolcache_prefix}/bin/npx" /usr/local/bin/npx
ln -sf "${node_toolcache_prefix}/bin/corepack" /usr/local/bin/corepack

apt-get clean
rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/* "${RUNNER_HOME}/.cache" /root/.cache
rm -rf /opt/actions-runner/_work /opt/actions-runner/_diag

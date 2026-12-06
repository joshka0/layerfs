#!/bin/bash
# Creates a LayerFS workbench container on a Linux Docker host (dev box, x86_64).
#   tools/orbstack/lfs-dev.sh <layerfs-tar> [lfs-dev]
#   tools/orbstack/lfs-dev.sh --refresh-tools <git-sha> [lfs-dev]
#
# --refresh-tools updates an existing workbench in place: it recopies the tools directory (the
# container bind-mounts it) from this checkout at <git-sha>, reapplies the proxy address with
# lfs-proxy-apply.sh (proxy.env, boot.env, then vm-boot.sh apply, which puts PROXY_IP on lo and
# starts its listener). It creates, removes and restarts nothing and leaves the data alone; a
# listener already running (old 127.0.0.1) keeps running. Safe to run again.
#
# Mirrors tools/orbstack/lfs-vm.sh (OrbStack on Mac), adapted for x86_64 Linux:
#   - Persistent Stores, agent-home, Sandbox overlays, and sibling service data
#     live on /mnt/ssd/<name> so / stays clean.
#   - A dedicated systemd --user av-proxy runs on host loopback with
#     LoadCredentialEncrypted (never writing plaintext tokens to disk) and
#     --vault-file locked to the workbench's vault, bridged into the container
#     via a bind-mounted Unix socket directory -> root socat on container
#     0.250.250.254:14390 (lo gets that address, OrbStack's gateway address on lfs-orb, so
#     rootless Docker builds reach the proxy as they do there). Zero network ports exposed.
#   - Parameterized by profile so a strictly separate Foxway-only workbench
#     (lfs-foxway-dev) can be added later with isolated storage, network, port,
#     and vault.
set -euo pipefail

usage() { echo "usage: $0 <layerfs-x86_64.tar> [lfs-dev] | $0 --refresh-tools <git-sha> [lfs-dev]" >&2; exit 64; }
[ "$#" -ge 1 ] && [ "$#" -le 3 ] || usage

# The files the container reads from its tools directory.
tool_files="lfs.mjs vm-boot.sh git-install.sh lfs-proxy-env.sh seccomp.json services.compose.yml services.dev.yml"
if [ "$1" = --refresh-tools ]; then
  [ "$#" -ge 2 ] || usage
  refresh_sha=$2
  name=${3:-lfs-dev}
else
  [ "$#" -le 2 ] || usage
  refresh_sha=
  bundle_tar=$(realpath "$1")
  name=${2:-lfs-dev}
  [ -f "$bundle_tar" ] || { echo "lfs-dev: missing bundle tar $bundle_tar" >&2; exit 66; }
fi

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
arch=$(uname -m)
case "$arch" in
  x86_64|amd64)
    deb_arch=amd64
    ast_grep_asset=app-x86_64-unknown-linux-gnu.zip
    ast_grep_sha256=40604c21c38d4c7581c56bdddeef277c56bf3c0113620aa96e78ae87e82366df ;;
  aarch64|arm64)
    deb_arch=arm64
    ast_grep_asset=app-aarch64-unknown-linux-gnu.zip
    ast_grep_sha256=c3ab2bd43959db28621dc1551c13ea5fe5db4c1fc7b18086dade6b65042c78d0 ;;
  *)
    echo "lfs-dev: unsupported architecture $arch" >&2; exit 64 ;;
esac

case "$name" in
  lfs-dev)
    root=${LFS_DEV_ROOT:-/mnt/ssd/lfs-dev}
    vault=${LFS_DEV_VAULT:-shared}
    [[ "$vault" != foxway* ]] || { echo "lfs-dev: personal workbench never uses a Foxway vault" >&2; exit 64; }
    ssh_port=${LFS_DEV_SSH_PORT:-2226}
    cpus=${LFS_DEV_CPUS:-12}
    memory=${LFS_DEV_MEMORY:-20G}
    av_proxy_port=${LFS_DEV_AV_PROXY_PORT:-14392}
    av_control_port=${LFS_DEV_AV_CONTROL_PORT:-14393}
    bridge_port=${LFS_DEV_BRIDGE_PORT:-47111}
    git_ssh_hosts="github.com gitlab.com"
    sandbox_prefix="layerfs-"
    service_forwards="5432:postgres:5432 6379:redis:6379 9000:rustfs:9000"
    ;;
  *)
    echo "lfs-dev: unknown workbench profile '$name' (expected lfs-dev)" >&2
    exit 64 ;;
esac

if [ -n "$refresh_sha" ]; then
  # Host docker must not inherit an agent's proxy settings.
  unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NO_PROXY no_proxy ALL_PROXY all_proxy
  docker container inspect "$name" >/dev/null 2>&1 \
    || { echo "lfs-dev: no container $name to refresh; --refresh-tools never creates one" >&2; exit 1; }
  prefix=$(git -C "$here" rev-parse --show-prefix)
  commit=$(git -C "$here" rev-parse --verify --quiet "$refresh_sha^{commit}") \
    || { echo "lfs-dev: unknown commit $refresh_sha in this checkout" >&2; exit 66; }
  stage=$(mktemp -d)
  trap 'rm -rf "$stage"' EXIT
  # From the top level: archive run inside a subfolder keeps only that folder's own pathspec.
  git -C "$(git -C "$here" rev-parse --show-toplevel)" archive "$commit:${prefix%/}" | tar -x -C "$stage"
  for f in $tool_files lfs-proxy-apply.sh; do
    [ -f "$stage/$f" ] || { echo "lfs-dev: $f is missing at $commit" >&2; exit 66; }
  done
  # Copy file by file into the existing directory: the container's bind mount follows the directory.
  for f in $tool_files; do cp -f "$stage/$f" "$root/opt/layerfs/tools/$f"; done
  chmod 755 "$root/opt/layerfs/tools/vm-boot.sh" "$root/opt/layerfs/tools/git-install.sh" "$root/opt/layerfs/tools/lfs-proxy-env.sh"
  # The extracted copy applies the proxy, so the whole refresh comes from the one commit.
  "$stage/lfs-proxy-apply.sh" "$name" --vault "$(cat "$root/vault-name" 2>/dev/null || echo "$vault")" --shim 0.250.250.254:14390
  echo "lfs-dev: refreshed tools of $name from $commit"
  exit 0
fi

broker_url=${AGENT_VAULT_ADDR:-http://ubuntu-8gb-hel1-1.tailbf79e9.ts.net:14321}
broker_host=${broker_url#http://}; broker_host=${broker_host%%:*}
cred_file=${LFS_DEV_CRED_FILE:-$HOME/.config/agent-vault/credentials/agent-token.cred}
av_proxy_bin=${LFS_DEV_AV_PROXY:-$HOME/.local/share/skills-sync/checkout/skills/agent-vault/scripts/av-proxy}
sfw_entry=$(readlink -f "$(command -v sfw)")
sfw_package=$(dirname "$(dirname "$sfw_entry")")

[ -f "$cred_file" ] || { echo "lfs-dev: missing Agent Vault credential file $cred_file" >&2; exit 66; }
[ -x "$av_proxy_bin" ] || { echo "lfs-dev: missing executable av-proxy at $av_proxy_bin" >&2; exit 66; }
[ -f "$sfw_package/dist/sfw.mjs" ] || { echo "lfs-dev: missing sfw dist under $sfw_package" >&2; exit 66; }
command -v socat >/dev/null || { echo "lfs-dev: missing socat on host" >&2; exit 69; }
command -v docker >/dev/null || { echo "lfs-dev: missing docker on host" >&2; exit 69; }

ssh_bind=${LFS_DEV_SSH_BIND:-$(tailscale ip -4 2>/dev/null | head -n 1 || true)}
[ -n "$ssh_bind" ] || ssh_bind=127.0.0.1

# Never inherit an agent's proxy env for host docker/curl operations.
unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NO_PROXY no_proxy ALL_PROXY all_proxy

# Discover broker MITM port and verify broker health before touching units or containers.
hdr=$(mktemp)
trap 'rm -f "$hdr"' EXIT
curl -fsS --noproxy '*' -m 10 -D "$hdr" -o /dev/null "$broker_url/v1/mitm/ca.pem" \
  || { echo "lfs-dev: broker does not answer at $broker_url" >&2; exit 69; }
mitm_port=$(tr -d '\r' < "$hdr" | sed -n 's/^[Xx]-[Mm][Ii][Tt][Mm]-[Pp][Oo][Rr][Tt]: *\([0-9][0-9]*\).*/\1/p' | head -n 1)
[ -n "$mitm_port" ] || { echo "lfs-dev: broker sent no X-MITM-Port header" >&2; exit 69; }

# Persistent directories on SSD.
mkdir -p "$root/data" "$root/sandboxes" "$root/host-run" "$root/opt/layerfs/tools"
chmod 700 "$root/host-run"
if [ -n "$service_forwards" ]; then
  mkdir -p "$root/services/postgres" "$root/services/redis" "$root/services/rustfs"
  # rustfs runs as non-root uid inside its image.
  chmod 777 "$root/services/rustfs"
fi
printf '%s\n' "$vault" > "$root/vault-name"
chmod 600 "$root/vault-name"

# Unpack pinned LayerFS bundle (bundle/, sdk/, tools/lfs.mjs) and stage host tools beside it.
stage=$(mktemp -d "$root/opt/.layerfs.XXXXXX")
tar -xf "$bundle_tar" -C "$stage"
mkdir -p "$stage/tools" "$stage/sdk"
for f in $tool_files; do
  cp -f "$here/$f" "$stage/tools/$f"
done
if [ -d "$here/../../sdk/js/operator" ]; then
  rm -rf "$stage/sdk/operator"
  cp -R "$here/../../sdk/js/operator" "$stage/sdk/operator"
fi
chmod 755 "$stage/tools/vm-boot.sh" "$stage/tools/git-install.sh" "$stage/tools/lfs-proxy-env.sh"
rm -rf "$root/opt/layerfs.old"
[ ! -d "$root/opt/layerfs" ] || mv "$root/opt/layerfs" "$root/opt/layerfs.old"
mv "$stage" "$root/opt/layerfs"
rm -rf "$root/opt/layerfs.old"

# Install and start dedicated vault-locked av-proxy + Unix socket bridge as systemd --user units.
unit_dir=$HOME/.config/systemd/user
mkdir -p "$unit_dir"
cat > "$unit_dir/${name}-av-proxy.service" <<EOF
[Unit]
Description=Agent Vault local proxy for $name (vault $vault)
After=network-online.target

[Service]
Type=simple
LoadCredentialEncrypted=agent-vault-token:$cred_file
ExecStart=/usr/bin/python3 -I $av_proxy_bin --listen 127.0.0.1:$av_proxy_port --upstream $broker_host:$mitm_port --token-file %d/agent-vault-token --vault-file $root/vault-name --control-listen 127.0.0.1:$av_control_port --control-upstream $broker_url
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
EOF

cat > "$unit_dir/${name}-av-sock.service" <<EOF
[Unit]
Description=Agent Vault Unix socket bridge for $name
After=${name}-av-proxy.service
Requires=${name}-av-proxy.service

[Service]
Type=simple
ExecStart=/usr/bin/socat UNIX-LISTEN:$root/host-run/av-proxy.sock,fork,unlink-early,mode=600 TCP:127.0.0.1:$av_proxy_port
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
EOF

cat > "$unit_dir/${name}-bridge-sock.service" <<EOF
[Unit]
Description=lfs-bridge Unix socket bridge for $name
After=lfs-bridge-tunnel.service
Requires=lfs-bridge-tunnel.service

[Service]
Type=simple
ExecStart=/usr/bin/socat UNIX-LISTEN:$root/host-run/lfs-bridge.sock,fork,unlink-early,mode=600 TCP:127.0.0.1:$bridge_port
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
EOF

systemctl --user daemon-reload
systemctl --user enable --now "${name}-av-proxy.service" "${name}-av-sock.service"
if systemctl --user cat lfs-bridge-tunnel.service >/dev/null 2>&1; then
  systemctl --user enable --now "${name}-bridge-sock.service"
else
  systemctl --user enable "${name}-bridge-sock.service" || true
  echo "lfs-dev: lfs-bridge-tunnel.service not installed; enabled ${name}-bridge-sock.service" >&2
fi

# Wait for av-proxy control listener and fetch broker CA.
ca_pem=""
for _ in $(seq 1 20); do
  if ca_pem=$(curl -fsS --noproxy '*' -m 2 "http://127.0.0.1:$av_control_port/v1/mitm/ca.pem" 2>/dev/null); then
    break
  fi
  sleep 0.5
done
[ -n "$ca_pem" ] || { echo "lfs-dev: ${name}-av-proxy did not answer on 127.0.0.1:$av_control_port" >&2; exit 69; }
[ -S "$root/host-run/av-proxy.sock" ] || { echo "lfs-dev: missing socket $root/host-run/av-proxy.sock" >&2; exit 69; }

docker network inspect "$name" >/dev/null 2>&1 || docker network create "$name" >/dev/null

if docker container inspect "$name" >/dev/null 2>&1; then
  echo "lfs-dev: container $name already exists; remove it first if you want a recreate (docker rm -f $name)" >&2
  exit 1
fi

docker run -d --init --name "$name" --cpus "$cpus" --memory "$memory" \
  --cap-add CAP_SYS_ADMIN --cap-add CAP_NET_ADMIN --cap-add CAP_SYS_PTRACE \
  --device /dev/fuse --device /dev/net/tun \
  --security-opt apparmor=unconfined \
  --security-opt systempaths=unconfined \
  --security-opt "seccomp=$root/opt/layerfs/tools/seccomp.json" \
  --network "$name" --restart unless-stopped \
  -p "$ssh_bind:$ssh_port:22" \
  -v "$root/data:/var/lib/layerfs-data" \
  -v "$root/sandboxes:/var/lib/layerfs" \
  -v "$root/host-run:/run/lfs-host" \
  -v "$root/opt/layerfs/bundle:/opt/layerfs/bundle:ro" \
  -v "$root/opt/layerfs/sdk:/opt/layerfs/sdk:ro" \
  -v "$root/opt/layerfs/tools:/opt/layerfs/tools:ro" \
  node:24-trixie-slim /opt/layerfs/tools/vm-boot.sh run

printf '%s\n' "$ca_pem" | docker exec -i "$name" sh -c 'cat > /opt/agent-vault-ca.pem && chmod 644 /opt/agent-vault-ca.pem'
docker exec "$name" mkdir -p /opt/sfw/dist /opt/sfw/.sfw-cache
docker exec -i "$name" sh -c 'cat > /opt/sfw/dist/sfw.mjs' < "$sfw_package/dist/sfw.mjs"
docker exec -i "$name" sh -c 'cat > /opt/sfw/package.json' < "$sfw_package/package.json"

docker exec -i \
  -e BRIDGE_PORT="$bridge_port" \
  -e GIT_SSH_HOSTS="$git_ssh_hosts" \
  -e SERVICE_FORWARDS="$service_forwards" \
  -e SANDBOX_PREFIX="$sandbox_prefix" \
  -e DEB_ARCH="$deb_arch" \
  -e AST_GREP_ASSET="$ast_grep_asset" \
  -e AST_GREP_SHA256="$ast_grep_sha256" \
  "$name" bash -s <<'SETUP'
set -eu
umask 022
data=/var/lib/layerfs-data
mkdir -p "$data/home" "$data/stores" "$data/agent-home" "$data/ssh-host-keys" /etc/lfs-vm
chmod 700 "$data/ssh-host-keys" "$data/home"

cat > /etc/lfs-vm/boot.env <<BOOT
GATEWAY=""
BRIDGE_PORT=$BRIDGE_PORT
BRIDGE_UNIX_SOCK=/run/lfs-host/lfs-bridge.sock
PROXY_IP=0.250.250.254
PROXY_PORT=14390
PROXY_UNIX_SOCK=/run/lfs-host/av-proxy.sock
GIT_SSH_HOSTS="$GIT_SSH_HOSTS"
SERVICE_FORWARDS="$SERVICE_FORWARDS"
TCP_EGRESS=""
BOOT

ln -sfn "$data/agent-home" /home/agent
id agent >/dev/null 2>&1 || useradd -u 501 -g 20 -M -d /home/agent -s /bin/bash agent
chown 501:20 "$data/agent-home" /opt/sfw/.sfw-cache

printf '#!/bin/sh\nexec node /opt/sfw/dist/sfw.mjs "$@"\n' > /usr/local/bin/sfw
cat > /usr/local/bin/lfs <<'LFS'
#!/bin/sh
export LAYERFS_RUNTIME=process LAYERFS_HOME=/var/lib/layerfs-data/home \
  LAYERFS_DAEMON=/opt/layerfs/bundle/layerfs-daemon LAYERFS_NATIVE=/opt/layerfs/bundle/layerfs.node \
  LAYERFS_STORE_ROOT=/var/lib/layerfs-data/stores LAYERFS_CONTAINER_PREFIX=@SANDBOX_PREFIX@
exec node /opt/layerfs/tools/lfs.mjs "$@"
LFS
sed -i "s|@SANDBOX_PREFIX@|$SANDBOX_PREFIX|" /usr/local/bin/lfs
chmod 755 /usr/local/bin/sfw /usr/local/bin/lfs

cat > /etc/dpkg/dpkg.cfg.d/lfs-vm <<'DPKG'
path-exclude /usr/share/doc/*
path-include /usr/share/doc/*/copyright
path-exclude /usr/share/man/*
path-exclude /usr/share/info/*
path-exclude /usr/share/locale/*
path-include /usr/share/locale/locale.alias
DPKG

DEBIAN_FRONTEND=noninteractive apt-get -qq update >/dev/null
DEBIAN_FRONTEND=noninteractive apt-get -qq install -y --no-install-recommends git openssh-client curl wget \
  ca-certificates gnupg netbase unzip xz-utils bzip2 file patch less pkg-config autoconf automake libtool \
  libssl-dev libffi-dev zlib1g-dev libsqlite3-dev libpq-dev libreadline-dev libyaml-dev libbz2-dev \
  liblzma-dev libxml2-dev libcurl4-openssl-dev libpcre2-dev libexpat1-dev >/dev/null
DEBIAN_FRONTEND=noninteractive apt-get -qq install -y --no-install-recommends iptables openssh-server \
  iproute2 rsync zstd clang libsecret-1-0 >/dev/null
DEBIAN_FRONTEND=noninteractive apt-get -qq install -y --no-install-recommends procps build-essential \
  sqlite3 python3-venv postgresql-client ffmpeg chromium fonts-noto-core xvfb >/dev/null
DEBIAN_FRONTEND=noninteractive apt-get -qq install -y --no-install-recommends socat >/dev/null
DEBIAN_FRONTEND=noninteractive apt-get -qq install -y --no-install-recommends ripgrep jq fd-find bubblewrap zsh >/dev/null
ln -sfn /usr/bin/fdfind /usr/local/bin/fd

# ast-grep in /usr/local/bin so codemode's bubblewrap fork sandbox can execute it.
ast_grep_version=0.51.2
ast_grep_tmp=$(mktemp -d)
curl -fsSL -o "$ast_grep_tmp/ast-grep.zip" \
  "https://github.com/ast-grep/ast-grep/releases/download/$ast_grep_version/$AST_GREP_ASSET"
[ "$(sha256sum "$ast_grep_tmp/ast-grep.zip" | awk '{ print $1 }')" = "$AST_GREP_SHA256" ] \
  || { rm -rf "$ast_grep_tmp"; echo "lfs-dev: ast-grep $ast_grep_version digest mismatch" >&2; exit 1; }
unzip -q -o "$ast_grep_tmp/ast-grep.zip" ast-grep -d "$ast_grep_tmp"
install -m 0755 "$ast_grep_tmp/ast-grep" /usr/local/bin/ast-grep
rm -rf "$ast_grep_tmp"

# Rootless Docker from Docker's Debian repository, key checked by fingerprint.
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
[ "$(gpg --show-keys --with-colons /etc/apt/keyrings/docker.asc 2>/dev/null | awk -F: '/^fpr/ { print $10; exit }')" \
  = 9DC858229FC7DD38854AE2D88D81803C0EBFCD88 ] || { echo "lfs-dev: Docker apt key fingerprint mismatch" >&2; exit 1; }
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$DEB_ARCH signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian trixie stable" \
  > /etc/apt/sources.list.d/docker.list
DEBIAN_FRONTEND=noninteractive apt-get -qq update >/dev/null
docker_version=5:29.9.1-1~debian.13~trixie
DEBIAN_FRONTEND=noninteractive apt-get -qq install -y --no-install-recommends uidmap slirp4netns \
  docker-ce=$docker_version docker-ce-cli=$docker_version docker-ce-rootless-extras=$docker_version \
  docker-compose-plugin=5.6.0-1~debian.13~trixie >/dev/null

/opt/layerfs/tools/git-install.sh
apt-get -qq clean
rm -rf /var/lib/apt/lists/*

cat /etc/ssl/certs/ca-certificates.crt /opt/agent-vault-ca.pem > /opt/ca-bundle.pem
grep -q '^agent:' /etc/subuid || echo agent:100000:65536 >> /etc/subuid
grep -q '^agent:' /etc/subgid || echo agent:100000:65536 >> /etc/subgid

if ls "$data"/ssh-host-keys/ssh_host_* >/dev/null 2>&1; then
  cp "$data"/ssh-host-keys/ssh_host_* /etc/ssh/
else
  cp /etc/ssh/ssh_host_* "$data/ssh-host-keys/"
fi

cat > /etc/ssh/sshd_config.d/lfs-vm.conf <<'SSHD'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
AllowUsers agent
MaxSessions 100
StreamLocalBindUnlink yes
SSHD
usermod -p '*' agent
pkill -x sshd || true
/opt/layerfs/tools/vm-boot.sh apply
echo LFS_DEV_READY
SETUP

if [ -n "$service_forwards" ]; then
  LFS_DEV_NET="$name" LFS_DEV_ROOT="$root" docker compose \
    -f "$root/opt/layerfs/tools/services.compose.yml" \
    -f "$root/opt/layerfs/tools/services.dev.yml" up -d --quiet-pull
fi

"$root/opt/layerfs/tools/lfs-proxy-env.sh" "$name" --vault "$vault" --shim 0.250.250.254:14390 --gateway 127.0.0.1 \
  | docker exec -i -u 501:20 "$name" sh -c 'umask 077; mkdir -p /home/agent/.lfs; cat > /home/agent/.lfs/proxy.env'

docker exec -i -u 501:20 "$name" sh -s <<'PROFILE'
umask 022
mkdir -p /home/agent/.lfs
cat > /home/agent/.lfs/profile.sh <<'SH'
# The workbench toolset (lfs-bridge install-vm), at the Mac versions.
export PATH="$HOME/.local/bin:$HOME/.bun/bin:$HOME/.cargo/bin:$PATH"
export LANG=C.UTF-8 LC_ALL=C.UTF-8
export DOCKER_HOST=unix:///run/user/501/docker.sock
for f in "$HOME/.lfs/proxy.env" "$HOME/.lfs/bridge.env"; do [ ! -f "$f" ] || . "$f"; done
SH
for rc in /home/agent/.bashrc /home/agent/.profile; do
  grep -qs '.lfs/profile.sh' "$rc" || echo '. "$HOME/.lfs/profile.sh"' >> "$rc"
done
PROFILE

echo "lfs-dev: ready ($name on $ssh_bind:$ssh_port, data $root, vault $vault)"

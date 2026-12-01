#!/bin/zsh
# Creates a workbench: one long-running Linux container in OrbStack (Docker)
# that holds the LayerFS Stores, their daemons and the agents. Agents run as
# uid 501 (`agent`); the LayerFS control (`lfs`) and the daemons run as root.
#
# usage: tools/orbstack/lfs-vm.sh <bundle-dir> [lfs-orb|lfs-foxway]
#   <bundle-dir> holds layerfs-daemon and layerfs.node (process-e2e.sh makes it).
#   Run it in a shell proxied through the workbench's vault:
#   `agent-vault-run shared -- tools/orbstack/lfs-vm.sh <bundle-dir>` for `lfs-orb`,
#   `agent-vault-run foxway-workspace-dev -- tools/orbstack/lfs-vm.sh <bundle-dir> lfs-foxway`.
#   The Mac av-proxy must run (skills agent-vault/scripts/av-proxy-install). Agents reach it
#   through the OrbStack gateway with a proxy URL that names the vault of that shell
#   (AGENT_VAULT_VAULT) and holds no token (tools/orbstack/lfs-proxy-env.sh).
#
# Two workbenches, so Foxway files and credentials never share a container
# with personal work:
#   lfs-orb      personal repos: vault `shared`, SSH to github.com and
#                gitlab.com, the shared services, volume `lfs-data`, port 2223.
#   lfs-foxway   Foxway repos: a `foxway*` vault, SSH to ssh.dev.azure.com
#                only, no shared services, no /share, only the Foxway
#                summaries of the vault, volume `lfs-foxway-data`, port 2224. Its Sandboxes are
#                foxway-<project>-<n>, so a Sandbox path names its workbench
#                (memoryd and lfs-bridge file Foxway sessions by it).
# The rest of this text describes `lfs-orb`; `lfs-foxway` is the same except
# for those settings.
#
# Lasting state lives on the named volume `lfs-data` (made once), mounted at
# /var/lib/layerfs-data: the LayerFS home and Stores, and the agent home with
# its agent harnesses and logins. Recreating the container keeps them;
# Sandboxes (daemons, Overlays, mounts) start fresh and are reclaimed, unless
# LFS_SANDBOX_VOLUME names the volume that the replaced container had at
# /var/lib/layerfs: then vm-boot.sh reopens its Workspaces as after a restart
# (ADR 0007).
#
# A shared folder, read-write both ways: $LFS_SHARE (default ~/lfs-share) on
# the Mac is /share in the VM. Agents can write there, so treat its files as
# untrusted on the Mac.
#
# Parts of the fleet-memory Obsidian vault ($LFS_VAULT, default
# ~/vaults/fleet-memory), at /vaults/fleet-memory and, for agents, at
# ~/vaults as on the Mac: features, diagrams and this year's summaries
# read-write, router read-only. There the generated memory pages stay out (agents
# read them with `mac mem`), and so do summaries/foxway and the rest of
# summaries: Foxway data must not reach the devin harness in the VM.
# Each year's summaries folder is its own mount: at a new year, add it and
# recreate. Removal condition: Foxway summaries move out of summaries/.
#
# The memoryd daemon runs in `lfs-orb` (memoryd ADR 0069). It reads these
# Mac folders read-only at their Mac paths, so its folder keys match the
# Mac's: the transcript roots of ~/.config/memoryd/config.json that have no
# `host`, the pull mirror ~/.local/share/memoryd/remote, ~/repos, the Herdr
# worktrees ~/.herdr/worktrees (a quarter of Mac sessions start there), the
# summaries vault of that config, the feature notes folder beside it
# (memoryd reads `features` beside the summaries root) and ~/.local/state/wt. The Mac's `mem` runs
# in `lfs-orb` too, so ~/.local/state/memoryd (its compact state, which the
# Mac's hooks read) is read-write. Agents can read them too, Foxway
# transcripts, summaries and repositories included, and write that state:
# the operator accepted that on 2026-11-10. A new root needs a recreate.
#
# The Obsidian mirror of memoryd writes the vault from `lfs-orb` (topics,
# sessions, scopes, repos and the index note), so the whole vault is
# read-write at its Mac path, for every agent: the operator accepted that on
# 2026-11-23 (ADR 0007). Read-only on top of it: summaries and features
# (memoryd reads them), and router and .obsidian (the mirror never writes
# them). Docker mounts a parent folder before its children, in any flag order.
#
# Agents may use DNS and HTTPS to any host, the Agent Vault proxy, the Mac
# bridge, SSH of github.com and gitlab.com, and in `lfs-orb` the span endpoint
# of memoryd (iptables rules for uid 501). Root is not limited. vm-boot.sh applies the
# rule and starts sshd at each container start.
#
# The base is node:24-bookworm-slim; agents cannot install apt packages, so
# every package they need is listed here. Docs, man pages and translations
# are not installed (/etc/dpkg/dpkg.cfg.d/lfs-vm), nor recommended packages.
# iproute2 gives `ss`, which Herdr UI uses to list the ports agents listen on.
# rsync and zstd let memoryd on the Mac pull agent transcripts over SSH.
# clang (14 or newer) lets Bend build native binaries (`bend <file> -o <out>`).
# libsecret-1-0 is loaded by npm postinstall steps (uniwind-pro in praze).
# The base tools line holds what the full node image gave and agents use:
# Git, SSH, curl and archive tools, and the headers that native npm, Python
# and Rust builds and mise's source builds link (OpenSSL, libffi, zlib,
# SQLite, libpq, readline, libyaml, bzip2, xz, libxml2, libcurl).
# The next line holds what the active repos' builds and tests need:
# procps and build-essential (praze, yada, Rust crates), sqlite3
# (herdr-blackboard), python3-venv (dreamd, herdr-loom), postgresql-client
# (turtlr, infra-kit; Debian's 15), ffmpeg (dearday, praze-landing), and
# chromium, fonts-noto-core and xvfb for browser tests (jev-hand, effect-folio,
# pilotprospector, praze-landing). ripgrep, jq and fd-find (as `fd`) are
# the search tools agents expect. bubblewrap, zsh, and pinned /usr/local/bin/ast-grep
# provide the Linux fork sandbox prerequisites for `codemode`.
# Upstream Git goes to /usr/local (git-install.sh, built once and kept on
# the data volume): memoryd needs Git 2.42 or later, and bookworm has 2.39.
# libpcre2 and libexpat are its build and run dependencies.
#
# The shared services of services.compose.yml that every agent uses on
# 127.0.0.1: Postgres, Redis and RustFS. OrbStack runs them as sibling
# containers on the Docker network `lfs-orb` (services.orb.yml), and socat
# forwards each port to the workbench's loopback. No Docker runs inside
# `lfs-orb`.
#
# sshd takes key logins for `agent` only, on 127.0.0.1:$LFS_VM_SSH_PORT
# (default 2223) of the Mac. Put public keys in /home/agent/.ssh/authorized_keys;
# the host keys live on the volume, so they survive a recreate.
# One connection takes 100 sessions (the sshd default is 10): the Mac's `mem`
# and `memoryd` run here through one shared connection (memoryd ADR 0069,
# amendment of 2026-11-11), and each of their calls is a session.
#
# Agents run their own Docker (ADR 0005): rootless dockerd as `agent`, which
# vm-boot.sh starts, with its data in the agent home. Its containers see the
# Workspaces and publish ports on the workbench's loopback, and root in them
# is uid 501 outside. It needs /dev/net/tun, a writable /proc/sys and the
# seccomp profile seccomp.json (seccomp.sh writes it).
#
# The Herdr plugin joshka.lfs-bridge (herdr-plugins) makes this container the
# Herdr machine `lfs orb` and installs the agent harnesses.
set -eu
repo=${0:A:h:h:h}
bundle=${1:?usage: lfs-vm.sh <bundle-dir>}
sfw_package=$(dirname "$(dirname "$(readlink -f "$(whence -p sfw)")")")
name=${2:-lfs-orb}
vault=${LFS_VAULT:-$HOME/vaults/fleet-memory}
year=$(date +%Y)
# OrbStack's VM has 16 GB unless its memory_mib setting says otherwise.
case $name in
  lfs-orb)
    [[ ${AGENT_VAULT_VAULT:-} != foxway* ]] || { echo "lfs-vm: lfs-orb never uses a Foxway vault" >&2; exit 64; }
    volume=lfs-data ssh_port=${LFS_VM_SSH_PORT:-2223} memory=${LFS_VM_MEMORY:-12G}
    git_ssh_hosts="github.com gitlab.com" sandbox_prefix=layerfs-
    service_forwards="5432:postgres:5432 6379:redis:6379 9000:rustfs:9000"
    mkdir -p "$vault/summaries/$year"
    share=${LFS_SHARE:-$HOME/lfs-share}
    mkdir -p "$share"
    vault_mounts=(-v "$share":/share -v "$vault/features":/vaults/fleet-memory/features -v "$vault/diagrams":/vaults/fleet-memory/diagrams
      -v "$vault/summaries/$year":"/vaults/fleet-memory/summaries/$year"
      -v "$vault/router":/vaults/fleet-memory/router:ro)
    memoryd_config=${MEMORYD_CONFIG:-$HOME/.config/memoryd/config.json}
    [[ -f $memoryd_config ]] || { echo "lfs-vm: lfs-orb needs the memoryd config $memoryd_config" >&2; exit 64; }
    memoryd_dirs=(${(f)"$(python3 -I -c 'import json, os, sys
c = json.load(open(sys.argv[1]))
for r in c["roots"]:
    if "host" not in r: print(r["path"])
if c.get("summaries"):
    print(c["summaries"]["root"])
    print(os.path.join(os.path.dirname(c["summaries"]["root"]), "features"))' "$memoryd_config")"} \
      "$HOME/.local/share/memoryd/remote" "$HOME/repos" "$HOME/.herdr/worktrees" "$HOME/.local/state/wt")
    # memoryd sends its spans to the `otlp` endpoint of that config. Agents may reach that one
    # address and port, and no other port of that host.
    tcp_egress=$(python3 -I -c 'import json, sys, urllib.parse
u = urllib.parse.urlparse(json.load(open(sys.argv[1])).get("otlp") or "")
print(f"{u.hostname}:{u.port}" if u.hostname and u.port else "")' "$memoryd_config")
    memoryd_mounts=()
    for dir in $memoryd_dirs; do
      [[ -d $dir ]] && memoryd_mounts+=(-v "${dir}:${dir}:ro")
    done
    # The Mac's mem hooks and mem in lfs-orb share the compact state.
    mkdir -p "$HOME/.local/state/memoryd"
    memoryd_mounts+=(-v "$HOME/.local/state/memoryd:$HOME/.local/state/memoryd")
    # The mirror's vault, read-write at its Mac path; the read-only mounts sit on top.
    memoryd_mounts+=(-v "$vault:$vault")
    for dir in "$vault/router" "$vault/.obsidian"; do
      if [[ -d $dir ]]; then memoryd_mounts+=(-v "${dir}:${dir}:ro"); fi
    done ;;
  lfs-foxway)
    [[ ${AGENT_VAULT_VAULT:-} == foxway* ]] || { echo "lfs-vm: lfs-foxway needs a Foxway vault (agent-vault-run foxway-workspace-dev)" >&2; exit 64; }
    volume=lfs-foxway-data ssh_port=${LFS_VM_SSH_PORT:-2224} memory=${LFS_VM_MEMORY:-8G}
    git_ssh_hosts="ssh.dev.azure.com" sandbox_prefix=foxway- tcp_egress=""
    service_forwards=""
    mkdir -p "$vault/summaries/foxway"
    vault_mounts=(-v "$vault/summaries/foxway":/vaults/fleet-memory/summaries/foxway)
    memoryd_mounts=() ;;
  *) echo "usage: lfs-vm.sh <bundle-dir> [lfs-orb|lfs-foxway]" >&2; exit 64 ;;
esac

# The docker commands must not inherit an agent's proxy settings.
unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NO_PROXY no_proxy ALL_PROXY all_proxy
bridge_port=${LFS_BRIDGE_PORT:-47111}
# The Mac av-proxy: agents reach its proxy listener through the gateway. Its control
# listener gives the broker CA.
shim_port=${AV_PROXY_PORT:-14390}
shim_control=${AV_CONTROL_PORT:-14391}
ca_pem=$(curl -fsS --noproxy '*' -m 5 "http://127.0.0.1:$shim_control/v1/mitm/ca.pem") \
  || { echo "lfs-vm: the Mac av-proxy does not answer on 127.0.0.1:$shim_control (av-proxy-install)" >&2; exit 69; }
docker volume inspect $volume >/dev/null 2>&1 || docker volume create $volume >/dev/null
docker network inspect $name >/dev/null 2>&1 || docker network create $name >/dev/null
# Where the workbench reaches the Mac (the bridge): OrbStack's
# host.docker.internal, the Mac's loopback.
gateway=0.250.250.254
# LayerFS Sandboxes need a real filesystem: on OrbStack's overlay root, a
# commit finds no changes. A volume holds them: an anonymous one by default
# (`docker rm -v` removes it, so a recreate starts them fresh), or the volume
# that LFS_SANDBOX_VOLUME names.
sandbox_volume=${LFS_SANDBOX_VOLUME:-}
[[ -z $sandbox_volume ]] || docker volume inspect "$sandbox_volume" >/dev/null \
  || { echo "lfs-vm: no volume $sandbox_volume (LFS_SANDBOX_VOLUME)" >&2; exit 66; }
flags=(--device /dev/fuse --device /dev/net/tun --security-opt systempaths=unconfined
  --security-opt "seccomp=$repo/tools/orbstack/seccomp.json" --network $name --restart unless-stopped
  -v "${sandbox_volume:+$sandbox_volume:}/var/lib/layerfs")

docker run -d --init --name $name --cpus 10 --memory $memory --cap-add CAP_SYS_ADMIN --cap-add CAP_NET_ADMIN --cap-add CAP_SYS_PTRACE \
  $flags -p "127.0.0.1:$ssh_port:22" -v $volume:/var/lib/layerfs-data \
  -v "$bundle":/opt/layerfs/bundle:ro -v "$repo/sdk/js":/opt/layerfs/sdk:ro \
  -v "$repo/tools/orbstack":/opt/layerfs/tools:ro $vault_mounts $memoryd_mounts \
  node:24-bookworm-slim /opt/layerfs/tools/vm-boot.sh run

# The Agent Vault broker CA: the broker intercepts TLS in each tunnel.
printf '%s\n' "$ca_pem" | docker exec -i $name sh -c 'cat > /opt/agent-vault-ca.pem && chmod 644 /opt/agent-vault-ca.pem'
# sfw for agents' package installs (it caches its firewall binary beside itself).
docker exec $name mkdir -p /opt/sfw/dist /opt/sfw/.sfw-cache
docker exec -i $name sh -c 'cat > /opt/sfw/dist/sfw.mjs' < "$sfw_package/dist/sfw.mjs"
docker exec -i $name sh -c 'cat > /opt/sfw/package.json' < "$sfw_package/package.json"

docker exec -i \
  -e GATEWAY="$gateway" -e BRIDGE_PORT="$bridge_port" -e GIT_SSH_HOSTS="$git_ssh_hosts" \
  -e SERVICE_FORWARDS="$service_forwards" -e TCP_EGRESS="$tcp_egress" -e SANDBOX_PREFIX="$sandbox_prefix" $name bash -s <<'SETUP'
set -eu
# OrbStack's docker exec starts with umask 0000.
umask 022
data=/var/lib/layerfs-data
mkdir -p "$data/home" "$data/stores" "$data/agent-home" "$data/ssh-host-keys" /etc/lfs-vm
chmod 700 "$data/ssh-host-keys"
# The sibling services, forwarded to loopback (<port>:<host>:<port>).
# PROXY_IP and PROXY_PORT come later, from lfs-proxy-apply.sh, with the agents' proxy.env.
printf 'GATEWAY=%s\nBRIDGE_PORT=%s\nGIT_SSH_HOSTS="%s"\nSERVICE_FORWARDS="%s"\nTCP_EGRESS="%s"\n' \
  "$GATEWAY" "$BRIDGE_PORT" "$GIT_SSH_HOSTS" "$SERVICE_FORWARDS" "$TCP_EGRESS" > /etc/lfs-vm/boot.env
chmod 700 "$data/home"
ln -sfn "$data/agent-home" /home/agent
# The Mac's ~/vaults/wiki/summaries is a link to the fleet-memory summaries.
mkdir -p /vaults/wiki
ln -sfn /vaults/fleet-memory/summaries /vaults/wiki/summaries
ln -sfn /vaults /home/agent/vaults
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
ast_grep_sha256=c3ab2bd43959db28621dc1551c13ea5fe5db4c1fc7b18086dade6b65042c78d0
ast_grep_tmp=$(mktemp -d)
curl -fsSL -o "$ast_grep_tmp/ast-grep.zip" \
  "https://github.com/ast-grep/ast-grep/releases/download/$ast_grep_version/app-aarch64-unknown-linux-gnu.zip"
[ "$(sha256sum "$ast_grep_tmp/ast-grep.zip" | awk '{ print $1 }')" = "$ast_grep_sha256" ] \
  || { rm -rf "$ast_grep_tmp"; echo "lfs-vm: ast-grep $ast_grep_version digest mismatch" >&2; exit 1; }
unzip -q -o "$ast_grep_tmp/ast-grep.zip" ast-grep -d "$ast_grep_tmp"
install -m 0755 "$ast_grep_tmp/ast-grep" /usr/local/bin/ast-grep
rm -rf "$ast_grep_tmp"
# Rootless Docker from Docker's Debian repository, its key checked by
# fingerprint, at versions two weeks old or more.
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
[ "$(gpg --show-keys --with-colons /etc/apt/keyrings/docker.asc 2>/dev/null | awk -F: '/^fpr/ { print $10; exit }')" \
  = 9DC858229FC7DD38854AE2D88D81803C0EBFCD88 ] || { echo "lfs-vm: Docker's apt key has an unknown fingerprint" >&2; exit 1; }
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=arm64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian bookworm stable" \
  > /etc/apt/sources.list.d/docker.list
DEBIAN_FRONTEND=noninteractive apt-get -qq update >/dev/null
docker_version=5:29.9.1-1~debian.12~bookworm
DEBIAN_FRONTEND=noninteractive apt-get -qq install -y --no-install-recommends uidmap slirp4netns \
  docker-ce=$docker_version docker-ce-cli=$docker_version docker-ce-rootless-extras=$docker_version \
  docker-compose-plugin=5.6.0-1~debian.12~bookworm >/dev/null
/opt/layerfs/tools/git-install.sh
apt-get -qq clean
rm -rf /var/lib/apt/lists/*
# System CAs (ca-certificates, installed above) plus the Agent Vault CA: proxied hosts are re-signed by it,
# passed-through ones keep their public certificates.
cat /etc/ssl/certs/ca-certificates.crt /opt/agent-vault-ca.pem > /opt/ca-bundle.pem
grep -q '^agent:' /etc/subuid || echo agent:100000:65536 >> /etc/subuid
grep -q '^agent:' /etc/subgid || echo agent:100000:65536 >> /etc/subgid
# Host keys from the volume, or keep the new ones there.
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
SSHD
usermod -p '*' agent
pkill -x sshd || true
/opt/layerfs/tools/vm-boot.sh apply
echo LFS_VM_READY
SETUP

# OrbStack runs the shared services next to the personal workbench.
[ -z "$service_forwards" ] || docker compose -f "$repo/tools/orbstack/services.compose.yml" \
  -f "$repo/tools/orbstack/services.orb.yml" up -d --quiet-pull

# The proxy for every agent shell (~/.lfs/profile.sh loads proxy.env, with the bridge session the
# Herdr plugin writes) and the one proxy address the agent firewall allows, both from one shim
# address. The cutover of an existing workbench runs the same script.
"$repo/tools/orbstack/lfs-proxy-apply.sh" $name --vault "${AGENT_VAULT_VAULT:?run lfs-vm.sh through agent-vault-run <vault>}" --shim "$gateway:$shim_port"
docker exec -i -u 501:20 $name sh -s <<'PROFILE'
umask 022
cat > /home/agent/.lfs/profile.sh <<'SH'
# mise shims give each project the tool versions its .tool-versions pins.
export PATH="$HOME/.local/share/mise/shims:$HOME/.local/bin:$PATH"
export LANG=C.UTF-8 LC_ALL=C.UTF-8
# The agent's own rootless Docker (vm-boot.sh starts it).
export DOCKER_HOST=unix:///run/user/501/docker.sock
# A missing file must not fail the profile: callers run with `set -e`.
for f in "$HOME/.lfs/proxy.env" "$HOME/.lfs/bridge.env"; do [ ! -f "$f" ] || . "$f"; done
SH
for rc in /home/agent/.bashrc /home/agent/.profile; do
  grep -qs '.lfs/profile.sh' "$rc" || echo '. "$HOME/.lfs/profile.sh"' >> "$rc"
done
PROFILE

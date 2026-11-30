#!/usr/bin/env bash
# =============================================================================
#  homecloud.sh — build your own Kubernetes "cloud" with k3s + Tailscale
#
#   Fedora PC ........ control plane   (k3s server, embedded etcd)
#   VMs on the PC .... workers         (KVM/libvirt, auto-join via cloud-init)
#   Mac .............. admin client + worker VMs (Multipass, auto-join)
#   Cloud VMs ........ workers         (paste the generated join script as user-data)
#
#  Every node joins a Tailscale mesh and Kubernetes runs over it, so a control
#  plane behind your home router can manage workers in any cloud without
#  opening ports on the router.
#
#  Runs on: Fedora / RHEL family, Debian / Ubuntu, macOS (bash 3.2+).
#  Run as your normal user; it calls sudo when it needs to.
#  Help:   ./homecloud.sh help
# =============================================================================
if [ -z "${BASH_VERSION:-}" ]; then echo "Please run with bash: bash $0 $*" >&2; exit 1; fi
set -Eeuo pipefail

HC_SCRIPT_VERSION="1.0.0"
HC_HOME="${HC_HOME:-$HOME/.homecloud}"
CLUSTER_NAME="${CLUSTER_NAME:-homecloud}"
K3S_CHANNEL="${K3S_CHANNEL:-stable}"     # stable | latest | v1.xx
K3S_VERSION="${K3S_VERSION:-}"           # pin an exact version, e.g. v1.34.2+k3s1
TS_AUTHKEY="${TS_AUTHKEY:-}"             # Tailscale auth key (reusable for workers)
UBUNTU_RELEASE="${UBUNTU_RELEASE:-noble}" # Ubuntu 24.04 LTS for worker VMs
POD_CIDR="10.42.0.0/16"
SVC_CIDR="10.43.0.0/16"
USE_TS="yes"
HC_YES="${HC_YES:-0}"

if [ -t 1 ]; then
  C_B=$'\033[1m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_R=$'\033[31m'; C_0=$'\033[0m'
else
  C_B=""; C_G=""; C_Y=""; C_R=""; C_0=""
fi

# ----------------------------------------------------------------------------
# helpers
# ----------------------------------------------------------------------------
log()  { printf '%s==>%s %s\n' "${C_G:-}" "${C_0:-}" "$*"; }
step() { printf '\n%s### %s%s\n' "${C_B:-}" "$*" "${C_0:-}"; }
warn() { printf '%sWARN:%s %s\n' "${C_Y:-}" "${C_0:-}" "$*" >&2; }
die()  { printf '%sERROR:%s %s\n' "${C_R:-}" "${C_0:-}" "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
as_root() { if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi; }
b64()  { base64 | tr -d '\n'; }

trap 'warn "command failed (exit $?) at line $LINENO: $BASH_COMMAND"' ERR

confirm() {
  local answer
  if [ "${HC_YES:-0}" = 1 ]; then return 0; fi
  [ -t 0 ] || die "refusing to continue without confirmation (pass --yes)"
  printf '%s [y/N] ' "$1"
  read -r answer
  case "$answer" in y|Y|yes|YES) return 0 ;; *) die "aborted" ;; esac
}

detect_platform() {
  local os_id os_like
  OS="$(uname -s)"
  case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) die "unsupported CPU architecture: $(uname -m)" ;;
  esac
  PKG=""
  case "$OS" in
    Darwin) PKG=brew ;;
    Linux)
      [ -r /etc/os-release ] || die "cannot read /etc/os-release"
      os_id="$(. /etc/os-release && echo "${ID:-}")"
      os_like="$(. /etc/os-release && echo "${ID_LIKE:-}")"

      case " $os_id $os_like " in
        *" fedora "*|*" rhel "*|*" centos "*) PKG=dnf ;;
        *" debian "*|*" ubuntu "*)            PKG=apt ;;
        *) die "unsupported Linux distribution '$os_id' (use Fedora/RHEL family or Debian/Ubuntu)" ;;
      esac ;;
    *) die "unsupported OS: $OS" ;;
  esac
}

pkg_install() {
  case "$PKG" in
    dnf) as_root dnf install -y "$@" ;;
    apt)
      if [ "${APT_UPDATED:-0}" = 0 ]; then as_root apt-get update -y; APT_UPDATED=1; fi
      as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" ;;
    brew) brew install "$@" ;;
  esac
}

install_base_packages() {
  step "Installing base packages"
  case "$PKG" in
    dnf) pkg_install curl jq tar gzip openssl iproute container-selinux policycoreutils-python-utils ;;
    apt) pkg_install curl jq tar gzip openssl iproute2 ca-certificates ;;
  esac
}

selinux_enforcing() { have getenforce && [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; }

primary_ip()    { ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}' || true; }
primary_iface() { ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}' || true; }

# ----------------------------------------------------------------------------
# host preparation (Linux nodes)
# ----------------------------------------------------------------------------
prepare_node() {
  step "Preparing the host for Kubernetes"
  printf '%s\n' \
    '# Managed by homecloud.sh' \
    'net.ipv4.ip_forward = 1' \
    'fs.inotify.max_user_instances = 8192' \
    'fs.inotify.max_user_watches = 524288' \
    | as_root tee /etc/sysctl.d/90-homecloud.conf >/dev/null
  as_root sysctl --system >/dev/null

  # Keep NetworkManager away from the interfaces the CNI creates
  if have systemctl && systemctl is-active --quiet NetworkManager 2>/dev/null; then
    as_root mkdir -p /etc/NetworkManager/conf.d
    printf '[keyfile]\nunmanaged-devices=interface-name:cni0;interface-name:flannel*;interface-name:veth*\n' \
      | as_root tee /etc/NetworkManager/conf.d/90-homecloud-k3s.conf >/dev/null
    as_root systemctl reload NetworkManager || true
  fi
  # nm-cloud-setup (RHEL cloud images) breaks pod routing
  if have systemctl && systemctl is-enabled --quiet nm-cloud-setup.timer 2>/dev/null; then
    as_root systemctl disable --now nm-cloud-setup.service nm-cloud-setup.timer || true
  fi
}

fw() { as_root firewall-cmd --permanent "$@" >/dev/null 2>&1 || warn "firewall-cmd $* did not apply (it may already be set)"; }

configure_firewall() {   # $1 = server | agent
  local role="$1" ports p zone zones
  ports="10250/tcp 8472/udp 51820/udp 51821/udp 80/tcp 443/tcp"
  if [ "$role" = server ]; then ports="6443/tcp 2379-2380/tcp $ports"; fi

  if have firewall-cmd && as_root firewall-cmd --state >/dev/null 2>&1; then
    step "Configuring firewalld"
    zones="$(as_root firewall-cmd --get-default-zone)"
    if as_root firewall-cmd --get-zones | tr ' ' '\n' | grep -qx libvirt; then zones="$zones libvirt"; fi
    for zone in $zones; do
      for p in $ports; do fw --zone="$zone" --add-port="$p"; done
    done
    fw --zone=trusted --add-source="$POD_CIDR"
    fw --zone=trusted --add-source="$SVC_CIDR"
    if [ "${USE_TS:-no}" = yes ]; then fw --zone=trusted --add-interface=tailscale0; fi
    as_root firewall-cmd --reload >/dev/null
  elif have ufw && as_root ufw status 2>/dev/null | grep -q 'Status: active'; then
    step "Configuring ufw"
    for p in $ports; do as_root ufw allow "${p/-/:}" >/dev/null; done
    as_root ufw allow from "$POD_CIDR" >/dev/null
    as_root ufw allow from "$SVC_CIDR" >/dev/null
    if [ "${USE_TS:-no}" = yes ]; then as_root ufw allow in on tailscale0 >/dev/null; fi
  else
    log "No active host firewall found (remember cloud security groups still apply)"
  fi
}

setup_tailscale() {   # $1 = machine name in the tailnet
  local name="$1" state
  step "Joining the Tailscale mesh"
  if ! have tailscale; then curl -fsSL https://tailscale.com/install.sh | as_root sh; fi
  as_root systemctl enable --now tailscaled >/dev/null 2>&1 || true

  state="$(as_root tailscale status --json 2>/dev/null | jq -r '.BackendState // empty' || true)"
  if [ "$state" = "Running" ]; then
    log "Already logged in to Tailscale"
  elif [ -n "${TS_AUTHKEY:-}" ]; then
    as_root tailscale up --hostname="$name" --accept-dns=false --authkey="$TS_AUTHKEY"
  elif [ -t 0 ]; then
    log "Open the login URL printed below to authorize this machine in your tailnet"
    as_root tailscale up --hostname="$name" --accept-dns=false
  else
    die "TS_AUTHKEY is required for unattended installs (create one at https://login.tailscale.com/admin/settings/keys)"
  fi

  TS_IP=""
  for _ in $(seq 1 30); do
    TS_IP="$(as_root tailscale ip -4 2>/dev/null | head -n1 || true)"
    if [ -n "$TS_IP" ]; then break; fi
    sleep 2
  done
  [ -n "$TS_IP" ] || die "Tailscale did not get an IPv4 address"
  TS_DNS="$(as_root tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//' || true)"
  log "Tailscale IP: $TS_IP ${TS_DNS:+($TS_DNS)}"
}

write_k3s_config() {   # stdin -> /etc/rancher/k3s/config.yaml (0600)
  as_root mkdir -p /etc/rancher/k3s
  as_root sh -c 'umask 077; cat > /etc/rancher/k3s/config.yaml'
}

install_k3s() {   # $1 = server | agent, rest = extra env (KEY=VALUE)
  local role="$1" tmp
  shift
  step "Installing k3s $role (${K3S_VERSION:-channel: $K3S_CHANNEL})"
  tmp="$(mktemp)"
  curl -sfL https://get.k3s.io -o "$tmp" || die "could not download the k3s installer"
  as_root env INSTALL_K3S_CHANNEL="$K3S_CHANNEL" ${K3S_VERSION:+"INSTALL_K3S_VERSION=$K3S_VERSION"} "$@" sh "$tmp" "$role"
  rm -f "$tmp"
}

# ----------------------------------------------------------------------------
# CLI tools
# ----------------------------------------------------------------------------
install_kubectl_linux() {
  local v tmp
  v="$(curl -fsSL https://dl.k8s.io/release/stable.txt)"
  tmp="$(mktemp -d)"
  curl -fsSLo "$tmp/kubectl" "https://dl.k8s.io/release/$v/bin/linux/$ARCH/kubectl"
  curl -fsSLo "$tmp/kubectl.sha256" "https://dl.k8s.io/release/$v/bin/linux/$ARCH/kubectl.sha256"
  (cd "$tmp" && echo "$(cat kubectl.sha256)  kubectl" | sha256sum --check --status) || die "kubectl checksum mismatch"
  as_root install -m 0755 "$tmp/kubectl" /usr/local/bin/kubectl
  rm -rf "$tmp"
}

install_k9s_tarball() {
  local tmp
  tmp="$(mktemp -d)"
  curl -fsSL -o "$tmp/k9s.tgz" "https://github.com/derailed/k9s/releases/latest/download/k9s_Linux_${ARCH}.tar.gz"
  tar -xzf "$tmp/k9s.tgz" -C "$tmp" k9s
  as_root install -m 0755 "$tmp/k9s" /usr/local/bin/k9s
  rm -rf "$tmp"
}

install_cli_tools_linux() {
  step "Installing CLI tools (kubectl, helm, k9s)"
  if ! have kubectl; then install_kubectl_linux; fi
  if ! have helm; then
    if [ "$PKG" = dnf ] && as_root dnf install -y helm; then :; else
      curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
    fi
  fi
  if ! have k9s; then
    if [ "$PKG" = dnf ] && as_root dnf install -y k9s >/dev/null 2>&1; then :; else install_k9s_tarball; fi
  fi
  log "kubectl, helm and k9s are installed"
}

load_brew() {
  local b
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    if [ -x "$b" ]; then eval "$("$b" shellenv)"; return 0; fi
  done
  return 1
}

# ----------------------------------------------------------------------------
# kubeconfig + cluster state
# ----------------------------------------------------------------------------
merge_kubeconfig() {   # $1 = kubeconfig to merge into ~/.kube/config
  local new="$1" cfg="$HOME/.kube/config" tmp
  mkdir -p "$HOME/.kube"; chmod 700 "$HOME/.kube"
  if [ -s "$cfg" ]; then
    cp "$cfg" "$cfg.bak.$(date +%Y%m%d%H%M%S)"
    tmp="$(mktemp)"
    KUBECONFIG="$new:$cfg" kubectl config view --flatten > "$tmp"   # first file wins → new entries replace old ones
    mv "$tmp" "$cfg"
  else
    cp "$new" "$cfg"
  fi
  chmod 600 "$cfg"
  kubectl config use-context "$CLUSTER_NAME" >/dev/null
  log "kubectl context '$CLUSTER_NAME' merged into ~/.kube/config (previous file backed up)"
}

load_cluster_state() {
  [ -s "$HC_HOME/cluster.env" ] || die "no cluster state in $HC_HOME — run 'control-plane' first (or 'fetch' on a client)"
  # shellcheck disable=SC1091
  . "$HC_HOME/cluster.env"
}

# The worker join script is built from the real functions in this file
# (declare -f), so it stays small enough for cloud user-data limits.
WORKER_FUNCS="log step warn die have as_root detect_platform pkg_install install_base_packages
selinux_enforcing primary_ip primary_iface prepare_node fw configure_firewall setup_tailscale
write_k3s_config install_k3s cmd_worker"

write_join_script() {
  local out="$HC_HOME/join-worker.sh" token
  token="$(cat "$HC_HOME/token" 2>/dev/null || true)"
  [ -n "$token" ] || die "cluster token not found in $HC_HOME/token"
  (
    umask 077
    {
      echo '#!/usr/bin/env bash'
      echo "# homecloud worker join script — cluster '$CLUSTER_NAME', generated $(date '+%Y-%m-%d %H:%M')"
      echo '# CONTAINS CLUSTER SECRETS — keep it private.'
      echo '# Use: sudo bash join-worker.sh [--name NODE]   or paste it as cloud-init user-data.'
      echo 'set -Eeuo pipefail'
      echo 'export HOME="${HOME:-/root}"'
      printf 'CLUSTER_NAME=%q\nK3S_CHANNEL=%q\nK3S_VERSION=%q\nPOD_CIDR=%q\nSVC_CIDR=%q\n' \
        "$CLUSTER_NAME" "$K3S_CHANNEL" "$K3S_VERSION" "$POD_CIDR" "$SVC_CIDR"
      printf 'HC_SERVER_URL=%q\nHC_TOKEN=%q\nHC_USE_TS=%q\n' "$HC_SERVER_URL" "$token" "$HC_USE_TS"
      if [ -n "$TS_AUTHKEY" ]; then
        # shellcheck disable=SC2016
        printf 'TS_AUTHKEY="${TS_AUTHKEY:-%s}"\n' "$TS_AUTHKEY"
      else
        # shellcheck disable=SC2016
        echo 'TS_AUTHKEY="${TS_AUTHKEY:-}"'
      fi
      echo "trap 'warn \"command failed (exit \$?) at line \$LINENO: \$BASH_COMMAND\"' ERR"
      # shellcheck disable=SC2086
      declare -f $WORKER_FUNCS
      # shellcheck disable=SC2016
      echo 'cmd_worker --server "$HC_SERVER_URL" --token "$HC_TOKEN" --tailscale "$HC_USE_TS" "$@"'
    } > "$out"
  )
  chmod 600 "$out"
}

# ----------------------------------------------------------------------------
# commands
# ----------------------------------------------------------------------------
cmd_control_plane() {
  local use_ts=yes no_sched=0 name="" extra_sans="" node_ip iface lan_ip token old_ip sans
  while [ $# -gt 0 ]; do
    case "$1" in
      --no-tailscale)      use_ts=no ;;
      --tailscale-authkey) TS_AUTHKEY="${2:?missing key}"; shift ;;
      --no-schedule)       no_sched=1 ;;
      --name)              name="${2:?missing name}"; shift ;;
      --tls-san)           extra_sans="$extra_sans ${2:?missing value}"; shift ;;
      -h|--help)           usage; return 0 ;;
      *) die "control-plane: unknown option '$1'" ;;
    esac
    shift
  done

  detect_platform
  [ "$OS" = Linux ] || die "The control plane must run on Linux (your Fedora PC). On macOS use: client, fetch, vm create"
  if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ]; then
    die "run this as your normal user (no sudo) — it asks for sudo itself, and kubeconfig must land in your home"
  fi
  as_root true   # ask for the sudo password once, up front
  mkdir -p "$HC_HOME"; chmod 700 "$HC_HOME"
  USE_TS="$use_ts"
  name="${name:-$(hostname -s)}"

  if have minikube && minikube status >/dev/null 2>&1; then
    warn "minikube is running. It can coexist with k3s, but 'minikube stop' frees CPU/RAM for the cluster."
  fi

  install_base_packages
  prepare_node

  lan_ip="$(primary_ip)"
  if [ "$use_ts" = yes ]; then
    setup_tailscale "$name"
    node_ip="$TS_IP"; iface="tailscale0"
  else
    node_ip="$lan_ip"; iface="$(primary_iface)"
    [ -n "$node_ip" ] || die "could not detect this machine's IP address"
  fi

  if [ -f /etc/rancher/k3s/config.yaml ]; then
    old_ip="$(as_root awk -F'"' '/^node-ip:/{print $2}' /etc/rancher/k3s/config.yaml)"
    if [ -n "$old_ip" ] && [ "$old_ip" != "$node_ip" ]; then
      die "node IP would change from $old_ip to $node_ip — not supported on an existing etcd cluster. Run 'uninstall' first."
    fi
  fi

  configure_firewall server

  # cluster join token: reuse if we have one
  token="$(cat "$HC_HOME/token" 2>/dev/null || true)"
  if [ -z "$token" ] && [ -f /etc/rancher/k3s/config.yaml ]; then
    token="$(as_root awk -F'"' '/^token:/{print $2}' /etc/rancher/k3s/config.yaml)"
  fi
  if [ -z "$token" ]; then token="$(openssl rand -hex 32)"; fi
  ( umask 077; printf '%s\n' "$token" > "$HC_HOME/token" )

  # shellcheck disable=SC2086
  sans="$(printf '%s\n' "$node_ip" "$lan_ip" "$name" "$(hostname -f 2>/dev/null || true)" "${TS_DNS:-}" $extra_sans | awk 'NF && !seen[$0]++')"

  step "Writing /etc/rancher/k3s/config.yaml"
  {
    echo "# Managed by homecloud.sh — re-run 'homecloud.sh control-plane' to change it"
    printf 'token: "%s"\n' "$token"
    echo 'cluster-init: true'
    printf 'node-name: "%s"\n' "$name"
    printf 'node-ip: "%s"\n' "$node_ip"
    printf 'advertise-address: "%s"\n' "$node_ip"
    if [ -n "$iface" ]; then printf 'flannel-iface: "%s"\n' "$iface"; fi
    echo 'write-kubeconfig-mode: "0600"'
    echo 'secrets-encryption: true'
    if selinux_enforcing; then echo 'selinux: true'; fi
    echo 'tls-san:'
    printf '%s\n' "$sans" | sed 's/.*/  - "&"/'
    echo 'node-label:'
    echo '  - "homecloud.io/location=home"'
    if [ "$no_sched" = 1 ]; then
      echo 'node-taint:'
      echo '  - "node-role.kubernetes.io/control-plane:NoSchedule"'
    fi
  } | write_k3s_config

  install_k3s server

  log "Waiting for node '$name' to become Ready..."
  local ready=0
  for _ in $(seq 1 60); do
    if as_root /usr/local/bin/k3s kubectl get node "$name" 2>/dev/null | grep -qw Ready; then ready=1; break; fi
    sleep 5
  done
  if [ "$ready" = 1 ]; then log "Node '$name' is Ready"; else warn "Node not Ready after 5 min — check: sudo journalctl -u k3s -f"; fi

  # state for later commands / other machines
  HC_SERVER_URL="https://${node_ip}:6443"; HC_USE_TS="$use_ts"; HC_NODE_IP="$node_ip"
  (
    umask 077
    printf 'CLUSTER_NAME=%q\nHC_SERVER_URL=%q\nHC_USE_TS=%q\nHC_NODE_IP=%q\n' \
      "$CLUSTER_NAME" "$HC_SERVER_URL" "$HC_USE_TS" "$HC_NODE_IP" > "$HC_HOME/cluster.env"
  )

  step "Writing kubeconfig"
  as_root cat /etc/rancher/k3s/k3s.yaml \
    | sed -e "s#https://127\.0\.0\.1:6443#${HC_SERVER_URL}#" \
          -e "s/\(name\|cluster\|user\|current-context\): default\$/\1: ${CLUSTER_NAME}/" \
    > "$HC_HOME/kubeconfig"
  chmod 600 "$HC_HOME/kubeconfig"
  merge_kubeconfig "$HC_HOME/kubeconfig"

  install_cli_tools_linux
  write_join_script

  step "Control plane is up"
  cat <<EOF
  API server   : $HC_SERVER_URL
  kubectl      : context '$CLUSTER_NAME' in ~/.kube/config   (try: kubectl get nodes -o wide)
  Portable kubeconfig : $HC_HOME/kubeconfig
  Worker join script  : $HC_HOME/join-worker.sh   (contains secrets — keep it private)

Next steps
  VM worker on this PC   : $0 vm create worker-1
  Cloud worker           : paste $HC_HOME/join-worker.sh as the VM's user-data,
                           or: scp it to the VM and run 'sudo bash join-worker.sh'
  From your Mac          : $0 client && $0 fetch $(id -un)@${TS_DNS:-$node_ip}
EOF
  if [ "$use_ts" = yes ] && [ -z "$TS_AUTHKEY" ]; then
    echo
    warn "The join script has no Tailscale key yet. Workers need a *reusable* auth key:"
    echo "      $0 join-script --tailscale-authkey tskey-auth-XXXX"
  elif [ "$use_ts" = yes ]; then
    echo
    log "The join script embeds your Tailscale key — make sure it is a reusable key, or workers after the first will fail."
  else
    echo
    warn "LAN-only mode: reserve a fixed DHCP lease for $node_ip on your router — if this IP changes, the cluster breaks."
  fi
}

cmd_worker() {
  local server="" token="" use_ts="yes" name="" node_ip iface=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --server)            server="${2:?missing url}"; shift ;;
      --token)             token="${2:?missing token}"; shift ;;
      --tailscale)         use_ts="${2:?missing yes|no}"; shift ;;
      --no-tailscale)      use_ts=no ;;
      --tailscale-authkey) TS_AUTHKEY="${2:?missing key}"; shift ;;
      --name|--node-name)  name="${2:?missing name}"; shift ;;
      *) die "worker: unknown option '$1'" ;;
    esac
    shift
  done
  [ -n "$server" ] && [ -n "$token" ] || die "worker needs --server https://IP:6443 and --token TOKEN"
  detect_platform
  [ "$OS" = Linux ] || die "Workers must be Linux (macOS cannot run a kubelet) — on a Mac use 'vm create'"
  name="${name:-$(hostname -s)}"
  USE_TS="$use_ts"

  install_base_packages
  prepare_node
  if [ "$use_ts" = yes ]; then
    setup_tailscale "$name"
    node_ip="$TS_IP"; iface="tailscale0"
  else
    node_ip="$(primary_ip)"; iface="$(primary_iface)"
  fi
  configure_firewall agent

  {
    echo "# Managed by homecloud.sh"
    printf 'node-name: "%s"\n' "$name"
    printf 'node-ip: "%s"\n' "$node_ip"
    if [ -n "$iface" ]; then printf 'flannel-iface: "%s"\n' "$iface"; fi
    if selinux_enforcing; then echo 'selinux: true'; fi
    echo 'node-label:'
    echo '  - "homecloud.io/role=worker"'
  } | write_k3s_config

  install_k3s agent K3S_URL="$server" K3S_TOKEN="$token"
  log "Worker '$name' is joining $server — check from the control plane: kubectl get nodes -o wide"
}

cmd_join_script() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --tailscale-authkey) TS_AUTHKEY="${2:?missing key}"; shift ;;
      *) die "join-script: unknown option '$1'" ;;
    esac
    shift
  done
  load_cluster_state
  write_join_script
  log "Wrote $HC_HOME/join-worker.sh (Tailscale key embedded: $([ -n "$TS_AUTHKEY" ] && echo yes || echo no))"
}

cmd_client() {
  detect_platform
  if [ "$OS" = Darwin ]; then
    if ! have brew && ! load_brew; then
      step "Installing Homebrew"
      /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
      load_brew || die "Homebrew installed but not found — open a new terminal and re-run"
    fi
    step "Installing CLI tools with Homebrew"
    brew install kubernetes-cli helm k9s kubectx stern jq yq
    if ! have tailscale && [ ! -d /Applications/Tailscale.app ]; then
      step "Installing Tailscale"
      brew install --cask tailscale-app || warn "Install Tailscale manually: https://tailscale.com/download/mac"
    fi
  else
    install_base_packages
    install_cli_tools_linux
    if ! have tailscale; then
      step "Installing Tailscale"
      curl -fsSL https://tailscale.com/install.sh | as_root sh
    fi
  fi
  step "Client tools ready"
  cat <<EOF
  1. Log in to Tailscale with the same account as the control plane (needed off your home LAN).
  2. Pull access from the control plane:   $0 fetch you@fedora-pc
EOF
}

cmd_fetch() {
  local src="${1:-}"
  [ -n "$src" ] || die "usage: $0 fetch USER@CONTROL_PLANE_HOST"
  have kubectl || die "kubectl not found — run '$0 client' first"
  mkdir -p "$HC_HOME"; chmod 700 "$HC_HOME"
  step "Copying cluster access from $src"
  scp "$src:.homecloud/kubeconfig" "$src:.homecloud/cluster.env" "$HC_HOME/"
  scp "$src:.homecloud/join-worker.sh" "$HC_HOME/" || warn "join script not copied — 'vm create' will not work until it is"
  chmod 600 "$HC_HOME"/* 2>/dev/null || true
  load_cluster_state
  merge_kubeconfig "$HC_HOME/kubeconfig"
  kubectl get nodes -o wide || warn "cannot reach the API server at $HC_SERVER_URL — is this machine on the same tailnet/LAN?"
}

# ---------------------------------------------------------------- VMs -------
runner_script() {   # $1 = node name
  echo '#!/bin/bash'
  if [ -n "${TS_AUTHKEY:-}" ]; then printf 'export TS_AUTHKEY=%q\n' "$TS_AUTHKEY"; fi
  printf 'bash /root/homecloud-join.sh --name %q >>/var/log/homecloud-join.log 2>&1\n' "$1"
}

build_user_data() {   # $1 name, $2 join script, $3 output file
  local name="$1" join="$2" out="$3" key="" k
  for k in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_ecdsa.pub" "$HOME/.ssh/id_rsa.pub"; do
    if [ -r "$k" ]; then key="$(cat "$k")"; break; fi
  done
  {
    echo '#cloud-config'
    echo "hostname: $name"
    echo 'manage_etc_hosts: true'
    if [ -n "$key" ]; then
      echo 'ssh_authorized_keys:'
      printf '  - "%s"\n' "$key"
    fi
    echo 'write_files:'
    echo '  - path: /root/homecloud-join.sh'
    echo "    permissions: '0700'"
    echo '    encoding: b64'
    echo "    content: $(b64 < "$join")"
    echo '  - path: /root/homecloud-run.sh'
    echo "    permissions: '0700'"
    echo '    encoding: b64'
    echo "    content: $(runner_script "$name" | b64)"
    echo 'runcmd:'
    echo '  - [ bash, /root/homecloud-run.sh ]'
  } > "$out"
}

ensure_libvirt() {
  if ! have virt-install || ! have qemu-img || ! have xorrisofs; then
    step "Installing KVM / libvirt"
    case "$PKG" in
      dnf) pkg_install qemu-kvm libvirt virt-install xorriso ;;
      apt) pkg_install qemu-kvm qemu-utils libvirt-daemon-system virtinst xorriso ;;
    esac
  fi
  if systemctl cat virtqemud.socket >/dev/null 2>&1; then
    as_root systemctl enable --now virtqemud.socket virtnetworkd.socket virtstoraged.socket >/dev/null 2>&1 || true
  else
    as_root systemctl enable --now libvirtd >/dev/null 2>&1 || true
  fi
  as_root virsh -c qemu:///system net-info default >/dev/null 2>&1 || die "libvirt 'default' network not found"
  as_root virsh -c qemu:///system net-start default >/dev/null 2>&1 || true
  as_root virsh -c qemu:///system net-autostart default >/dev/null 2>&1 || true
}

vm_create_libvirt() {   # name cpus mem disk user-data
  local name="$1" cpus="$2" mem="$3" disk="$4" ud="$5"
  local dir=/var/lib/libvirt/images/homecloud base img seed tmp osv
  ensure_libvirt
  # This PC may be the control plane: open the k3s ports on the new libvirt zone too
  if [ -s "$HC_HOME/cluster.env" ] && [ -x /usr/local/bin/k3s ]; then
    load_cluster_state; USE_TS="$HC_USE_TS"; configure_firewall server
  fi

  as_root virsh -c qemu:///system dominfo "$name" >/dev/null 2>&1 && die "a VM named '$name' already exists"
  as_root mkdir -p "$dir"
  base="$dir/ubuntu-${UBUNTU_RELEASE}-${ARCH}.img"
  if ! as_root test -s "$base"; then
    step "Downloading the Ubuntu ${UBUNTU_RELEASE} cloud image (one time)"
    as_root curl -fL --progress-bar -o "$base.part" \
      "https://cloud-images.ubuntu.com/${UBUNTU_RELEASE}/current/${UBUNTU_RELEASE}-server-cloudimg-${ARCH}.img"
    as_root mv "$base.part" "$base"
  fi

  step "Creating KVM VM '$name' (${cpus} vCPU, ${mem} MB RAM, ${disk} GB disk)"
  img="$dir/$name.qcow2"; seed="$dir/$name-seed.iso"
  as_root qemu-img create -q -f qcow2 -F qcow2 -b "$base" "$img" "${disk}G"
  tmp="$(mktemp -d)"
  cp "$ud" "$tmp/user-data"
  printf 'instance-id: %s\nlocal-hostname: %s\n' "$name" "$name" > "$tmp/meta-data"
  as_root xorrisofs -output "$seed" -volid cidata -joliet -rock "$tmp/user-data" "$tmp/meta-data" 2>/dev/null \
    || die "failed to build the cloud-init seed ISO"
  rm -rf "$tmp"

  case "$UBUNTU_RELEASE" in noble) osv=ubuntu24.04 ;; jammy) osv=ubuntu22.04 ;; *) osv=linux2022 ;; esac
  if have osinfo-query && ! osinfo-query os "short-id=$osv" 2>/dev/null | grep -q "$osv"; then osv=linux2022; fi

  as_root virt-install --connect qemu:///system \
    --name "$name" --memory "$mem" --vcpus "$cpus" \
    --import \
    --disk "path=$img,format=qcow2,bus=virtio" \
    --disk "path=$seed,device=cdrom" \
    --os-variant "$osv" \
    --network network=default,model=virtio \
    --graphics none --noautoconsole
  as_root virsh -c qemu:///system autostart "$name" >/dev/null
}

vm_create_multipass() {   # name cpus mem disk user-data
  local name="$1" cpus="$2" mem="$3" disk="$4" ud="$5" image
  if ! have multipass; then
    step "Installing Multipass"
    brew install --cask multipass
  fi
  multipass info "$name" >/dev/null 2>&1 && die "a VM named '$name' already exists"
  case "$UBUNTU_RELEASE" in noble) image=24.04 ;; jammy) image=22.04 ;; *) image="$UBUNTU_RELEASE" ;; esac
  step "Creating Multipass VM '$name' (${cpus} vCPU, ${mem} MB RAM, ${disk} GB disk)"
  multipass launch "$image" --name "$name" --cpus "$cpus" --memory "${mem}M" --disk "${disk}G" \
    --cloud-init "$ud" --timeout 900
}

vm_create() {
  local name="" cpus=2 mem=4096 disk=20 join="$HC_HOME/join-worker.sh" ud
  while [ $# -gt 0 ]; do
    case "$1" in
      --cpus)        cpus="${2:?}"; shift ;;
      --memory)      mem="${2:?}"; shift ;;
      --disk)        disk="${2:?}"; shift ;;
      --join-script) join="${2:?}"; shift ;;
      -*) die "vm create: unknown option '$1'" ;;
      *)  name="$1" ;;
    esac
    shift
  done
  [ -n "$name" ] || die "usage: $0 vm create NAME [--cpus N] [--memory MB] [--disk GB]"
  printf '%s' "$name" | grep -Eq '^[a-z0-9]([a-z0-9-]*[a-z0-9])?$' || die "VM name must be lowercase letters, digits and dashes"
  [ -s "$join" ] || die "join script not found at $join — run 'control-plane' (or 'fetch' on a client) first"
  detect_platform

  if grep -q '^HC_USE_TS=yes$' "$join"; then
    if ! grep -q 'TS_AUTHKEY:-tskey' "$join" && [ -z "$TS_AUTHKEY" ]; then
      die "this cluster uses Tailscale, so the VM needs a reusable auth key: export TS_AUTHKEY=tskey-auth-... and retry"
    fi
  elif [ "$OS" = Darwin ]; then
    die "this cluster is LAN-only (no Tailscale); VMs on a Mac can't reach the pod network. Rebuild the control plane with Tailscale."
  fi

  ud="$(mktemp)"
  build_user_data "$name" "$join" "$ud"
  if [ "$OS" = Darwin ]; then vm_create_multipass "$name" "$cpus" "$mem" "$disk" "$ud"
  else vm_create_libvirt "$name" "$cpus" "$mem" "$disk" "$ud"; fi
  rm -f "$ud"

  step "VM '$name' created"
  cat <<EOF
  It joins the cluster by itself in ~2–4 minutes.
  Watch:        kubectl get nodes -w
  Join log:     ssh ubuntu@<vm-ip> sudo tail -f /var/log/homecloud-join.log
  VM IP:        $( [ "$OS" = Darwin ] && echo "multipass info $name" || echo "sudo virsh domifaddr $name" )
EOF
}

vm_list() {
  detect_platform
  if [ "$OS" = Darwin ]; then multipass list; else as_root virsh -c qemu:///system list --all; fi
}

vm_delete() {
  local name=""
  while [ $# -gt 0 ]; do
    case "$1" in --yes|-y) HC_YES=1 ;; *) name="$1" ;; esac
    shift
  done
  [ -n "$name" ] || die "usage: $0 vm delete NAME [--yes]"
  detect_platform
  confirm "Delete VM '$name' and its disk, and remove it from the cluster?"
  if have kubectl && kubectl get node "$name" >/dev/null 2>&1; then
    kubectl drain "$name" --ignore-daemonsets --delete-emptydir-data --force --timeout=90s || warn "drain incomplete"
    kubectl delete node "$name" || true
  fi
  if [ "$OS" = Darwin ]; then
    multipass delete --purge "$name"
  else
    as_root virsh -c qemu:///system destroy "$name" >/dev/null 2>&1 || true
    as_root virsh -c qemu:///system undefine "$name" --nvram >/dev/null 2>&1 \
      || as_root virsh -c qemu:///system undefine "$name" >/dev/null
    as_root rm -f "/var/lib/libvirt/images/homecloud/$name.qcow2" "/var/lib/libvirt/images/homecloud/$name-seed.iso"
  fi
  log "VM '$name' deleted (remove it from the Tailscale admin console too, if it joined the tailnet)"
}

cmd_vm() {
  local sub="${1:-}"
  if [ $# -gt 0 ]; then shift; fi
  case "$sub" in
    create)    vm_create ${1+"$@"} ;;
    list|ls)   vm_list ;;
    delete|rm) vm_delete ${1+"$@"} ;;
    *) die "usage: $0 vm create NAME | vm list | vm delete NAME" ;;
  esac
}

cmd_status() {
  have kubectl || die "kubectl not found — run '$0 client' first"
  log "Context: $(kubectl config current-context)"
  kubectl get nodes -o wide
  echo
  kubectl get pods -A
}

cmd_uninstall() {
  while [ $# -gt 0 ]; do case "$1" in --yes|-y) HC_YES=1 ;; *) die "uninstall: unknown option '$1'" ;; esac; shift; done
  detect_platform
  [ "$OS" = Linux ] || die "nothing to uninstall on macOS (use 'vm delete' for VMs)"
  if [ -x /usr/local/bin/k3s-uninstall.sh ]; then
    confirm "Remove the k3s CONTROL PLANE from this machine? All cluster data (etcd) is deleted."
    as_root /usr/local/bin/k3s-uninstall.sh
  elif [ -x /usr/local/bin/k3s-agent-uninstall.sh ]; then
    confirm "Remove the k3s worker from this machine?"
    as_root /usr/local/bin/k3s-agent-uninstall.sh
  else
    log "k3s is not installed here"
  fi
  as_root rm -f /etc/sysctl.d/90-homecloud.conf /etc/NetworkManager/conf.d/90-homecloud-k3s.conf
  log "Done. Kept: $HC_HOME, Tailscale, CLI tools, firewall rules."
}

usage() {
  cat <<EOF
homecloud.sh $HC_SCRIPT_VERSION — your own Kubernetes cloud (k3s + Tailscale)

USAGE
  $0 <command> [options]

COMMANDS
  control-plane         (Fedora/Linux) install the k3s control plane on this machine
      --no-tailscale            LAN-only cluster (no Mac or cloud workers later)
      --tailscale-authkey KEY   log in to Tailscale unattended (default: browser login)
      --no-schedule             keep app workloads off the control plane
      --name NAME               node name (default: short hostname)
      --tls-san NAME_OR_IP      extra name/IP on the API certificate (repeatable)

  worker                (Linux) join this machine as a worker
      --server URL --token TOKEN [--no-tailscale] [--tailscale-authkey KEY] [--name NAME]
      (easier: run the generated ~/.homecloud/join-worker.sh instead)

  join-script           regenerate ~/.homecloud/join-worker.sh   [--tailscale-authkey KEY]

  vm create NAME        create a worker VM that joins by itself
                        (KVM/libvirt on Linux, Multipass on macOS)
      --cpus N (2)   --memory MB (4096)   --disk GB (20)   --join-script PATH
  vm list
  vm delete NAME [--yes]

  client                (macOS/Linux) install kubectl, helm, k9s, kubectx, stern, Tailscale
  fetch USER@HOST       copy kubeconfig + join script from the control plane
  status                show nodes and pods
  uninstall [--yes]     remove k3s from this machine

ENVIRONMENT
  TS_AUTHKEY      Tailscale auth key (use a reusable one for workers)
  K3S_CHANNEL     k3s release channel (default: stable)
  K3S_VERSION     pin an exact k3s version (e.g. v1.34.2+k3s1)
  CLUSTER_NAME    kubectl context name (default: homecloud)
  UBUNTU_RELEASE  worker VM image (default: noble = 24.04)
  HC_HOME         state folder (default: ~/.homecloud)

TYPICAL FLOW
  fedora$ ./homecloud.sh control-plane
  fedora$ ./homecloud.sh join-script --tailscale-authkey tskey-auth-...   # reusable key
  fedora$ ./homecloud.sh vm create worker-1
  mac$    ./homecloud.sh client
  mac$    ./homecloud.sh fetch you@fedora-pc
  mac$    ./homecloud.sh vm create mac-worker-1
  cloud:  paste ~/.homecloud/join-worker.sh as the new VM's user-data
EOF
}

main() {
  local cmd="${1:-help}"
  if [ $# -gt 0 ]; then shift; fi
  case "$cmd" in
    control-plane|server) cmd_control_plane ${1+"$@"} ;;
    worker|agent)         cmd_worker ${1+"$@"} ;;
    join-script)          cmd_join_script ${1+"$@"} ;;
    vm)                   cmd_vm ${1+"$@"} ;;
    client)               cmd_client ;;
    fetch)                cmd_fetch ${1+"$@"} ;;
    status)               cmd_status ;;
    uninstall)            cmd_uninstall ${1+"$@"} ;;
    version|--version)    echo "$HC_SCRIPT_VERSION" ;;
    help|-h|--help)       usage ;;
    *) usage; die "unknown command: $cmd" ;;
  esac
}

main ${1+"$@"}

#!/usr/bin/env bash
set -euo pipefail

# Installs ROS Noetic on Ubuntu 20.04 (Focal) using the official ROS apt repository.
# Reference: https://wiki.ros.org/noetic/Installation/Ubuntu
#
# Usage:
#   ./scripts/install_ros_noetic_ubuntu.sh            # installs desktop-full
#   ./scripts/install_ros_noetic_ubuntu.sh --ros-base # installs ros-base
#   ./scripts/install_ros_noetic_ubuntu.sh --variant desktop-full|ros-base|desktop
#   ./scripts/install_ros_noetic_ubuntu.sh --no-bashrc
#
# Notes:
# - Requires sudo.
# - Designed to be re-runnable (idempotent-ish).

log() { printf '\n[%s] %s\n' "$(date +'%F %T')" "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

# Paths used for ROS apt configuration.
ROS_KEYRING_PATH="/usr/share/keyrings/ros-archive-keyring.gpg"
ROS_LIST_PATH="/etc/apt/sources.list.d/ros-latest.list"

disable_conflicting_ros_sources() {
  # If the ROS apt repo is configured in multiple *.list files with different
  # Signed-By keyrings, apt refuses to read sources.
  # We keep ROS_LIST_PATH and disable any other list files referencing the same repo.
  local repo_pattern='packages\.ros\.org/ros/ubuntu'
  local timestamp
  timestamp="$(date +'%Y%m%d%H%M%S')"

  shopt -s nullglob
  local list_files=(/etc/apt/sources.list.d/*.list)
  shopt -u nullglob

  local f
  for f in "${list_files[@]}"; do
    [[ -f "$f" ]] || continue
    [[ "$f" == "$ROS_LIST_PATH" ]] && continue

    if grep -Eq "$repo_pattern" "$f"; then
      local disabled_path
      disabled_path="${f}.disabled.${timestamp}"
      log "Disabling conflicting ROS apt source: $f -> $disabled_path"
      sudo mv "$f" "$disabled_path"
    fi
  done
}

apt_update() {
  local output
  if output=$(sudo apt-get update -y 2>&1); then
    printf '%s\n' "$output"
    return 0
  fi

  printf '%s\n' "$output" >&2

  # Some environments (e.g., corporate TLS interception proxies, captive portals,
  # broken DNS) cause HTTPS certificate/name verification failures against
  # packages.ros.org. As a pragmatic fallback, switch the ROS apt source to HTTP.
  # Repository integrity is still verified by apt via signed Release files.
  if grep -qiE 'certificate verification failed|could not handshake|certificate is not trusted|name in the certificate does not match' <<<"$output"; then
    if [[ -f "$ROS_LIST_PATH" ]] && grep -Fq 'https://packages.ros.org/ros/ubuntu' "$ROS_LIST_PATH"; then
      log "Detected TLS/certificate issues fetching packages.ros.org; falling back to HTTP for ROS apt source"
      sudo sed -i 's|https://packages.ros.org/ros/ubuntu|http://packages.ros.org/ros/ubuntu|g' "$ROS_LIST_PATH"
      apt_clean_lists
      output=$(sudo apt-get update -y 2>&1) || { printf '%s\n' "$output" >&2; return 1; }
      printf '%s\n' "$output"
      return 0
    fi
  fi

  return 1
}

apt_clean_lists() {
  # Clearing lists forces a fresh index download.
  sudo rm -rf /var/lib/apt/lists/*
  sudo apt-get clean
}

apt_install_retry_once() {
  # Usage: apt_install_retry_once pkg1 pkg2 ...
  # Retries once after cleaning apt lists. This helps with transient 404s when
  # package indices are stale vs the current ROS apt repo contents.
  if sudo apt-get install -y "$@"; then
    return 0
  fi

  log "apt-get install failed; cleaning apt lists and retrying once"
  apt_clean_lists
  apt_update
  sudo apt-get install -y "$@"
}

ROS_VARIANT="desktop-full"   # desktop-full | desktop | ros-base
WRITE_BASHRC=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --variant)
      [[ $# -ge 2 ]] || die "--variant requires an argument"
      ROS_VARIANT="$2"
      shift 2
      ;;
    --desktop-full)
      ROS_VARIANT="desktop-full"
      shift
      ;;
    --desktop)
      ROS_VARIANT="desktop"
      shift
      ;;
    --ros-base)
      ROS_VARIANT="ros-base"
      shift
      ;;
    --no-bashrc)
      WRITE_BASHRC=0
      shift
      ;;
    -h|--help)
      sed -n '1,120p' "$0" | sed -n 's/^# \{0,1\}//p'
      exit 0
      ;;
    *)
      die "Unknown argument: $1 (use --help)"
      ;;
  esac
done

case "$ROS_VARIANT" in
  desktop-full|desktop|ros-base) ;;
  *) die "Invalid variant '$ROS_VARIANT' (expected: desktop-full, desktop, ros-base)" ;;
esac

if [[ "$(id -u)" -eq 0 ]]; then
  die "Do not run as root. Run as a normal user with sudo access."
fi

if ! command -v sudo >/dev/null 2>&1; then
  die "sudo is required but not found."
fi

# Validate OS: Ubuntu 20.04 (Focal) is the supported target for ROS Noetic.
if [[ -r /etc/os-release ]]; then
  # shellcheck disable=SC1091
  source /etc/os-release
else
  die "/etc/os-release not found; cannot detect Ubuntu version."
fi

if [[ "${ID:-}" != "ubuntu" ]]; then
  die "This script targets Ubuntu. Detected ID='${ID:-unknown}'."
fi

UBUNTU_CODENAME="${VERSION_CODENAME:-}"
if [[ -z "$UBUNTU_CODENAME" ]]; then
  require_cmd lsb_release
  UBUNTU_CODENAME="$(lsb_release -sc)"
fi

if [[ "$UBUNTU_CODENAME" != "focal" ]]; then
  die "ROS Noetic apt instructions assume Ubuntu 20.04 (focal). Detected '$UBUNTU_CODENAME'."
fi

# Repair common apt source conflicts before running any apt commands.
disable_conflicting_ros_sources

log "Updating apt and installing prerequisites"
apt_update
sudo apt-get install -y --no-install-recommends \
  ca-certificates \
  curl \
  gnupg \
  lsb-release \
  locales

log "Ensuring locale is set (en_US.UTF-8)"
if ! locale -a 2>/dev/null | grep -q '^en_US\.utf8$'; then
  sudo locale-gen en_US en_US.UTF-8
fi
sudo update-locale LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8
export LANG=en_US.UTF-8

log "Adding ROS apt repository and keyring"
require_cmd curl
require_cmd gpg


# Install keyring (modern replacement for apt-key)
if [[ ! -s "$ROS_KEYRING_PATH" ]]; then
  curl -fsSL https://raw.githubusercontent.com/ros/rosdistro/master/ros.asc | \
    sudo gpg --dearmor -o "$ROS_KEYRING_PATH"
fi

# Add/update source list line
ROS_APT_LINE="deb [signed-by=${ROS_KEYRING_PATH}] http://packages.ros.org/ros/ubuntu ${UBUNTU_CODENAME} main"
if [[ -f "$ROS_LIST_PATH" ]]; then
  if ! grep -Fqx "$ROS_APT_LINE" "$ROS_LIST_PATH"; then
    log "Updating existing $ROS_LIST_PATH"
    echo "$ROS_APT_LINE" | sudo tee "$ROS_LIST_PATH" >/dev/null
  fi
else
  echo "$ROS_APT_LINE" | sudo tee "$ROS_LIST_PATH" >/dev/null
fi

log "Installing ROS Noetic ($ROS_VARIANT)"
apt_update
apt_install_retry_once \
  "ros-noetic-${ROS_VARIANT}" \
  python3-rosdep \
  python3-rosinstall \
  python3-rosinstall-generator \
  python3-wstool \
  build-essential

log "Initializing rosdep (safe to re-run)"
if [[ ! -f /etc/ros/rosdep/sources.list.d/20-default.list ]]; then
  sudo rosdep init
fi
rosdep update

if [[ "$WRITE_BASHRC" -eq 1 ]]; then
  SETUP_LINE="source /opt/ros/noetic/setup.bash"
  if [[ -f "$HOME/.bashrc" ]]; then
    if ! grep -Fqx "$SETUP_LINE" "$HOME/.bashrc"; then
      log "Adding ROS environment sourcing to ~/.bashrc"
      printf '\n# ROS Noetic\n%s\n' "$SETUP_LINE" >> "$HOME/.bashrc"
    else
      log "${HOME}/.bashrc already sources ROS Noetic"
    fi
  else
    log "Creating ~/.bashrc and adding ROS environment sourcing"
    printf '# ~/.bashrc\n\n# ROS Noetic\n%s\n' "$SETUP_LINE" > "$HOME/.bashrc"
  fi
else
  log "Skipping ~/.bashrc modification (--no-bashrc)"
fi

log "Done"
log "Open a new shell, or run: source /opt/ros/noetic/setup.bash"
log "Sanity check: rosversion -d"
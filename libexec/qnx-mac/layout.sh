# Where this qnx-mac's own files are: a checkout of the repository, or an installation such as
# Homebrew's, which keeps bin/, libexec/qnx-mac/ and share/qnx-mac/ side by side as a checkout does but
# moves container/ and the skill, and comes with the MCP server built. Sourced by config.sh and, before
# config.sh, by bin/qnx-mac (qnx-mac skill runs without HOME). Reads nothing from the environment.
#
# An installation has libexec/qnx-mac/install.conf, written by its package (the Homebrew formula),
# one KEY=value per line:
#   QNX_MAC_INSTALL=homebrew       what installed it
#   QNX_MAC_STABLE_ROOT=<dir>      a path to this installation that outlives upgrades (Homebrew's
#                                  opt prefix), for the paths qnx-mac writes into a user's files
#   QNX_MAC_VERSION=<version>      the package's version, such as 0.1.0 or HEAD-3fa21c9
# A checkout has none, and is its own stable root.
# shellcheck shell=bash disable=SC2034  # used by the scripts that source this file

# The directory this file is in, libexec/qnx-mac, and the root above it, by the path it was sourced
# with: the drivers and bin/qnx-mac source it by their real paths.
qnx_mac_layout_libexec="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Unset first: a variable of the same name in the environment would otherwise stay exported, with this
# value, to every program qnx-mac starts (and qnx-mac mcp install copies QNX_MAC_* into clients).
unset QNX_MAC_ROOT QNX_MAC_INSTALL QNX_MAC_STABLE_ROOT QNX_MAC_PACKAGE_VERSION QNX_MAC_CONTAINER_DIR QNX_MAC_SKILL_DIR
QNX_MAC_ROOT="${qnx_mac_layout_libexec%/libexec/qnx-mac}"
QNX_MAC_INSTALL=checkout
QNX_MAC_STABLE_ROOT="$QNX_MAC_ROOT"
QNX_MAC_PACKAGE_VERSION=""
if [[ -f "$qnx_mac_layout_libexec/install.conf" ]]; then
  qnx_mac_layout_install=installed qnx_mac_layout_stable=""
  while IFS= read -r qnx_mac_layout_line || [[ -n "$qnx_mac_layout_line" ]]; do
    case "$qnx_mac_layout_line" in
      QNX_MAC_INSTALL=?*) qnx_mac_layout_install="${qnx_mac_layout_line#*=}" ;;
      QNX_MAC_STABLE_ROOT=/*) qnx_mac_layout_stable="${qnx_mac_layout_line#*=}" ;;
      QNX_MAC_VERSION=?*) QNX_MAC_PACKAGE_VERSION="${qnx_mac_layout_line#*=}" ;;
    esac
  done < "$qnx_mac_layout_libexec/install.conf"
  QNX_MAC_INSTALL="$qnx_mac_layout_install"
  # The stable root is used only where it holds a qnx-mac: a package that names a path its install
  # didn't make (an unlinked keg) gets this installation's own paths, which work until it is removed.
  qnx_mac_layout_stable="${qnx_mac_layout_stable%/}"
  [[ -z "$qnx_mac_layout_stable" || ! -x "$qnx_mac_layout_stable/bin/qnx-mac" ]] ||
    QNX_MAC_STABLE_ROOT="$qnx_mac_layout_stable"
  unset qnx_mac_layout_install qnx_mac_layout_stable qnx_mac_layout_line
fi

# The tools image's build context, mounted at /opt/qnx-mac in every container: container/ in a
# checkout, libexec/qnx-mac/container in an installation (Homebrew has no top-level folder for it).
if [[ -d "$QNX_MAC_ROOT/container" ]]; then
  QNX_MAC_CONTAINER_DIR="$QNX_MAC_ROOT/container"
else
  QNX_MAC_CONTAINER_DIR="$qnx_mac_layout_libexec/container"
fi

# The Agent Skill's folder: skills/qnx-mac in a checkout, share/qnx-mac/skills/qnx-mac installed.
if [[ -d "$QNX_MAC_ROOT/skills/qnx-mac" ]]; then
  QNX_MAC_SKILL_DIR="$QNX_MAC_ROOT/skills/qnx-mac"
else
  QNX_MAC_SKILL_DIR="$QNX_MAC_ROOT/share/qnx-mac/skills/qnx-mac"
fi
unset qnx_mac_layout_libexec

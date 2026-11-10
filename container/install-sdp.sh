#!/bin/bash
# Runs in the tools container, started by `qnx-mac setup`. Installs QNX SDP 8.0 with the command-line
# Software Center, or adds packages to an installed SDP.
#   stdin: the myQNX email and password, one per line
#   QNX_MODE: full (sync and activate the license, install the SDP baseline, then QNX_PACKAGES)
#             or packages (install QNX_PACKAGES only)
#   /opt/installer.run: the Linux Software Center installer, needed only if it isn't unpacked yet
#
# The Software Center installer is a Makeself archive, so `--tar xf` unpacks it without its GUI; the
# technique comes from DesignMaster-Solutions/qnx8-resmgr-codelab (Apache-2.0).
set -euo pipefail
umask 077

IFS= read -r QNX_USER
IFS= read -r QNX_PASS
[[ -n "$QNX_USER" && -n "$QNX_PASS" ]] || { echo "error: no myQNX login given" >&2; exit 1; }

dest="$HOME/qnx800"
# The login goes through an options file in memory because QNX documents that -myqnx.password on the
# command line is written to the Software Center log in cleartext.
options=/dev/shm/qsc-login.options
trap 'rm -f "$options"' EXIT

# Keep the password, the email and license keys out of the output and the log. The Software Center
# names its repository caches after the email, with "@" and "." changed to "_".
QNX_USER_CACHE_NAME="${QNX_USER//[@.]/_}"
mask() {
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line//"$QNX_PASS"/<password>}"
    line="${line//"$QNX_USER"/<email>}"
    line="${line//"$QNX_USER_CACHE_NAME"/<email>}"
    printf '%s\n' "$line"
  done | perl -pe 'BEGIN { $| = 1 } s/(?<![[:alnum:]])[[:alnum:]]{4}(?:-[[:alnum:]]{4}){4}(?![[:alnum:]])/<license key>/g'
}

find_clt() {
  find "$HOME/qnx" -maxdepth 3 -name qnxsoftwarecenter_clt -type f 2>/dev/null | head -1
}

clt="$(find_clt)"
if [[ -z "$clt" ]]; then
  [[ -f /opt/installer.run ]] || { echo "error: the Software Center installer is needed" >&2; exit 1; }
  echo "== Unpacking the Software Center"
  mkdir -p "$HOME/qnx"
  sh /opt/installer.run --tar xf -C "$HOME/qnx"
  clt="$(find_clt)"
  [[ -n "$clt" ]] || { echo "error: qnxsoftwarecenter_clt not found after unpacking" >&2; exit 1; }
fi

printf '%s\n' -myqnx.user "$QNX_USER" -myqnx.password "$QNX_PASS" > "$options"

if [[ "${QNX_MODE:-full}" == full ]]; then
  echo "== Syncing and activating the license deployed to your myQNX account"
  "$clt" "@$options" -syncLicenseKeys -activateAll -listLicenseKeys 2>&1 | mask

  echo "== Installing the SDP 8.0 baseline (this takes a while under x86 emulation)"
  "$clt" "@$options" -cleanInstall -mirrorBaseline qnx800 \
    -installBaseline com.qnx.qnx800 -destination "$dest" 2>&1 | mask
fi

if [[ -n "${QNX_PACKAGES:-}" ]]; then
  echo "== Installing packages: $QNX_PACKAGES"
  "$clt" "@$options" -destination "$dest" -installPackage "$QNX_PACKAGES" 2>&1 | mask
fi

echo "== Checking the installed SDP"
# shellcheck disable=SC1091
source "$dest/qnxsdp-env.sh" >/dev/null
command -v qcc
command -v mkqnximage
echo "QNX $(cat "$QNX_TARGET/etc/qversion")"
echo "install: done"

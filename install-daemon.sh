#!/bin/zsh
# install-daemon.sh — optional: install penbridge to /usr/local/bin and load it as a
# per-user LaunchAgent (only needed for Path B: suppress-pen kext + user-space bridge).
#
# After running this once:
#   1. System Settings > Privacy & Security > Accessibility        -> add /usr/local/bin/penbridge
#   2. System Settings > Privacy & Security > Input Monitoring     -> add /usr/local/bin/penbridge
#   3. launchctl kickstart -k gui/$(id -u)/com.penbridge.daemon
#   4. tail -f /tmp/penbridge.log
set -e
DIR=${0:A:h}
PLIST_DST=$HOME/Library/LaunchAgents/com.penbridge.daemon.plist

echo "==> Installing /usr/local/bin/penbridge (from tools/penbridge)"
sudo mkdir -p /usr/local/bin
sudo cp "$DIR/tools/penbridge" /usr/local/bin/penbridge
sudo chmod 755 /usr/local/bin/penbridge

echo "==> Installing LaunchAgent $PLIST_DST"
mkdir -p "$HOME/Library/LaunchAgents"
cp "$DIR/com.penbridge.daemon.plist" "$PLIST_DST"

if launchctl print gui/$(id -u)/com.penbridge.daemon >/dev/null 2>&1; then
  launchctl bootout gui/$(id -u)/com.penbridge.daemon || true
fi
launchctl bootstrap gui/$(id -u) "$PLIST_DST"
launchctl enable gui/$(id -u)/com.penbridge.daemon

echo
echo "Installed. Now grant BOTH permissions to /usr/local/bin/penbridge in"
echo "System Settings > Privacy & Security:"
echo "  - Accessibility"
echo "  - Input Monitoring"
echo "Then restart the agent:  launchctl kickstart -k gui/$(id -u)/com.penbridge.daemon"
echo "Logs: /tmp/penbridge.log and /tmp/penbridge.err"
echo "Uninstall: launchctl bootout gui/$(id -u)/com.penbridge.daemon; rm $PLIST_DST /usr/local/bin/penbridge"

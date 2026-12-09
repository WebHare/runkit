#!/bin/bash

# short: Install system config, necessary packages according to WebHare's preferences

set -eo pipefail

HAREBOOT=""
while true; do
  if [ "$1" == "--hareboot" ]; then
    HAREBOOT="1"
    shift
  elif [[ "$1" =~ ^- ]]; then
    echo "Invalid switch '$1'"
    exit 1
  else
    break
  fi
done

if [ -n "$1" ]; then
  echo "Syntax: runkit install-system [--hareboot]"
  exit 1
fi

if [ -n "$HAREBOOT" ]; then
  # Hareboot images ship the units in /usr/lib so they don't conflict with units in /etc (eg. installed by an earlier
  # install-system without --hareboot). This runs while the image is built, so systemctl may not be usable
  UNITDIR=/usr/lib/systemd/system
  UNITPREFIX=hareboot-
else
  if ! hash systemctl 2>/dev/null ; then
    echo "No systemctl - cannot install system-setup"
    exit 1
  fi
  UNITDIR=/etc/systemd/system
  UNITPREFIX=
fi

# TODO using a temp file is nicer
cat > "$UNITDIR/${UNITPREFIX}runkit-system-setup.service" << HERE
[Unit]
Description=Automatically fix system configuration for WebHare

[Service]
Type=oneshot

# prefixing with /bin/bash prevents SELinux from complaining about running code from eg. /root/projects/
ExecStart=/bin/bash "$WHRUNKIT_ROOT"/bin/runkit system-setup

[Install]
WantedBy=multi-user.target
HERE

######### Runkit daily maintenance
cat > "$UNITDIR/${UNITPREFIX}runkit-daily-maintenance.service" << HERE
[Unit]
Description=runkit daily maintenance
Wants=${UNITPREFIX}runkit-daily-maintenance.timer

[Service]
Type=oneshot

# prefixing with /bin/bash prevents SELinux from complaining about running code from eg. /root/projects/
ExecStart=/bin/bash "$WHRUNKIT_ROOT"/bin/runkit __daily-maintenance
HERE

cat > "$UNITDIR/${UNITPREFIX}runkit-daily-maintenance.timer" << HERE
[Unit]
Description=runkit daily maintenance
# No Requires= on the service here: that starts the service whenever the timer starts, ie. at every boot. The image
# cleanup then races the containers that are still starting and removes the images they need.

[Timer]
Unit=${UNITPREFIX}runkit-daily-maintenance.service
OnCalendar=*-*-* 03:00:00
# Prevents the job from triggering immediately if the server was shut down when it was supposed to run (e.g., at 3:00 AM)
Persistent=false

[Install]
WantedBy=multi-user.target
HERE

######### Runkit state reporting
cat > "$UNITDIR/${UNITPREFIX}runkit-state-reporting.service" << HERE
[Unit]
Description=runkit state reporting
Wants=${UNITPREFIX}runkit-state-reporting.timer

[Service]
Type=oneshot

# prefixing with /bin/bash prevents SELinux from complaining about running code from eg. /root/projects/
ExecStart=/bin/bash "$WHRUNKIT_ROOT"/bin/runkit __state-report

[Install]
WantedBy=multi-user.target
HERE

cat > "$UNITDIR/${UNITPREFIX}runkit-state-reporting.timer" << HERE
[Unit]
Description=runkit state reporting
Requires=${UNITPREFIX}runkit-state-reporting.service

[Timer]
Unit=${UNITPREFIX}runkit-state-reporting.service
OnCalendar=*-*-* *:0/5:30
RandomizedDelaySec=30
FixedRandomDelay=true

[Install]
WantedBy=multi-user.target
HERE


######### Load reporting
cat > "$UNITDIR/${UNITPREFIX}runkit-load-report.service" << HERE
[Unit]
Description=runkit load reporter
Wants=${UNITPREFIX}runkit-load-report.timer

[Service]
Type=oneshot

# prefixing with /bin/bash prevents SELinux from complaining about running code from eg. /root/projects/
ExecStart=/bin/bash "$WHRUNKIT_ROOT"/bin/runkit __load-report

[Install]
WantedBy=multi-user.target
HERE

cat > "$UNITDIR/${UNITPREFIX}runkit-load-report.timer" << HERE
[Unit]
Description=runkit load report
Requires=${UNITPREFIX}runkit-load-report.service

[Timer]
Unit=${UNITPREFIX}runkit-load-report.service
OnCalendar=*-*-* *:*:00

[Install]
WantedBy=multi-user.target
HERE

UNITS_TO_ENABLE=(runkit-system-setup.service runkit-daily-maintenance.timer runkit-state-reporting.timer runkit-load-report.timer)

if [ -n "$HAREBOOT" ]; then
  # All units have WantedBy=multi-user.target. Set up the symlinks 'systemctl enable' would create
  mkdir -p "$UNITDIR/multi-user.target.wants"
  for UNIT in "${UNITS_TO_ENABLE[@]}"; do
    ln -sfn "../${UNITPREFIX}$UNIT" "$UNITDIR/multi-user.target.wants/${UNITPREFIX}$UNIT"
  done
else
  systemctl daemon-reload
  for UNIT in "${UNITS_TO_ENABLE[@]}"; do
    systemctl enable --now "$UNIT"
  done
fi

echo "System-setup initialized!"

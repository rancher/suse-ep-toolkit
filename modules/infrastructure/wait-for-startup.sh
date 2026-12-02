#!/bin/sh
echo 'Waiting for startup script to complete...'
if ! timeout 30m sh -c '
  until [ -s /var/run/startup_script_failed ] || [ -f /var/run/startup_script_done ]; do
    sleep 3
  done
'; then
  echo 'Timed out waiting for startup. Check /var/log/cloud-init-output.log on the node.' >&2
  exit 1
fi

if [ -s /var/run/startup_script_failed ]; then
  cat /var/run/startup_script_failed >&2
  exit 1
fi
echo 'Startup script completed!'

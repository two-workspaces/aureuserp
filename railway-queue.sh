#!/bin/bash
# The queue worker. A resident worker holds about 100 MB; on a small service
# (AUREUS_QUEUE_LOOP=1, set by the entrypoint from the memory limit) it runs the waiting
# jobs every 15 seconds and exits in between, leaving that memory to the web workers.
cd /var/www/aureuserp || exit 1
if [ "${AUREUS_QUEUE_LOOP:-0}" != 1 ]; then
  exec /usr/bin/php artisan queue:work --tries=3 --sleep=3 --max-time=3600
fi
trap 'exit 0' TERM INT
while :; do
  /usr/bin/php artisan queue:work --stop-when-empty --tries=3 --max-time=300 --quiet
  sleep 15 & wait $!
done

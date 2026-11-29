#!/bin/bash
# Laravel's scheduler, once a minute. Upstream runs `schedule:work`, a resident process of
# about 100 MB that itself starts `schedule:run` every minute; calling `schedule:run` from a
# shell loop does the same work without the resident process. The per-minute "DONE" lines
# are dropped so the deploy logs keep only what failed.
cd /var/www/aureuserp || exit 1
trap 'exit 0' TERM INT
while :; do
  sleep $(( 60 - 10#$(date +%S) )) & wait $!
  /usr/bin/php artisan schedule:run --no-interaction 2>&1 \
    | grep --line-buffered -v -E 'RUNNING|DONE|No scheduled commands|^[[:space:]]*$'
done

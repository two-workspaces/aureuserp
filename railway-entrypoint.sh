#!/bin/bash
# Maps Railway onto AureusERP's production image, run in its external-database mode against
# the template's MySQL service. Upstream's entrypoint (called at the end) writes the APP_*
# and DB_* variables into .env and starts supervisor; this script does what has to happen
# before that on Railway:
# - a page on $PORT while the first boot installs the database (about a minute), and in
#   place of a crash loop when AureusERP can't start: too little memory, no database, a bad
#   ADMIN_EMAIL, a failed install. /health stays green so the page can be read;
# - the storage volume: Railway mounts it empty and owned by root, so it is seeded from the
#   image's storage tree and given to www-data;
# - a stable APP_KEY: upstream's image carries one baked key, the same for everybody, so the
#   template generates one, and if the variable is emptied a replacement is kept on the volume;
# - the first boot runs upstream's installer with ADMIN_EMAIL / ADMIN_PASSWORD, so the
#   admin@example.com / password login of upstream's image never exists here; later boots run
#   pending migrations (an upgrade);
# - php-fpm, the queue and the scheduler are sized to the service's memory limit.
set -u
APP=/var/www/aureuserp
STORAGE=$APP/storage
NOTICE=/var/www/railway-notice
FLOOR_MB=400   # under this the web workers have no room next to PHP's shared code cache
log() { echo "[railway] $*"; }
php_www() { runuser -u www-data -- "$@"; }

PORT="${PORT:-80}"
case "$PORT" in '' | *[!0-9]*) log "PORT=$PORT is not a number, using 80"; PORT=80 ;; esac

# ---- notice page --------------------------------------------------------------------
notice_page() { # title, text, seconds between reloads (0 = never)
  local refresh=""
  [ "$3" != 0 ] && refresh="<meta http-equiv=\"refresh\" content=\"$3\">"
  cat > "$NOTICE/notice.html" <<EOF
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">$refresh
<title>$1</title><style>body{font:16px/1.5 system-ui,sans-serif;max-width:40rem;margin:12vh auto;padding:0 1.5rem;color:#1f2937}h1{font-size:1.4rem}code{background:#f3f4f6;padding:.1em .35em;border-radius:4px}</style></head>
<body><h1>$1</h1><p>$2</p></body></html>
EOF
}
notice_up() {
  [ -s /run/railway-notice.pid ] && kill -0 "$(cat /run/railway-notice.pid)" 2>/dev/null && return
  sed "s/__PORT__/$PORT/g" /etc/nginx/railway-notice.conf > /tmp/railway-notice.conf
  nginx -c /tmp/railway-notice.conf
}
notice_down() {
  [ -s /run/railway-notice.pid ] || return 0
  local pid; pid=$(cat /run/railway-notice.pid)
  nginx -c /tmp/railway-notice.conf -s quit 2>/dev/null
  for _ in $(seq 1 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  kill -9 "$pid" 2>/dev/null
  rm -f /run/railway-notice.pid
}
fail() { # title, text: stay up on the notice page until the next deploy
  log "NOT STARTING: $1. $(echo "$2" | sed 's/<[^>]*>//g')"
  notice_page "$1" "$2" 0
  notice_up
  log "showing a notice page on port $PORT until this is fixed"
  trap 'notice_down; exit 0' TERM INT
  while :; do sleep 3600 & wait $!; done
}

mkdir -p "$NOTICE"
notice_page "AureusERP is starting" "The server is being prepared. On the first boot this takes a minute or two; the page reloads by itself." 10
notice_up

# ---- memory ---------------------------------------------------------------------------
limit=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo max)
case "$limit" in '' | max | *[!0-9]*) limit_mb=0 ;; *) limit_mb=$(( limit / 1048576 )) ;; esac
if [ "$limit_mb" -gt 0 ] && [ "$limit_mb" -lt "$FLOOR_MB" ]; then
  fail "AureusERP needs more memory" "This service has ${limit_mb} MB and AureusERP needs at least 0.5 GB to start (1 GB or more to work comfortably). Raise the memory limit under the service's Settings, or move to a plan that allows it, and redeploy. Your data is untouched."
fi

# ---- variables ------------------------------------------------------------------------
case "${DB_HOST:-}" in
  '' | 127.0.0.1 | localhost)
    fail "AureusERP has no database" "<code>DB_HOST</code> is empty or points at this container. This template keeps its data in the MySQL service: set <code>DB_HOST</code> back to <code>\${{MySQL.RAILWAY_PRIVATE_DOMAIN}}</code> and redeploy." ;;
esac
export DB_PORT="${DB_PORT:-3306}"

url="${APP_URL:-}"; url="${url%/}"
case "$url" in
  '' | http://* | https://*) ;;
  *) log "APP_URL must start with https://; ignoring \"$url\""; url="" ;;
esac
[ -z "$url" ] && [ -n "${RAILWAY_PUBLIC_DOMAIN:-}" ] && url="https://$RAILWAY_PUBLIC_DOMAIN"
if [ -z "$url" ]; then
  url="http://localhost"
  log "no public domain yet: add one under Settings > Networking (port $PORT) and redeploy"
fi
export APP_URL="$url"

# ---- storage volume -------------------------------------------------------------------
# Railway's image unpacking can bring back files a later layer deleted (seen here on the first
# draft deploy), so the deletions that matter are redone on every boot: the image's baked
# database, which is never started, and Ubuntu's default nginx site, which upstream's
# Dockerfile removes and which otherwise stops nginx with "duplicate default server".
rm -rf /var/lib/mysql/* 2>/dev/null
rm -f /etc/nginx/sites-enabled/default /etc/nginx/conf.d/default.conf
if [ ! -d "$STORAGE/framework" ]; then
  log "seeding the empty storage volume"
  cp -a "$STORAGE.dist/." "$STORAGE/"
fi
mkdir -p "$STORAGE/app/public" "$STORAGE/app/private" "$STORAGE/logs" \
         "$STORAGE/framework/cache/data" "$STORAGE/framework/sessions" "$STORAGE/framework/views"
find "$STORAGE" -xdev ! -user www-data -exec chown www-data:www-data {} + 2>/dev/null
chmod 2775 "$STORAGE"
[ -e "$APP/public/storage" ] || ln -s "$STORAGE/app/public" "$APP/public/storage"

# A value kept on the volume when its variable is empty or unusable.
kept() { # file
  local file="$STORAGE/$1"
  if [ ! -s "$file" ]; then
    (umask 077; head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32 > "$file")
    chown www-data:www-data "$file"
  fi
  cat "$file"
}
key="${APP_KEY:-}"
case "$key" in
  base64:*) [ "${#key}" -ge 51 ] || key="" ;;
  *) [ "${#key}" -eq 32 ] || key="" ;;
esac
if [ -z "$key" ]; then
  [ -n "${APP_KEY:-}" ] && log "APP_KEY is not 32 characters or a base64: key; using a generated one instead"
  key=$(kept .railway-app-key)
  log "APP_KEY was empty or unusable: using the one kept at $STORAGE/.railway-app-key"
fi
export APP_KEY="$key"

# ---- database -------------------------------------------------------------------------
db() { php /usr/local/lib/railway-db.php "$1"; }
started=$SECONDS told=
until db ping 2>/tmp/railway-db.err; do
  if [ -z "$told" ] && [ $(( SECONDS - started )) -ge 45 ]; then
    told=1
    log "still waiting for MySQL at $DB_HOST:$DB_PORT: $(head -c 300 /tmp/railway-db.err)"
    notice_page "AureusERP is waiting for its database" "MySQL at <code>$DB_HOST:$DB_PORT</code> isn't answering yet. If the MySQL service is stopped or its variables were changed, fix that; this page reloads by itself and AureusERP starts as soon as the database answers." 15
  fi
  sleep 3
done
[ -n "$told" ] && notice_page "AureusERP is starting" "The database answered; the server is being prepared. The page reloads by itself." 10

users=$(db users 2>/tmp/railway-db.err) || fail "AureusERP could not read its database" "MySQL answered, but the <code>users</code> table could not be read: $(head -c 300 /tmp/railway-db.err). The deploy logs have the details."

if [ "$users" = missing ] || [ "$users" = 0 ]; then
  email="${ADMIN_EMAIL:-}"
  case "$email" in
    *[[:space:]]* | '') email="" ;;
    ?*@?*.?*) ;;
    *) email="" ;;
  esac
  [ -z "$email" ] && fail "AureusERP needs an admin email" "<code>ADMIN_EMAIL</code> is empty or not an email address. It is the login of the first admin account: set it on this service's Variables tab and redeploy."
  password="${ADMIN_PASSWORD:-}"
  if [ "${#password}" -lt 8 ]; then
    password=$(kept .railway-admin-password)
    log "ADMIN_PASSWORD was empty or shorter than 8 characters: generated one and saved it at $STORAGE/.railway-admin-password"
  fi

  if [ -e "$STORAGE/.railway-installing" ] && [ "$(db tables)" != 0 ]; then
    log "an earlier first boot stopped half-way: clearing its tables and installing again"
    php_www env APP_ENV=local php "$APP/artisan" db:wipe --force --no-interaction
  fi
  touch "$STORAGE/.railway-installing"
  log "first boot: installing AureusERP (migrations, seed data, roles, the admin $email)"
  notice_page "AureusERP is being installed" "The database is being created. This takes a minute or two on the first boot; the page reloads by itself." 10
  args=(--force --no-interaction "--admin-name=${ADMIN_NAME:-Administrator}" "--admin-email=$email" "--admin-password=$password")
  [ -n "${APP_CURRENCY:-}" ] && args+=("--currency=$APP_CURRENCY")
  # APP_ENV=local for this one command, as upstream's own instructions do: in production the
  # installer's migrate call stops at Laravel's confirmation prompt.
  php_www env APP_ENV=local php "$APP/artisan" erp:install "${args[@]}" 2>&1 | grep -v -E 'RUNNING|^[[:space:]]*$'
  users=$(db users 2>/dev/null)
  case "$users" in
    '' | missing | 0)
      fail "AureusERP could not be installed" "The first-boot installation did not finish; the deploy logs show the error. Redeploy to try again: the half-made tables are cleared first." ;;
  esac
  rm -f "$STORAGE/.railway-installing"
  log "installed. Sign in at $APP_URL/admin as $email"
else
  rm -f "$STORAGE/.railway-installing"
  [ -e "$STORAGE/installed" ] || php_www sh -c "echo 'AureusERP is successfully installed.' > '$STORAGE/installed'"
  log "database has $users user(s): running pending migrations"
  php_www php "$APP/artisan" migrate --force --no-interaction 2>&1 | grep -v -E '^[[:space:]]*$'
  [ "${PIPESTATUS[0]}" = 0 ] || log "migrate reported an error (see above); starting anyway"
fi
# Only needed to create the account; don't leave it in the server's environment.
unset ADMIN_PASSWORD password

# ---- size the PHP processes to the memory limit ---------------------------------------
# A web worker holds 20-40 MB of its own once warm and more on a heavy page.
if   [ "$limit_mb" -eq 0 ] || [ "$limit_mb" -gt 2200 ]; then children=20
elif [ "$limit_mb" -gt 1100 ]; then children=12
elif [ "$limit_mb" -gt 600 ];  then children=6
else children=3
fi
pool=/etc/php/8.4/fpm/pool.d/www.conf
sed -i -e "s/^pm = .*/pm = dynamic/" \
       -e "s/^pm.max_children = .*/pm.max_children = $children/" \
       -e "s/^pm.start_servers = .*/pm.start_servers = 2/" \
       -e "s/^pm.min_spare_servers = .*/pm.min_spare_servers = 1/" \
       -e "s/^pm.max_spare_servers = .*/pm.max_spare_servers = 3/" "$pool"
if [ "$limit_mb" -gt 0 ] && [ "$limit_mb" -le 600 ]; then
  export AUREUS_QUEUE_LOOP=1
  # PHP's shared code cache counts as the service's memory; upstream reserves up to 256 MB.
  sed -i "s/^opcache.memory_consumption = .*/opcache.memory_consumption = 128/" /etc/php/8.4/fpm/conf.d/99-aureus.ini
  log "${limit_mb} MB: $children web workers, queue run every 15 s. Give the service 1 GB or more for normal use"
else
  log "$([ "$limit_mb" -eq 0 ] && echo "no memory limit" || echo "${limit_mb} MB"): up to $children web workers"
fi

# nginx listens on Railway's port.
[ "$PORT" = 80 ] || sed -i -E "s/listen (\[::\]:)?80 default_server;/listen \1$PORT default_server;/" /etc/nginx/conf.d/aureus.conf

# Railway counts the kernel's cache of files as the service's memory; drop it for the
# uploads every 15 minutes.
( while sleep 900; do nice -n 19 sh /usr/local/bin/drop-file-cache.sh "$STORAGE/app"; done ) &

notice_down
exec bash /usr/local/bin/entrypoint.sh "$@"

# AureusERP's official production image, pinned to a release. Upstream bakes a MySQL server,
# an installed database and an admin@example.com / password login into it; this wrapper runs
# the image in its external-database mode instead, against the template's MySQL service:
# - the baked database is removed, so that login never exists;
# - storage.dist keeps the image's storage tree to seed an empty Railway volume;
# - supervisor runs php-fpm, nginx, the queue and the scheduler from railway-supervisor.conf,
#   without the bundled MySQL (compare it with upstream's docker/production/supervisord.conf
#   when bumping the tag);
# - railway-entrypoint.sh installs AureusERP on the first boot with the admin from the
#   template's variables, then hands over to upstream's entrypoint.
FROM webkul/aureuserp:1.8.0

RUN rm -rf /var/lib/mysql/* \
    && rm -f /var/www/aureuserp/storage/installed \
    && cp -a /var/www/aureuserp/storage /var/www/aureuserp/storage.dist \
    && mkdir -p /var/www/railway-notice \
    && rm -f /etc/supervisor/conf.d/aureus.conf

COPY railway-supervisor.conf /etc/supervisor/railway-supervisor.conf
COPY railway-notice.conf /etc/nginx/railway-notice.conf
COPY railway-db.php /usr/local/lib/railway-db.php
COPY --chmod=0755 railway-entrypoint.sh railway-queue.sh railway-scheduler.sh drop-file-cache.sh /usr/local/bin/

# Errors go to the deploy logs, not to a file that grows on the volume.
ENV LOG_CHANNEL=stderr LOG_LEVEL=warning

ENTRYPOINT ["bash", "/usr/local/bin/railway-entrypoint.sh"]
CMD ["/usr/bin/supervisord", "-n", "-c", "/etc/supervisor/railway-supervisor.conf"]

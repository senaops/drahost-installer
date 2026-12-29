# Managed by DraHost Installer - Pterodactyl scheduler.
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin

* * * * * www-data __PHP_BIN__ /var/www/pterodactyl/artisan schedule:run >> /dev/null 2>&1

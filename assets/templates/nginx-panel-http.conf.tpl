# Managed by DraHost Installer - temporary HTTP-only Panel vhost for ACME + API setup.
# Replaced by nginx-panel-https.conf.tpl during the SSL stage.

server {
    listen 80;
    listen [::]:80;
    server_name __PANEL_DOMAIN__;

    root /var/www/pterodactyl/public;
    index index.php;

    access_log /var/log/nginx/drahost-panel-access.log;
    error_log  /var/log/nginx/drahost-panel-error.log error;

    client_max_body_size 100m;
    client_body_timeout 120s;

    location ^~ /.well-known/acme-challenge/ {
        root __ACME_WEBROOT__;
        default_type text/plain;
    }

    location / {
        try_files $uri $uri/ /index.php?$query_string;
    }

    location ~ \.php$ {
        fastcgi_split_path_info ^(.+\.php)(/.+)$;
        fastcgi_pass unix:/run/php/php__PHP_VERSION__-fpm.sock;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param PHP_VALUE "upload_max_filesize = 100M \n post_max_size=100M";
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        fastcgi_param HTTP_PROXY "";
        fastcgi_intercept_errors off;
        fastcgi_buffer_size 16k;
        fastcgi_buffers 4 16k;
        fastcgi_connect_timeout 300;
        fastcgi_send_timeout 300;
        fastcgi_read_timeout 300;
        include /etc/nginx/fastcgi_params;
    }

    location ~ /\.ht {
        deny all;
    }

    include __THEME_NGINX_DIR__/*.conf;
}

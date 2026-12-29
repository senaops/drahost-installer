# Managed by DraHost Installer - ACME HTTP-01 challenge responder for the node FQDN.
# Wings itself serves HTTPS on port 8080; this vhost exists only on port 80 so
# Let's Encrypt can validate and renew the node certificate via webroot.

server {
    listen 80;
    listen [::]:80;
    server_name __NODE_DOMAIN__;

    location ^~ /.well-known/acme-challenge/ {
        root __ACME_WEBROOT__;
        default_type text/plain;
    }

    location / {
        return 404;
    }
}

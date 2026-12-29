# Managed by DraHost Installer - static preview of the DraHost Panel frontend.
# This is NOT a functional Pterodactyl theme; it is a static demo UI served
# under a sub-path so the real Panel at / is never replaced.

location = __THEME_PREVIEW_NO_SLASH__ {
    return 301 __THEME_PREVIEW_PATH__;
}

location ^~ __THEME_PREVIEW_PATH__ {
    alias __THEME_DEPLOY_DIR__/;
    index index.html;
    add_header Cache-Control "no-cache";
    add_header X-Content-Type-Options nosniff;
}

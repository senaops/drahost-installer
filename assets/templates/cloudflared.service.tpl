[Unit]
Description=Cloudflare Tunnel (managed by DraHost Installer)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=__CLOUDFLARED_BIN__ --no-autoupdate tunnel run
EnvironmentFile=__TUNNEL_ENV_FILE__
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target

#!/usr/bin/env bash
# Omega_Proxy — глобальные константы и пути
# shellcheck disable=SC2034

readonly OMEGA_APP_NAME="Omega_Proxy"
readonly OMEGA_VERSION="1.0.0-rc9"
readonly OMEGA_SCHEMA_VERSION=1

readonly OMEGA_ETC_DIR="/etc/omega-proxy"
readonly OMEGA_SECRETS_DIR="${OMEGA_ETC_DIR}/secrets"
readonly OMEGA_KEYS_DIR="${OMEGA_ETC_DIR}/keys"
readonly OMEGA_PORTAL_DIR="${OMEGA_ETC_DIR}/portal"
readonly OMEGA_CONFIG_FILE="${OMEGA_ETC_DIR}/config.json"
readonly OMEGA_SECRETS_FILE="${OMEGA_SECRETS_DIR}/secrets.json"
readonly OMEGA_BACKUP_KEY_FILE="${OMEGA_KEYS_DIR}/backup.age.key"
readonly OMEGA_BACKUP_PUB_FILE="${OMEGA_KEYS_DIR}/backup.age.pub"
readonly OMEGA_DNS_ENV_FILE="${OMEGA_SECRETS_DIR}/dns-api.env"
readonly OMEGA_ACME_DIR="${OMEGA_ETC_DIR}/acme"
readonly OMEGA_CADDY_CERT_DIR="/etc/caddy/certs"
readonly OMEGA_XRAY_CERT_DIR="/var/lib/xray/cert"
readonly OMEGA_XRAY_BIN="/usr/local/bin/xray"
readonly OMEGA_XRAY_ETC_DIR="/etc/xray"
readonly OMEGA_XRAY_CONF_FILE="/etc/xray/config.json"
readonly OMEGA_XRAY_ASSET_DIR="/usr/local/share/xray"
readonly OMEGA_XRAY_SOCK="/run/xray/xhttp.sock"
readonly OMEGA_XRAY_GRPC_SOCK="/run/xray/grpc.sock"
readonly OMEGA_XRAY_CONF="/etc/xray/config.json"
readonly OMEGA_XRAY_GEO_UPDATER="/usr/local/libexec/omega-xray-geodata-update.sh"
readonly OMEGA_AWG_IFACE="awg0"
readonly OMEGA_AWG_DIR="/etc/amnezia/amneziawg"
readonly OMEGA_AWG_CONF="/etc/amnezia/amneziawg/awg0.conf"
readonly OMEGA_AWG_SUBNET="10.88.0.0/24"
readonly OMEGA_AWG_SERVER_IP="10.88.0.1/24"
readonly OMEGA_AWG_CLIENT_IP="10.88.0.2/32"
readonly OMEGA_AWG_KEYRING="/etc/apt/keyrings/amnezia-ppa.gpg"
readonly OMEGA_AWG_PPA_FPR="75C9DD72C799870E310542E24166F2C257290828"
readonly OMEGA_AWG_DKMS_HOOK="/etc/kernel/postinst.d/99-omega-awg-dkms-check"
readonly OMEGA_TELEMT_BIN="/usr/local/bin/telemt"
readonly OMEGA_TELEMT_ETC_DIR="/etc/telemt"
readonly OMEGA_TELEMT_CONF="/etc/telemt/telemt.toml"
readonly OMEGA_TELEMT_PORT="2398"
readonly OMEGA_TPROXY_BIN="/usr/local/bin/tproxy-server"
readonly OMEGA_TPROXY_ETC_DIR="/etc/tproxy-server"
readonly OMEGA_TPROXY_CONF="/etc/tproxy-server/config.json"
readonly OMEGA_TPROXY_PROFILES="/etc/tproxy-server/profiles.json"
readonly OMEGA_TPROXY_TOKEN_KEY="/etc/tproxy-server/token.key"
readonly OMEGA_TPROXY_LISTEN="127.0.0.1:8080"
readonly OMEGA_TPROXY_ADMIN="127.0.0.1:8081"
readonly OMEGA_MIERU_BIN="/usr/local/bin/mita"
readonly OMEGA_MIERU_ETC_DIR="/etc/mita"
readonly OMEGA_MIERU_SOCK="/run/mita/mita.sock"
readonly OMEGA_MIERU_NFT_FILE="/etc/nftables.d/tables/40-mieru.nft"
readonly OMEGA_MIERU_UNIT="/etc/systemd/system/mita.service"
readonly OMEGA_MIERU_USER="mita"
readonly OMEGA_TELEMT_MTPROTO_OPT_DIR="/opt/telemt-mtproto"
readonly OMEGA_TELEMT_MTPROTO_BIN="/opt/telemt-mtproto/bin/telemt-mtproto"
readonly OMEGA_TELEMT_MTPROTO_ETC_DIR="/etc/telemt-mtproto"
readonly OMEGA_TELEMT_MTPROTO_CONF="/etc/telemt-mtproto/config.toml"
readonly OMEGA_TELEMT_MTPROTO_VAR_DIR="/var/lib/telemt-mtproto"
readonly OMEGA_TELEMT_MTPROTO_TLSFRONT_DIR="/var/lib/telemt-mtproto/tlsfront"
readonly OMEGA_TELEMT_MTPROTO_NFT_FILE="/etc/nftables.d/tables/50-telemt-mtproto.nft"
readonly OMEGA_TELEMT_MTPROTO_UNIT="/etc/systemd/system/telemt-mtproto.service"
readonly OMEGA_TELEMT_MTPROTO_USER="telemt-mtproto"
readonly OMEGA_TELEMT_MTPROTO_DEFAULT_PORT="8443"
readonly OMEGA_TRUSTTUNNEL_OPT_DIR="/opt/trusttunnel"
readonly OMEGA_TRUSTTUNNEL_BIN="/opt/trusttunnel/bin/trusttunnel_endpoint"
readonly OMEGA_TRUSTTUNNEL_ETC_DIR="/etc/trusttunnel"
readonly OMEGA_TRUSTTUNNEL_CONF="/etc/trusttunnel/vpn.toml"
readonly OMEGA_TRUSTTUNNEL_HOSTS="/etc/trusttunnel/hosts.toml"
readonly OMEGA_TRUSTTUNNEL_CREDS="/etc/trusttunnel/credentials.toml"
readonly OMEGA_TRUSTTUNNEL_RULES="/etc/trusttunnel/rules.toml"
readonly OMEGA_TRUSTTUNNEL_VAR_DIR="/var/lib/trusttunnel"
readonly OMEGA_TRUSTTUNNEL_CERT_DIR="/var/lib/trusttunnel/cert"
readonly OMEGA_TRUSTTUNNEL_NFT_FILE="/etc/nftables.d/tables/60-trusttunnel.nft"
readonly OMEGA_TRUSTTUNNEL_UNIT="/etc/systemd/system/trusttunnel.service"
readonly OMEGA_TRUSTTUNNEL_USER="trusttunnel"
readonly OMEGA_TRUSTTUNNEL_DEFAULT_PORT="10443"
readonly OMEGA_PORTAL_USER="omega-portal"
readonly OMEGA_PORTAL_ETC_DIR="/etc/omega-portal"
readonly OMEGA_PORTAL_CONF="/etc/omega-portal/portal.json"
readonly OMEGA_PORTAL_LIB_DIR="/usr/local/libexec/omega-portal"
readonly OMEGA_PORTAL_BIN="/usr/local/libexec/omega-portal/server.py"
readonly OMEGA_PORTAL_LOG_DIR="/var/log/omega-portal"
readonly OMEGA_PORTAL_LOG="/var/log/omega-portal/auth.log"
readonly OMEGA_PORTAL_SOCK="/run/omega-portal/portal.sock"
readonly OMEGA_PORTAL_DESIGN_VER="zensical-v2.1"
readonly OMEGA_CADDY_BIN="/usr/local/bin/caddy"
readonly OMEGA_CADDY_ETC_DIR="/etc/caddy"
readonly OMEGA_CADDY_CONF_DIR="/etc/caddy/conf.d"
readonly OMEGA_LEGO_BIN="/usr/local/bin/lego"
readonly OMEGA_ACME_RENEW_SCRIPT="/usr/local/libexec/omega-acme-renew.sh"

readonly OMEGA_STATE_DIR="/var/lib/omega-proxy"
readonly OMEGA_STATE_FILE="${OMEGA_STATE_DIR}/state.json"
readonly OMEGA_BACKUP_DIR="${OMEGA_STATE_DIR}/backups"
readonly OMEGA_WWW_DIR="/var/www/omega-proxy"

readonly OMEGA_LOG_DIR="/var/log/omega-proxy"
readonly OMEGA_LOG_FILE="${OMEGA_LOG_DIR}/omega-proxy.log"

readonly OMEGA_RUN_DIR="/run/omega-proxy"
readonly OMEGA_LOCK_FILE="${OMEGA_RUN_DIR}/omega-proxy.lock"

readonly OMEGA_POSTBOOT_SCRIPT="/usr/local/libexec/omega-proxy-postboot.sh"
readonly OMEGA_POSTBOOT_UNIT="/etc/systemd/system/omega-proxy-postboot.service"
readonly OMEGA_SSH_DROPIN="/etc/ssh/sshd_config.d/00-omega-hardening.conf"
readonly OMEGA_NFT_CONF="/etc/nftables.conf"
readonly OMEGA_NFT_DIR="/etc/nftables.d"

# Порты, зарезервированные под будущие сервисы Omega_Proxy
readonly OMEGA_RESERVED_PORTS=(80 443 8080 8081 9000 9091 10443)

# Минимальные системные требования
readonly OMEGA_MIN_RAM_MB=256
readonly OMEGA_WARN_RAM_MB=512
readonly OMEGA_MIN_DISK_MB=2048

# Таймаут watchdog-отката SSH (секунды)
readonly OMEGA_SSH_ROLLBACK_TIMEOUT=180

# Количество хранимых автоматических резервных копий
readonly OMEGA_BACKUP_KEEP_AUTO=10

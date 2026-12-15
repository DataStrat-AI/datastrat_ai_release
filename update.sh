#!/bin/bash
# =============================================================================
# DataStrat AI - Automated Update & Release Sync Utility
# =============================================================================

set -e

echo "==========================================================="
echo "        DataStrat AI - Automated Update Utility           "
echo "==========================================================="
echo ""

# .env.bak is a copy of every secret in .env. sed makes one when this script
# edits .env, and an older deploy.sh could leave one behind. Remove one left
# by an earlier run now, and remove it however this script ends.
if [ -f ".env.bak" ]; then
    rm -f .env.bak
    echo "-> NOTICE: removed .env.bak, a copy of .env left by an earlier install or update."
fi
trap 'rm -f .env.bak .env.new nginx/ssl.conf.new nginx/ssl.conf.before-update.new' EXIT

# Fail closed: .env must be owner-only before anything below writes a secret
# to it. An older install can have left it readable by every local user, and a
# new JWT key written there could be read by any of them.
if [ -f ".env" ] && ! chmod 600 .env; then
    echo "ERROR: could not secure .env permissions; refusing to update." >&2
    exit 1
fi

# A random hex string of the given number of bytes, from OpenSSL or the
# kernel's generator. Never derived from the clock: a secret built from the
# time can be guessed by anyone who knows roughly when it was made. Fails
# rather than return a short or empty value.
random_hex() {
    local bytes="$1" value=""
    if command -v openssl >/dev/null 2>&1; then
        value=$(openssl rand -hex "$bytes" 2>/dev/null || true)
    fi
    if [ "${#value}" -ne $((bytes * 2)) ]; then
        value=$(head -c "$bytes" /dev/urandom 2>/dev/null | od -An -tx1 | tr -d ' \n' || true)
    fi
    if [ "${#value}" -ne $((bytes * 2)) ]; then
        echo "ERROR: could not generate a random value (OpenSSL and /dev/urandom both failed)." >&2
        return 1
    fi
    printf '%s' "$value"
}

# Adds NAME=value to .env on a line of its own, also when the file does not
# end with a newline (appending blindly would join it to the last variable).
append_env() {
    if [ -s .env ] && [ -n "$(tail -c 1 .env)" ]; then
        echo "" >> .env
    fi
    printf '%s=%s\n' "$1" "$2" >> .env
}

# The value .env gives a variable, read the way Docker Compose reads it: the
# last assignment wins, surrounding spaces and quotes are dropped, and an
# unquoted " # comment" after the value is not part of it.
env_value() {
    grep -E "^[[:space:]]*$1[[:space:]]*=" .env 2>/dev/null | tail -n 1 | cut -d '=' -f 2- \
        | sed -E -e 's/^[[:space:]]+//' -e 's/^#.*$//' -e 's/[[:space:]]+#.*$//' -e 's/[[:space:]]+$//' \
                 -e 's/^"(.*)"$/\1/' -e "s/^'(.*)'\$/\\1/" || true
}

# The API now runs as production and a production API refuses to start
# without a real JWT secret. So that an upgrade does not leave an existing
# installation down, this replaces a JWT_SECRET_KEY that is missing, empty, a
# known placeholder, or of a form older versions of these scripts derived from
# the clock when OpenSSL was missing:
#   update.sh:  date +%s | md5sum | head -c 32   -> exactly 32 lowercase hex
#   deploy.sh:  ds-<unix time>-<up to 16 characters>
# A clock-derived key can be guessed from one captured token. Keys made with
# OpenSSL by these scripts are 48 or 64 characters and are kept, as is any
# other value the operator chose, with one exception: a key the operator made
# that is exactly 32 lowercase hex characters (for example with
# `openssl rand -hex 16`) cannot be told apart from the old updater's
# clock-derived key, so it is replaced too. The effect of a replacement is
# that everyone is signed out once and has to sign in again.
ensure_jwt_secret() {
    [ -f ".env" ] || return 0
    local current reason="" new_jwt
    current=$(env_value JWT_SECRET_KEY)
    case "$current" in
        ""|"change-me-in-production"|"your-secret-key-change-in-production"|"secret"|"secretkey"|"default")
            reason="No usable JWT_SECRET_KEY was set in .env."
            ;;
        *)
            if printf '%s' "$current" | grep -qE '^([0-9a-f]{32}|ds-[0-9]+-[A-Za-z0-9]{0,16})$'; then
                reason="JWT_SECRET_KEY in .env has the form of a key an older version of the install scripts derived from the clock, which can be guessed."
            fi
            ;;
    esac
    [ -n "$reason" ] || return 0
    new_jwt=$(random_hex 32) || true
    # Fail closed: never write an empty key; stop before the stack is recycled.
    if [ -z "$new_jwt" ]; then
        echo "ERROR: could not generate a JWT secret. Nothing was changed. Set JWT_SECRET_KEY in .env by hand and run ./update.sh again." >&2
        exit 1
    fi
    if grep -qE "^[[:space:]]*JWT_SECRET_KEY[[:space:]]*=" .env; then
        sed -i.bak -E "s|^[[:space:]]*JWT_SECRET_KEY[[:space:]]*=.*|JWT_SECRET_KEY=${new_jwt}|" .env
        rm -f .env.bak
    else
        append_env JWT_SECRET_KEY "$new_jwt"
    fi
    echo "-> NOTICE: ${reason}"
    echo "   A new random key was generated and saved to .env. Everyone has to sign in again once."
}

# docker-compose.yml has no fallback for the Grafana admin password, and
# Grafana's start refuses a missing or known one, so Grafana would stay down.
# Before the first compose call, a missing, empty or known password
# is replaced with a random one (Grafana's start then sets it on its existing
# database). The value is never printed.
ensure_grafana_password() {
    [ -f ".env" ] || return 0
    local new_password
    case "$(env_value GRAFANA_ADMIN_PASSWORD)" in
        ""|"admin"|"change-me-in-production") ;;
        *) return 0 ;;
    esac
    new_password=$(random_hex 12) || true
    if [ -z "$new_password" ]; then
        echo "ERROR: could not generate a Grafana admin password. Nothing was changed; update stopped." >&2
        exit 1
    fi
    set_env GRAFANA_ADMIN_PASSWORD "$new_password" || exit 1
    echo "-> NOTICE: GRAFANA_ADMIN_PASSWORD was missing or a known default. A random one was saved to .env."
}

# The built-in Redis refuses to start without REDIS_PASSWORD, and the API and
# worker reach it with that password. An install made before it existed gets
# one here. Redis keeps no data across a restart (it has no volume), so a new
# password loses nothing. The value is never printed.
ensure_redis_password() {
    [ -f ".env" ] || return 0
    [ -z "$(env_value REDIS_PASSWORD)" ] || return 0
    local new_password
    new_password=$(random_hex 16) || true
    if [ -z "$new_password" ]; then
        echo "ERROR: could not generate a Redis password. Nothing was changed; update stopped." >&2
        exit 1
    fi
    set_env REDIS_PASSWORD "$new_password" || exit 1
    echo "-> NOTICE: REDIS_PASSWORD was not set. A random one was saved to .env; Redis now refuses clients without it."
}

# Qdrant and the API and worker do not start without QDRANT_API_KEY. An install
# made before it existed gets one here; Qdrant keeps its stored vectors, it only
# starts refusing calls without the key. The value is never printed.
ensure_qdrant_api_key() {
    [ -f ".env" ] || return 0
    [ -z "$(env_value QDRANT_API_KEY)" ] || return 0
    if [ -n "$(env_value QDRANT_URL)" ]; then
        ensure_external_qdrant_key
        return 0
    fi
    local new_key
    new_key=$(random_hex 32) || true
    if [ -z "$new_key" ]; then
        echo "ERROR: could not generate a Qdrant API key. Nothing was changed; update stopped." >&2
        exit 1
    fi
    set_env QDRANT_API_KEY "$new_key" || exit 1
    echo "-> NOTICE: QDRANT_API_KEY was not set. A random one was saved to .env; Qdrant now refuses calls without it."
}

# Fail closed: an external Qdrant (QDRANT_URL set) already has its own key, and
# a generated one would not match it, so search and ingestion would fail after
# the restart. Its key is asked for, hidden, when a person is at the terminal;
# otherwise the update stops. Run before nginx/ssl.conf is rebuilt.
ensure_external_qdrant_key() {
    [ -f ".env" ] || return 0
    [ -z "$(env_value QDRANT_API_KEY)" ] || return 0
    [ -n "$(env_value QDRANT_URL)" ] || return 0
    local typed_key=""
    if [ "${IS_INTERACTIVE:-false}" = true ]; then
        read -rsp "API key of your external Qdrant (QDRANT_URL in .env; input hidden): " typed_key || true
        echo ""
    fi
    if [ -z "$typed_key" ]; then
        echo "ERROR: QDRANT_API_KEY is not set in .env and QDRANT_URL points to an external Qdrant." >&2
        echo "Set QDRANT_API_KEY in .env to the key that Qdrant is configured with, or run ./update.sh at a terminal to type it." >&2
        echo "Update stopped before the stack or nginx/ssl.conf was touched." >&2
        exit 1
    fi
    set_env QDRANT_API_KEY "$typed_key" || exit 1
    echo "-> Saved the external Qdrant's API key to .env."
}

# Security boundary: every call to an external Qdrant carries QDRANT_API_KEY.
# deploy.sh now writes https:// only, but older installers wrote http://. That
# install keeps working, so this warns on every update instead of stopping.
# Only the name is printed: the URL can carry credentials.
warn_plain_http_qdrant() {
    [ -f ".env" ] || return 0
    local url
    url=$(env_value QDRANT_URL)
    [ -n "$url" ] || return 0
    case "$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')" in
        https://*) return 0 ;;
    esac
    echo "-> WARNING: QDRANT_URL in .env does not start with https://, so the Qdrant API key travels in clear with every call."
    echo "   To fix it, enable HTTPS on your Qdrant, set QDRANT_URL in .env to https://<host>:<port>, and run ./update.sh again."
}

# Every .env written by older installers carries ENVIRONMENT=development, and
# the stack used to read it. docker-compose.yml no longer does: it always runs
# the API as production. Tell the operator once per update instead of letting
# a stale or custom value look as if it still had an effect.
report_ignored_environment_setting() {
    [ -f ".env" ] || return 0
    local current
    current=$(env_value ENVIRONMENT)
    case "$(printf '%s' "$current" | tr '[:upper:]' '[:lower:]')" in
        ""|"production"|"prod") return 0 ;;
    esac
    echo "-> NOTICE: .env sets ENVIRONMENT=${current}. This setting is no longer read."
    echo "   The stack now always runs the API as production, which needs a real JWT_SECRET_KEY"
    echo "   (checked above). Development mode is available only by starting with"
    echo "   docker-compose.dev.yml. You can delete the ENVIRONMENT line from .env."
}

# Writes NAME=value as the only line for NAME, without sed: a URL or a password
# can hold characters (& | \) that sed would read as part of its command. The
# value goes in single quotes, which Docker Compose reads literally ($ and #
# included); a value holding a single quote is refused.
set_env() {
    local value=""
    case "$2" in
        *"'"*) echo "ERROR: $1 cannot contain a single quote ('). Nothing was saved for it." >&2; return 1 ;;
    esac
    [ -z "$2" ] || value="'$2'"
    (umask 077 && grep -v -E "^[[:space:]]*$1[[:space:]]*=" .env > .env.new) || true
    printf '%s=%s\n' "$1" "$value" >> .env.new
    mv .env.new .env
}

# The recipient check Grafana's start runs (monitoring/grafana/start.sh), so that
# a recipient that cannot be used is reported here, on screen. Values are not printed.
check_alert_recipient() {
    ALERT_WEBHOOK_URL="$1" ALERT_EMAIL_TO="$2" ALERT_SMTP_HOST="$3" sh monitoring/grafana/start.sh --check
}

# The same check Loki runs when it starts (monitoring/loki/retention.sh), run
# here so that a refused value stops the update before the stack is taken down,
# with the message on the operator's screen rather than in a stopped container.
check_log_retention() {
    [ -f ".env" ] || return 0
    if [ ! -f monitoring/loki/retention.sh ]; then
        echo "ERROR: monitoring/loki/retention.sh is missing, so LOKI_RETENTION_PERIOD cannot be checked; refusing to update." >&2
        exit 1
    fi
    if ! sh monitoring/loki/retention.sh "$(env_value LOKI_RETENTION_PERIOD)" >/dev/null; then
        echo "Update stopped before the stack was touched. Set LOKI_RETENTION_PERIOD to 90d or more (365d is the default) and run ./update.sh again." >&2
        exit 1
    fi
}

# Security boundary: deploy.sh writes nginx/ssl.conf once and the release does
# not carry it, so without this an existing TLS install would never get the
# HTTP to HTTPS redirect or any later change to the TLS server. Rebuilt from
# the template only when nginx ends TLS (the file has a 443 server). The names
# come from .env and go into nginx's configuration, so anything but a plain
# host name stops the update before the stack is touched.
refresh_tls_server_config() {
    [ -f nginx/ssl.conf ] && grep -Eq '^[[:space:]]*listen[[:space:]]+443' nginx/ssl.conf || return 0
    local app_domain auth_domain name='^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'
    app_domain=$(env_value APP_URL | sed -E -n 's#^https://([^/:]+)(:443)?/?$#\1#p')
    auth_domain=$(env_value AUTH_DOMAIN)
    if [ ! -f nginx/ssl.conf.template ] \
        || ! printf '%s' "$app_domain" | grep -Eq "$name" \
        || ! printf '%s' "$auth_domain" | grep -Eq "$name"; then
        echo "ERROR: nginx/ssl.conf cannot be rebuilt: it needs nginx/ssl.conf.template, APP_URL=https://<host name> and AUTH_DOMAIN=<host name> in .env." >&2
        echo "Update stopped before the stack was touched. nginx/ssl.conf is unchanged." >&2
        exit 1
    fi
    # The release before this rebuild has its own port-80 default server in
    # nginx.conf and cannot start with the rebuilt file. The file from before
    # the first rebuild is kept once, for a rollback to that release; a later
    # update never replaces it with an already rebuilt one.
    if [ ! -e nginx/ssl.conf.before-update ]; then
        cp -p nginx/ssl.conf nginx/ssl.conf.before-update.new
        mv nginx/ssl.conf.before-update.new nginx/ssl.conf.before-update
        echo "-> Kept the previous nginx/ssl.conf as nginx/ssl.conf.before-update. Restore it only when rolling back to a release from before this rebuild."
    fi
    sed -e "s|\${APP_DOMAIN}|${app_domain}|g" -e "s|\${AUTH_DOMAIN}|${auth_domain}|g" \
        nginx/ssl.conf.template > nginx/ssl.conf.new
    chmod 644 nginx/ssl.conf.new
    mv nginx/ssl.conf.new nginx/ssl.conf
    echo "-> Rebuilt nginx/ssl.conf from nginx/ssl.conf.template: plain HTTP now redirects to HTTPS."
}

# Alerts reach a person only through a recipient. Without one, ask for it when
# someone is at the terminal; otherwise say so and carry on (the stack still runs).
configure_alert_recipient() {
    [ -f ".env" ] || return 0
    local webhook="" email="" smtp_host="" smtp_user="" smtp_password="" smtp_from=""
    if [ -z "$(env_value ALERT_WEBHOOK_URL)$(env_value ALERT_EMAIL_TO)" ] && [ "$IS_INTERACTIVE" = true ]; then
        echo "-----------------------------------------------------------"
        echo "[ Alerts ]"
        echo "Alerts are sent when a change is refused or a background task fails."
        read -r -p "Alert webhook URL, http(s) (press Enter for none): " webhook
        read -r -p "Alert e-mail addresses, comma separated (press Enter for none): " email
        if [ -n "$webhook" ]; then
            set_env ALERT_WEBHOOK_URL "$webhook" || exit 1
            echo "-> Saved to .env: ALERT_WEBHOOK_URL"
        fi
        if [ -n "$email" ]; then
            read -r -p "SMTP server for alert e-mail, host:port: " smtp_host
            read -r -p "SMTP user (press Enter for none): " smtp_user
            read -r -s -p "SMTP password (press Enter for none): " smtp_password
            echo ""
            read -r -p "Sender address for alert e-mail: " smtp_from
            set_env ALERT_EMAIL_TO "$email" || exit 1
            set_env ALERT_SMTP_HOST "$smtp_host" || exit 1
            set_env ALERT_SMTP_USER "$smtp_user" || exit 1
            set_env ALERT_SMTP_PASSWORD "$smtp_password" || exit 1
            set_env ALERT_SMTP_FROM "$smtp_from" || exit 1
            echo "-> Saved to .env: ALERT_EMAIL_TO and the SMTP settings"
        fi
    fi
    # One check of what .env now holds, whether typed just now or there before.
    if [ -z "$(env_value ALERT_WEBHOOK_URL)$(env_value ALERT_EMAIL_TO)" ]; then
        echo "-> WARNING: No alert recipient is set (ALERT_WEBHOOK_URL or ALERT_EMAIL_TO)."
        echo "   Alerts show in Grafana but reach nobody. Run ./update.sh at a terminal to set one."
    elif [ ! -f monitoring/grafana/start.sh ]; then
        echo "-> WARNING: monitoring/grafana/start.sh is missing, so the alert recipient cannot be checked."
    elif ! check_alert_recipient "$(env_value ALERT_WEBHOOK_URL)" "$(env_value ALERT_EMAIL_TO)" "$(env_value ALERT_SMTP_HOST)"; then
        echo "-> WARNING: the alert recipient in .env cannot be used (see above): alerts will reach nobody."
    fi
}

# An update must never wait for an answer nobody will give. Prompts are shown
# only when a person is at the terminal and has not asked for an unattended
# run (--non-interactive, -y, DATASTRAT_NONINTERACTIVE=1, or CI set).
SKIP_FETCH=false
IS_INTERACTIVE=false
if [ -t 0 ] && [ -z "${DATASTRAT_NONINTERACTIVE:-}" ] && [ -z "${CI:-}" ]; then
    IS_INTERACTIVE=true
fi
for arg in "$@"; do
    case "$arg" in
        --skip-fetch) SKIP_FETCH=true ;;
        --non-interactive|-y) IS_INTERACTIVE=false ;;
    esac
done

TEMP_DIR="/tmp/datastrat-update-$$"
RELEASE_ZIP_URL="https://github.com/DataStrat-AI/datastrat_ai_release/releases/latest/download/datastrat-enterprise-deployment.zip"

# -----------------------------------------------------------------------------
# STAGE 1: Fetch Latest Release Archive from GitHub
# -----------------------------------------------------------------------------
if [ "$SKIP_FETCH" != true ]; then
    echo "[Stage 1/5] Fetching latest release package from GitHub Releases..."
    mkdir -p "$TEMP_DIR"

    FETCH_SUCCESS=false
    if command -v curl >/dev/null 2>&1; then
        if curl -sSL "$RELEASE_ZIP_URL" -o "$TEMP_DIR/release.zip"; then
            FETCH_SUCCESS=true
        fi
    elif command -v wget >/dev/null 2>&1; then
        if wget -q "$RELEASE_ZIP_URL" -O "$TEMP_DIR/release.zip"; then
            FETCH_SUCCESS=true
        fi
    fi

    if [ "$FETCH_SUCCESS" = true ] && [ -s "$TEMP_DIR/release.zip" ]; then
        echo "-> Latest release archive downloaded successfully."
        
        echo "[Stage 2/5] Unpacking and updating deployment configurations..."
        if command -v unzip >/dev/null 2>&1; then
            unzip -q -o "$TEMP_DIR/release.zip" -d "$TEMP_DIR/extracted"
        else
            echo "Warning: 'unzip' utility not found. Skipping file extraction."
        fi

        if [ -d "$TEMP_DIR/extracted" ]; then
            # Check if update.sh itself was updated and trigger self-re-execution
            SELF_HASH_BEFORE=""
            SELF_HASH_AFTER=""
            if command -v sha256sum >/dev/null 2>&1; then
                SELF_HASH_BEFORE=$(sha256sum "$0" | awk '{print $1}')
                SELF_HASH_AFTER=$(sha256sum "$TEMP_DIR/extracted/update.sh" 2>/dev/null | awk '{print $1}')
            elif command -v md5 >/dev/null 2>&1; then
                SELF_HASH_BEFORE=$(md5 -q "$0")
                SELF_HASH_AFTER=$(md5 -q "$TEMP_DIR/extracted/update.sh" 2>/dev/null)
            fi

            # Sync extracted files excluding runtime host state (.env, certs/)
            if command -v rsync >/dev/null 2>&1; then
                rsync -av --exclude='.env' --exclude='certs/' "$TEMP_DIR/extracted/" ./ >/dev/null 2>&1 || true
            else
                cp -r "$TEMP_DIR/extracted/"* ./ 2>/dev/null || true
            fi
            chmod +x deploy.sh update.sh 2>/dev/null || true

            # If update.sh itself was updated, re-execute the new script process
            if [ -n "$SELF_HASH_BEFORE" ] && [ -n "$SELF_HASH_AFTER" ] && [ "$SELF_HASH_BEFORE" != "$SELF_HASH_AFTER" ]; then
                echo "-> Update script was upgraded to the latest version. Re-executing pipeline..."
                rm -rf "$TEMP_DIR"
                exec "$0" --skip-fetch "$@"
            fi
        fi
    else
        echo "Notice: Could not fetch latest release archive. Proceeding with existing local configuration files."
    fi

    # Clean up temp folder
    rm -rf "$TEMP_DIR"
else
    echo "-> Skipping release download (re-executed from updated script)."
fi

# -----------------------------------------------------------------------------
# STAGE 2: Environment Configuration Auditor (.env Sync)
# -----------------------------------------------------------------------------
if [ -f ".env" ] && [ -f ".env.example" ]; then
    echo ""
    echo "[Stage 3/5] Auditing environment configuration (.env)..."
    
    MISSING_KEYS=()
    while IFS= read -r line || [ -n "$line" ]; do
        # Ignore comments and blank lines
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ "$line" =~ ^[[:space:]]*$ ]] && continue
        
        var_name=$(echo "$line" | cut -d '=' -f 1 | xargs)
        [ -z "$var_name" ] && continue
        
        if ! grep -qE "^[[:space:]]*${var_name}[[:space:]]*=" .env; then
            MISSING_KEYS+=("$var_name")
        fi
    done < .env.example

    if [ ${#MISSING_KEYS[@]} -gt 0 ]; then
        echo ""
        echo "==========================================================="
        echo "        DataStrat AI - Configuration Auditor             "
        echo "==========================================================="
        echo "New features have been added to the application!"
        echo "We need a few quick details to configure them for your server."
        echo ""

        for var in "${MISSING_KEYS[@]}"; do
            default_val=$(grep -E "^[[:space:]]*${var}[[:space:]]*=" .env.example | cut -d '=' -f 2- | xargs)

            case "$var" in
                GRAFANA_ADMIN_USER)
                    echo "-----------------------------------------------------------"
                    echo "[ Monitoring Dashboard Setup ]"
                    if [ "$IS_INTERACTIVE" = true ]; then
                        read -p "Please enter the admin username for Grafana [admin]: " user_input
                        val=${user_input:-admin}
                    else
                        val="admin"
                    fi
                    ;;
                GRAFANA_ADMIN_PASSWORD)
                    echo "-----------------------------------------------------------"
                    echo "[ Monitoring Dashboard Security ]"
                    auto_pass=$(random_hex 12)
                    if [ "$IS_INTERACTIVE" = true ]; then
                        read -p "Please enter the admin password for Grafana (press Enter to generate a secure password): " user_input
                        val=${user_input:-$auto_pass}
                    else
                        val="$auto_pass"
                    fi
                    echo "-> Configured Grafana admin password."
                    ;;
                JWT_SECRET_KEY)
                    echo "-----------------------------------------------------------"
                    echo "[ Security - JWT Secret Key ]"
                    auto_secret=$(random_hex 32)
                    if [ "$IS_INTERACTIVE" = true ]; then
                        read -p "Please enter JWT Secret Key (press Enter to auto-generate): " user_input
                        val=${user_input:-$auto_secret}
                    else
                        val="$auto_secret"
                    fi
                    ;;
                CELERY_CONCURRENCY)
                    echo "-----------------------------------------------------------"
                    echo "[ Worker Performance - Ingestion Concurrency ]"
                    echo "Number of parallel documents to process at once."
                    echo "Recommended: 1 for <=4GB RAM (local dev), 2 for 8GB-16GB RAM, 4+ for 32GB+ RAM"
                    if [ "$IS_INTERACTIVE" = true ]; then
                        read -p "Worker Concurrency [${default_val}]: " user_input
                        val=${user_input:-$default_val}
                    else
                        val="$default_val"
                    fi
                    ;;
                CELERY_MAX_TASKS_PER_CHILD)
                    echo "-----------------------------------------------------------"
                    echo "[ Worker Memory Management - Task Lifecycle ]"
                    echo "Number of document tasks a worker handles before recycling memory back to OS."
                    echo "Recommended: 1 for low-RAM dev VMs (prevents OOMs), 10 for standard production"
                    if [ "$IS_INTERACTIVE" = true ]; then
                        read -p "Max Tasks Per Child [${default_val}]: " user_input
                        val=${user_input:-$default_val}
                    else
                        val="$default_val"
                    fi
                    ;;
                LICENSED_FRAMEWORKS)
                    echo "-----------------------------------------------------------"
                    echo "[ Licensed Assessment Frameworks ]"
                    echo "Comma-separated list of frameworks enabled for this installation."
                    echo "Supported: dcam, cdmc (e.g. dcam or dcam,cdmc)"
                    if [ "$IS_INTERACTIVE" = true ]; then
                        read -p "Licensed Frameworks [${default_val}]: " user_input
                        val=${user_input:-$default_val}
                    else
                        val="$default_val"
                    fi
                    ;;
                ALERT_*)
                    # Asked for together, after this loop (configure_alert_recipient).
                    val="$default_val"
                    ;;
                REDIS_PASSWORD|QDRANT_API_KEY)
                    # Never typed: a typed secret shows on screen, and @ : / # in a Redis
                    # password break the URL compose builds. ensure_redis_password and
                    # ensure_qdrant_api_key generate them below.
                    val=""
                    ;;
                QDRANT_URL)
                    # Never asked: deploy.sh sets it for an external Qdrant, https only. An .env
                    # without the line is older than that option and uses the built-in Qdrant.
                    val=""
                    ;;
                *)
                    if [ "$IS_INTERACTIVE" = true ]; then
                        read -p "Setting '${var}' [${default_val}]: " user_input
                        val=${user_input:-$default_val}
                    else
                        val="$default_val"
                    fi
                    ;;
            esac

            append_env "$var" "$val"
            # The name only: some of these values are secrets and this output is often kept in logs.
            echo "-> Saved to .env: ${var}"
        done
        echo ""
        echo "Environment configuration successfully synchronized!"
        echo "==========================================================="
        echo ""
    fi
fi

# Before the stack is recycled: make sure the API can start as production,
# and tell the operator about settings that no longer do what they did.
check_log_retention
warn_plain_http_qdrant
ensure_external_qdrant_key
refresh_tls_server_config
ensure_jwt_secret
ensure_grafana_password
ensure_redis_password
ensure_qdrant_api_key
report_ignored_environment_setting
configure_alert_recipient

# -----------------------------------------------------------------------------
# STAGE 3: Pull Latest Images & Recycle Stack
# -----------------------------------------------------------------------------
echo ""
echo "[Stage 4/5] Reclaiming disk space and pulling latest Docker container images..."
docker image prune -a -f
docker compose -f docker-compose.yml -f docker-compose.prod.yml pull || docker compose pull

echo ""
echo "[Stage 5/5] Recrafting and restarting container stack..."
docker compose -f docker-compose.yml -f docker-compose.prod.yml down || docker compose down
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d || docker compose up -d

echo ""
echo "==========================================================="
echo " Update Complete! Application is running the latest version."
echo "==========================================================="
echo ""
docker compose ps
# Again at the end, where the pull and restart output cannot hide it.
warn_plain_http_qdrant

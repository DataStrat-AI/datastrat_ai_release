#!/bin/bash
# =============================================================================
# DataStrat AI - Interactive Deployment Script
# =============================================================================

echo "==========================================================="
echo "        DataStrat AI - Enterprise Deployment Setup        "
echo "==========================================================="
echo ""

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

# Fail closed: stops the setup rather than writing an empty secret into .env.
# An empty value makes the stack fall back to its built-in default passwords,
# and an empty JWT key stops the API from starting.
require_secret() {
    if [ -z "$1" ]; then
        echo "ERROR: a secret could not be generated. Setup stopped; .env is incomplete, run ./deploy.sh again." >&2
        exit 1
    fi
}

if [ -f ".env" ]; then
    read -p "A .env file already exists. Do you want to overwrite it? (y/N): " overwrite
    if [[ ! $overwrite =~ ^[Yy]$ ]]; then
        echo "Keeping existing .env file. Exiting setup."
        echo "To start the application, run: docker compose up -d"
        exit 0
    fi
fi

# Initialize standard `.env` variables from `.env.example`
# sed keeps a copy of .env, secrets included, as .env.bak on every edit below.
# Remove it however the script ends, not only when it reaches the last line.
trap 'rm -f .env.bak .env.new' EXIT

cp .env.example .env
# Owner-only before the first secret is written, so neither .env nor the
# .env.bak copies sed makes of it are readable by other users meanwhile.
# Fail closed: this script does not stop on errors by itself, so stop here.
if ! chmod 600 .env; then
    echo "ERROR: could not secure .env permissions. Setup stopped before any secret was written." >&2
    exit 1
fi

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

# Outside storage is always written as https: the API and worker refuse plain
# http to any store but the built-in MinIO (DEV-353). The port shows only when
# it is not 443.
storage_endpoint_url() {
    if [ "$2" = "443" ]; then
        echo "https://$1"
    else
        echo "https://$1:$2"
    fi
}

# The recipient check Grafana's start runs (monitoring/grafana/start.sh), so that
# a recipient that cannot be used is reported here, on screen. Values are not printed.
check_alert_recipient() {
    ALERT_WEBHOOK_URL="$1" ALERT_EMAIL_TO="$2" ALERT_SMTP_HOST="$3" sh monitoring/grafana/start.sh --check
}

# --- Log Retention & Alerts ---
echo ""
echo "--- Log Retention & Alerts ---"
read -r -p "How long should the logs be kept? Whole days, minimum 90d [365d]: " log_retention
log_retention=${log_retention:-365d}
if ! sh monitoring/loki/retention.sh "$log_retention" >/dev/null; then
    echo "Setup stopped; run ./deploy.sh again." >&2
    exit 1
fi
set_env LOKI_RETENTION_PERIOD "$log_retention" || exit 1

echo "Alerts are sent when a change is refused or a background task fails."
read -r -p "Alert webhook URL, http(s) (press Enter for none): " alert_webhook
read -r -p "Alert e-mail addresses, comma separated (press Enter for none): " alert_email
set_env ALERT_WEBHOOK_URL "$alert_webhook" || exit 1
set_env ALERT_EMAIL_TO "$alert_email" || exit 1
if [ -n "$alert_email" ]; then
    read -r -p "SMTP server for alert e-mail, host:port: " smtp_host
    read -r -p "SMTP user (press Enter for none): " smtp_user
    read -r -s -p "SMTP password (press Enter for none): " smtp_password
    echo ""
    read -r -p "Sender address for alert e-mail: " smtp_from
    set_env ALERT_SMTP_HOST "$smtp_host" || exit 1
    set_env ALERT_SMTP_USER "$smtp_user" || exit 1
    set_env ALERT_SMTP_PASSWORD "$smtp_password" || exit 1
    set_env ALERT_SMTP_FROM "$smtp_from" || exit 1
fi
if [ -n "$alert_webhook$alert_email" ] && ! check_alert_recipient "$alert_webhook" "$alert_email" "${smtp_host:-}"; then
    echo "WARNING: none of the alert recipients entered can be used: alerts will reach nobody."
    echo "Run ./deploy.sh again, or set ALERT_WEBHOOK_URL or ALERT_EMAIL_TO with ./update.sh."
fi
if [ -z "$alert_webhook" ] && [ -z "$alert_email" ]; then
    echo "No alert recipient is set: alerts will show in Grafana but reach nobody."
    echo "Run ./update.sh later to set ALERT_WEBHOOK_URL or ALERT_EMAIL_TO."
fi

# --- Storage & Database Settings ---
echo ""
echo "--- Infrastructure Setup ---"
echo "You can either use the included local storage containers (Postgres, Redis, Qdrant, MinIO) OR connect to your own managed VPC infrastructure (AWS RDS, S3, etc.)."
read -p "Do you want to use the built-in local storage containers? (Y/n): " use_local_storage

if [[ $use_local_storage =~ ^[Nn]$ ]]; then
    # User is providing external managed services
    echo ""
    echo "[External Managed Infrastructure Mode]"
    
    # 1. Database
    read -p "PostgreSQL Host (e.g. rds.amazonaws.com): " db_host
    read -p "PostgreSQL Port [5432]: " db_port
    db_port=${db_port:-5432}
    read -p "PostgreSQL User [datastrat]: " db_user
    db_user=${db_user:-datastrat}
    read -sp "PostgreSQL Password: " db_pass
    echo ""
    read -p "PostgreSQL Database Name [datastrat]: " db_name
    db_name=${db_name:-datastrat}
    db_url="postgresql://${db_user}:${db_pass}@${db_host}:${db_port}/${db_name}"

    # 2. Redis
    read -p "Redis Host (e.g. cache.amazonaws.com): " redis_host
    read -p "Redis Port [6379]: " redis_port
    redis_port=${redis_port:-6379}
    redis_url="redis://${redis_host}:${redis_port}/0"

    # 3. Qdrant
    # Security boundary: every call carries the API key, so an external Qdrant
    # is reached over HTTPS only; there is no plain-HTTP choice.
    echo "An external Qdrant is reached over HTTPS only, because every call carries its API key."
    read -p "Qdrant Host (e.g. qdrant.your-cloud.com): " qdrant_host
    if ! [[ "$qdrant_host" =~ ^[A-Za-z0-9.-]+$ ]]; then
        echo "ERROR: enter the Qdrant host name only (e.g. qdrant.your-cloud.com), without https://, a port or a path. Setup stopped; run ./deploy.sh again." >&2
        exit 1
    fi
    read -p "Qdrant Port [6333]: " qdrant_port
    qdrant_port=${qdrant_port:-6333}
    qdrant_url="https://${qdrant_host}:${qdrant_port}"
    read -sp "Qdrant API Key (required; the key your Qdrant is configured with): " qdrant_key
    echo ""
    if [ -z "$qdrant_key" ]; then
        echo "ERROR: a Qdrant API key is required. Setup stopped; run ./deploy.sh again." >&2
        exit 1
    fi
    set_env QDRANT_API_KEY "$qdrant_key" || exit 1
    
    # 4. Storage
    echo ""
    echo "[S3-Compatible Object Storage]"
    read -p "Storage Host (e.g. s3.amazonaws.com): " s3_host
    read -p "Storage Port [443]: " s3_port
    s3_port=${s3_port:-443}
    read -p "Storage Access Key: " s3_access
    read -p "Storage Secret Key: " s3_secret
    read -p "Storage Bucket Name: " s3_bucket
    s3_url=$(storage_endpoint_url "$s3_host" "$s3_port")

    # Replace values in .env
    sed -i.bak "s|^DB_HOST=.*|DB_HOST=${db_host}|g" .env
    sed -i.bak "s|^DB_PORT=.*|DB_PORT=${db_port}|g" .env
    sed -i.bak "s|^DB_USER=.*|DB_USER=${db_user}|g" .env
    sed -i.bak "s|^DB_PASS=.*|DB_PASS=${db_pass}|g" .env
    sed -i.bak "s|^DB_NAME=.*|DB_NAME=${db_name}|g" .env
    sed -i.bak "s|^DATABASE_URL=.*|DATABASE_URL=${db_url}|g" .env

    sed -i.bak "s|^REDIS_HOST=.*|REDIS_HOST=${redis_host}|g" .env
    sed -i.bak "s|^REDIS_PORT=.*|REDIS_PORT=${redis_port}|g" .env
    sed -i.bak "s|^REDIS_URL=.*|REDIS_URL=${redis_url}|g" .env

    sed -i.bak "s|^QDRANT_HOST=.*|QDRANT_HOST=${qdrant_host}|g" .env
    sed -i.bak "s|^QDRANT_PORT=.*|QDRANT_PORT=${qdrant_port}|g" .env
    sed -i.bak "s|^QDRANT_URL=.*|QDRANT_URL=${qdrant_url}|g" .env

    sed -i.bak "s|^STORAGE_HOST=.*|STORAGE_HOST=${s3_host}|g" .env
    sed -i.bak "s|^STORAGE_PORT=.*|STORAGE_PORT=${s3_port}|g" .env
    sed -i.bak "s|^STORAGE_ENDPOINT_URL=.*|STORAGE_ENDPOINT_URL=${s3_url}|g" .env
    sed -i.bak "s|^STORAGE_ACCESS_KEY=.*|STORAGE_ACCESS_KEY=${s3_access}|g" .env
    sed -i.bak "s|^STORAGE_SECRET_KEY=.*|STORAGE_SECRET_KEY=${s3_secret}|g" .env
    sed -i.bak "s|^STORAGE_BUCKET_NAME=.*|STORAGE_BUCKET_NAME=${s3_bucket}|g" .env
    
    # We leave COMPOSE_PROFILES empty so local storage containers don't start
    sed -i.bak "s|^COMPOSE_PROFILES=.*|COMPOSE_PROFILES=|g" .env
else
    # User is using local storage
    echo "Using default local storage containers."
    sed -i.bak "s|^COMPOSE_PROFILES=.*|COMPOSE_PROFILES=local-storage|g" .env
fi

# --- Domain & Routing Setup ---
echo ""
echo "--- Domain & Routing Setup ---"
read -p "Enter your main application domain (e.g., app.datastrat.ai or localhost): " app_domain
read -p "Enter your authentication domain for Zitadel (e.g., auth.datastrat.ai or localhost): " auth_domain

# Default to localhost if empty
app_domain=${app_domain:-localhost}
auth_domain=${auth_domain:-localhost}

# Prepare directories
mkdir -p nginx certs
touch nginx/headers.map nginx/ssl.conf

if [ "$app_domain" = "localhost" ]; then
    # Local development — always HTTP, direct ports
    app_url="http://localhost:3000"
    api_url="http://localhost:8000"
    auth_port="8080"
    auth_host="localhost:8080"
    auth_secure="false"
    auth_tls_mode="disabled"
    z_public_url="http://localhost:8080"
    # No custom headers needed for localhost - default to scheme
    echo "map \$http_x_forwarded_proto \$pref_proto { default \$scheme; }" > nginx/headers.map
    echo "" > nginx/ssl.conf
else
    # Production domain — ask about SSL
    echo "Is SSL/HTTPS enabled for this deployment?"
    echo "1) Yes, handled by an External Load Balancer (Cloudflare, AWS ALB, Azure Gateway)"
    echo "2) Yes, handled by This Machine (Nginx)"
    echo "3) No (Plain HTTP)"
    read -p "Select option (1-3): " ssl_mode

    case $ssl_mode in
        1)
            # Mode: External SSL (SSL Offloading)
            app_url="https://${app_domain}"
            api_url="https://${app_domain}"
            auth_port="443"
            auth_host="${auth_domain}"
            auth_secure="true"
            auth_tls_mode="external"
            z_public_url="https://${auth_domain}"
            
            # Force Zitadel to believe it's HTTPS regardless of port 80 traffic
            echo "map \$http_x_forwarded_proto \$pref_proto { default https; }" > nginx/headers.map
            echo "" > nginx/ssl.conf
            echo "Configured for External SSL (Port 80 to VM, HTTPS to User)."
            ;;
        2)
            # Mode: Local SSL (Nginx handles certs)
            app_url="https://${app_domain}"
            api_url="https://${app_domain}"
            auth_port="443"
            auth_host="${auth_domain}"
            auth_secure="true"
            auth_tls_mode="external"
            z_public_url="https://${auth_domain}"

            echo "map \$http_x_forwarded_proto \$pref_proto { default \$scheme; }" > nginx/headers.map
            
            echo "SSL Certificate Selection:"
            echo "1) Generate a Self-Signed Certificate (Quick start)"
            echo "2) Provide paths to existing .crt and .key files"
            read -p "Select option (1-2): " cert_mode

            if [ "$cert_mode" = "1" ]; then
                if command -v openssl >/dev/null 2>&1; then
                    openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
                        -keyout certs/datastrat.key -out certs/datastrat.crt \
                        -subj "/C=US/ST=State/L=City/O=DataStrat/OU=IT/CN=${app_domain}"
                    sed -i.bak "s|^SSL_CERT_PATH=.*|SSL_CERT_PATH=./certs/datastrat.crt|g" .env
                    sed -i.bak "s|^SSL_KEY_PATH=.*|SSL_KEY_PATH=./certs/datastrat.key|g" .env
                    echo "Self-signed certificates generated in ./certs/"
                else
                    echo "Error: openssl not found. Please install it or provide paths to existing certs."
                    exit 1
                fi
            else
                read -p "Enter absolute path to your .crt file: " cert_path
                read -p "Enter absolute path to your .key file: " key_path
                sed -i.bak "s|^SSL_CERT_PATH=.*|SSL_CERT_PATH=${cert_path}|g" .env
                sed -i.bak "s|^SSL_KEY_PATH=.*|SSL_KEY_PATH=${key_path}|g" .env
            fi

            # Populate the SSL server block from template
            if [ -f "nginx/ssl.conf.template" ]; then
                cp nginx/ssl.conf.template nginx/ssl.conf
                # Replace variables in the template
                sed -i.bak "s|\${APP_DOMAIN}|${app_domain}|g" nginx/ssl.conf
                sed -i.bak "s|\${AUTH_DOMAIN}|${auth_domain}|g" nginx/ssl.conf
            else
                echo "Warning: nginx/ssl.conf.template not found. Skipping Port 443 setup."
            fi
            echo "Configured for Local SSL (Port 443 enabled)."
            ;;
        *)
            # Mode: No SSL
            app_url="http://${app_domain}"
            api_url="http://${app_domain}"
            auth_port="80"
            auth_host="${auth_domain}"
            auth_secure="false"
            auth_tls_mode="disabled"
            z_public_url="http://${auth_domain}"
            echo "map \$http_x_forwarded_proto \$pref_proto { default \$scheme; }" > nginx/headers.map
            echo "" > nginx/ssl.conf
            echo "Configured for Plain HTTP (Port 80)."
            ;;
    esac
fi

sed -i.bak "s|^APP_URL=.*|APP_URL=${app_url}|g" .env
sed -i.bak "s|^NEXT_PUBLIC_API_URL=.*|NEXT_PUBLIC_API_URL=${api_url}|g" .env
sed -i.bak "s|^OIDC_CALLBACK_URL=.*|OIDC_CALLBACK_URL=${app_url}/api/v1/auth/oidc/callback|g" .env
sed -i.bak "s|^ZITADEL_PUBLIC_URL=.*|ZITADEL_PUBLIC_URL=${z_public_url}|g" .env
sed -i.bak "s|^ZITADEL_HOST=.*|ZITADEL_HOST=${auth_host}|g" .env

# Update Internal Routing Config
sed -i.bak "s|^AUTH_DOMAIN=.*|AUTH_DOMAIN=${auth_domain}|g" .env
sed -i.bak "s|^AUTH_PORT=.*|AUTH_PORT=${auth_port}|g" .env
sed -i.bak "s|^AUTH_HOST=.*|AUTH_HOST=${auth_host}|g" .env
sed -i.bak "s|^AUTH_SECURE=.*|AUTH_SECURE=${auth_secure}|g" .env
sed -i.bak "s|^AUTH_TLS_MODE=.*|AUTH_TLS_MODE=${auth_tls_mode}|g" .env

# --- Production Security Logic ---
# Calculate Cookie Domain (strip leading subdomains)
# Example: app.datastrat.ai -> .datastrat.ai
cookie_domain=".$(echo $app_domain | rev | cut -d. -f1-2 | rev)"
if [[ "$app_domain" == "localhost" || "$app_domain" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    cookie_domain=""
fi

# Calculate Allowed Origins for CORS
allowed_origins="${app_url}"

# Update .env with calculated security settings
sed -i.bak "s|^COOKIE_DOMAIN=.*|COOKIE_DOMAIN=${cookie_domain}|g" .env
sed -i.bak "s|^ALLOWED_ORIGINS=.*|ALLOWED_ORIGINS=${allowed_origins}|g" .env

# Ensure JWT_SECRET_KEY is stable and secure
current_jwt=$(grep "^JWT_SECRET_KEY=" .env | cut -d= -f2)
if [[ -z "$current_jwt" || "$current_jwt" == "change-me-in-production" ]]; then
    new_jwt=$(random_hex 32)
    require_secret "$new_jwt"
    sed -i.bak "s|^JWT_SECRET_KEY=.*|JWT_SECRET_KEY=${new_jwt}|g" .env
    echo "Generated new secure JWT_SECRET_KEY."
fi

# --- LLM Settings ---
echo ""
echo "--- LLM (Language Model) Setup ---"
echo "Select your preferred LLM provider:"
echo "1) OpenAI (default)"
echo "2) Anthropic"
echo "3) Azure OpenAI"
echo "4) OpenRouter (Recommended for Claude 3.5 on API)"
read -p "Selection (1-4): " llm_choice

llm_provider="openai"
case $llm_choice in
    2) llm_provider="anthropic" ;;
    3) llm_provider="azure" ;;
    4) llm_provider="openrouter" ;;
    *) llm_provider="openai" ;;
esac

read -p "Enter your API Key: " llm_key
read -p "Enter the model name (e.g. gpt-4, claude-3-5-sonnet-20240620, anthropic/claude-3.5-sonnet): " llm_model

sed -i.bak "s|^LLM_PROVIDER=.*|LLM_PROVIDER=${llm_provider}|g" .env
sed -i.bak "s|^LLM_API_KEY=.*|LLM_API_KEY=${llm_key}|g" .env
sed -i.bak "s|^LLM_MODEL=.*|LLM_MODEL=${llm_model}|g" .env

if [ "$llm_provider" = "openrouter" ]; then
    sed -i.bak "s|^LLM_BASE_URL=.*|LLM_BASE_URL=https://openrouter.ai/api/v1|g" .env
fi

if [ "$llm_provider" = "azure" ]; then
    read -p "Enter your Azure OpenAI Endpoint (https://your-resource.openai.azure.com/): " azure_endpoint
    sed -i.bak "s|^AZURE_OPENAI_ENDPOINT=.*|AZURE_OPENAI_ENDPOINT=${azure_endpoint}|g" .env
fi

# --- Zitadel Settings ---
echo ""
echo "--- Identity & Access Setup (Zitadel) ---"
read -p "Generate a secure random Master Key for Zitadel? (Y/n): " gen_zitadel
if [[ ! $gen_zitadel =~ ^[Nn]$ ]]; then
    z_key=$(random_hex 16)   # Zitadel needs exactly 32 characters
    require_secret "$z_key"
    sed -i.bak "s|^ZITADEL_MASTERKEY=.*|ZITADEL_MASTERKEY=${z_key}|g" .env
    echo "Generated Master Key successfully."
fi

# --- Security Secrets Generation ---
echo ""
echo "--- Security Secrets Generation ---"

# JWT Secret Key
read -p "Generate a secure random JWT Secret Key? (Y/n): " gen_jwt
if [[ ! $gen_jwt =~ ^[Nn]$ ]]; then
    jwt_key=$(random_hex 32)
    require_secret "$jwt_key"
    sed -i.bak "s|^JWT_SECRET_KEY=.*|JWT_SECRET_KEY=${jwt_key}|g" .env
    echo "Generated JWT Secret Key successfully."
fi

# Zitadel DB Password
read -p "Generate a secure random Zitadel DB password? (Y/n): " gen_zdb
if [[ ! $gen_zdb =~ ^[Nn]$ ]]; then
    zdb_pass=$(random_hex 16)
    require_secret "$zdb_pass"
    sed -i.bak "s|^ZITADEL_DB_PASSWORD=.*|ZITADEL_DB_PASSWORD=${zdb_pass}|g" .env
    echo "Generated Zitadel DB password successfully."
fi

# Built-in Redis password: Redis refuses every client without it.
redis_pass=$(random_hex 16)
require_secret "$redis_pass"
set_env REDIS_PASSWORD "$redis_pass" || exit 1

# Built-in Qdrant API key: Qdrant refuses every call without it.
if [[ ! $use_local_storage =~ ^[Nn]$ ]]; then
    qdrant_key=$(random_hex 32)
    require_secret "$qdrant_key"
    set_env QDRANT_API_KEY "$qdrant_key" || exit 1
fi

# MinIO / S3 credentials (only when using built-in local storage)
if [[ ! $use_local_storage =~ ^[Nn]$ ]]; then
    # Check if credentials already exist
    existing_access=$(grep "^STORAGE_ACCESS_KEY=" .env | cut -d= -f2)
    existing_secret=$(grep "^STORAGE_SECRET_KEY=" .env | cut -d= -f2)
    
    if [[ -z "$existing_access" || "$existing_access" == "admin" || -z "$existing_secret" || "$existing_secret" == "minioadmin" ]]; then
        read -p "Generate secure MinIO storage credentials? (Y/n): " gen_minio
        if [[ ! $gen_minio =~ ^[Nn]$ ]]; then
            minio_access=$(random_hex 10)
            require_secret "$minio_access"
            minio_secret=$(random_hex 20)
            require_secret "$minio_secret"
            sed -i.bak "s|^STORAGE_ACCESS_KEY=.*|STORAGE_ACCESS_KEY=${minio_access}|g" .env
            sed -i.bak "s|^STORAGE_SECRET_KEY=.*|STORAGE_SECRET_KEY=${minio_secret}|g" .env
            echo "Generated new MinIO credentials successfully."
        fi
        echo "Preserving existing MinIO credentials."
    fi
fi

# --- Grafana Admin Credentials ---
echo ""
echo "--- Monitoring & Observability Setup (Grafana) ---"
read -p "Enter Grafana Admin Username [admin]: " grafana_user
grafana_user=${grafana_user:-admin}
read -p "Enter Grafana Admin Password (press Enter to generate a secure random password): " grafana_pass
# Grafana's start refuses these known defaults (monitoring/grafana/start.sh).
case "$grafana_pass" in
    admin|change-me-in-production)
        echo "That password is a known default and is not accepted; a random one is generated instead."
        grafana_pass=""
        ;;
esac
if [ -z "$grafana_pass" ]; then
    grafana_pass=$(random_hex 12)
    require_secret "$grafana_pass"
    # The value is not shown: this output is often kept in terminal logs.
    echo "Generated a Grafana admin password. It is stored in .env as GRAFANA_ADMIN_PASSWORD."
fi

sed -i.bak "s|^GRAFANA_ADMIN_USER=.*|GRAFANA_ADMIN_USER=${grafana_user}|g" .env
sed -i.bak "s|^GRAFANA_ADMIN_PASSWORD=.*|GRAFANA_ADMIN_PASSWORD=${grafana_pass}|g" .env

# --- Worker & Ingestion Performance ---
echo ""
echo "--- Worker & Ingestion Performance ---"
echo "Configure parallel processing capacity based on your host RAM (e.g. 1 for <=4GB RAM, 2 for 8GB-16GB RAM, 4 for 32GB+ RAM):"
read -p "Celery Worker Concurrency [2]: " celery_conc
celery_conc=${celery_conc:-2}

read -p "Max Tasks Per Child before RAM recycling [10]: " celery_max_tasks
celery_max_tasks=${celery_max_tasks:-10}

sed -i.bak "s|^CELERY_CONCURRENCY=.*|CELERY_CONCURRENCY=${celery_conc}|g" .env
sed -i.bak "s|^CELERY_MAX_TASKS_PER_CHILD=.*|CELERY_MAX_TASKS_PER_CHILD=${celery_max_tasks}|g" .env

# --- Licensed Assessment Frameworks ---
echo ""
echo "--- Licensed Assessment Frameworks ---"
echo "Comma-separated list of frameworks enabled for this installation."
echo "Supported: dcam, cdmc (e.g. dcam or dcam,cdmc)"
read -p "Licensed Frameworks [dcam]: " licensed_frameworks
licensed_frameworks=${licensed_frameworks:-dcam}
set_env LICENSED_FRAMEWORKS "$licensed_frameworks" || exit 1

# Lock down file permissions so only the owner can read/write it
chmod 600 .env

echo ""
echo "==========================================================="
echo "  Setup Complete! Your .env file is ready and secured.    "
echo "==========================================================="
echo ""
echo "To start the application locally (DEVELOPMENT MODE with hot-reload):"
echo "  docker compose -f docker-compose.yml -f docker-compose.dev.yml up -d"
echo ""
echo "To start the application for PRODUCTION (using docker-compose.prod.yml):"
echo "  docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d"
echo ""

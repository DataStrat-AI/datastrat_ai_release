#!/bin/sh
# Grafana's entrypoint. Copies the provisioning files from the repository and
# adds the "ARIA operator" contact point with one integration for each alert
# recipient that is set and valid: ALERT_WEBHOOK_URL, ALERT_EMAIL_TO (which
# needs ALERT_SMTP_HOST).
#
# The recipient values are never written to a file: the contact point names the
# environment variables and Grafana reads them when it provisions.
#
# Without a usable recipient Grafana still starts; the alerts still fire and
# show in Grafana but reach nobody, and this script says so. deploy.sh and
# update.sh say so too. A missing or known admin password stops it (below).
#
# usage: sh start.sh [grafana arguments]
#        sh start.sh --render DIR      (writes the provisioning files only; for the tests)
#        sh start.sh --check           (checks the recipients only; exit 1 when none can be used;
#                                       run by deploy.sh and update.sh so a typo shows on screen)

src="${PROVISIONING_SRC:-/etc/grafana/provisioning-src}"
render_only=false
check_only=false
out="/tmp/grafana-provisioning"
if [ "${1:-}" = "--render" ]; then
    render_only=true
    out="$2"
elif [ "${1:-}" = "--check" ]; then
    check_only=true
fi

warn() {
    echo "WARNING: $1" >&2
}

webhook=false
url="${ALERT_WEBHOOK_URL:-}"
if [ -n "$url" ]; then
    if printf '%s' "$url" | grep -Eq '^https?://[^[:space:][:cntrl:]"'"'"'\\]+$'; then
        webhook=true
    else
        warn "ALERT_WEBHOOK_URL is not a valid http or https address; it is not used."
    fi
fi

email=false
if [ -n "${ALERT_EMAIL_TO:-}" ]; then
    valid=true
    count=0
    for address in $(printf '%s' "$ALERT_EMAIL_TO" | tr ',;' '  '); do
        count=$((count + 1))
        if ! printf '%s' "$address" | grep -Eq '^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$'; then
            valid=false
        fi
    done
    if [ "$valid" != true ] || [ "$count" -eq 0 ]; then
        warn "ALERT_EMAIL_TO is not a list of e-mail addresses; it is not used."
    elif [ -z "${ALERT_SMTP_HOST:-}" ]; then
        warn "ALERT_EMAIL_TO is set but ALERT_SMTP_HOST is not, so no e-mail can be sent; it is not used."
    else
        email=true
        export GF_SMTP_ENABLED=true
        export GF_SMTP_HOST="$ALERT_SMTP_HOST"
        export GF_SMTP_USER="${ALERT_SMTP_USER:-}"
        export GF_SMTP_PASSWORD="${ALERT_SMTP_PASSWORD:-}"
        if [ -n "${ALERT_SMTP_FROM:-}" ]; then
            export GF_SMTP_FROM_ADDRESS="$ALERT_SMTP_FROM"
        fi
    fi
fi

if [ "$check_only" = true ]; then
    [ "$webhook" = true ] || [ "$email" = true ]
    exit $?
fi

rm -rf "$out"
mkdir -p "$out"
cp -R "$src"/. "$out"/
mkdir -p "$out/alerting"

# Grafana keeps a provisioned integration in its database after the file stops
# naming it, so an integration that is not wanted now is deleted explicitly:
# otherwise alerts would keep going to a recipient the operator removed.
unused=""
[ "$webhook" = true ] || unused="$unused aria-operator-webhook"
[ "$email" = true ] || unused="$unused aria-operator-email"

{
    echo "apiVersion: 1"
    if [ -n "$unused" ]; then
        echo "deleteContactPoints:"
        for uid in $unused; do
            echo "  - orgId: 1"
            echo "    uid: $uid"
        done
    fi
} > "$out/alerting/contact-points.yml"

if [ "$webhook" = true ] || [ "$email" = true ]; then
    {
        echo "contactPoints:"
        echo "  - orgId: 1"
        echo "    name: ARIA operator"
        echo "    receivers:"
        if [ "$webhook" = true ]; then
            echo "      - uid: aria-operator-webhook"
            echo "        type: webhook"
            echo "        settings:"
            echo '          url: $ALERT_WEBHOOK_URL'
            echo "          httpMethod: POST"
        fi
        if [ "$email" = true ]; then
            echo "      - uid: aria-operator-email"
            echo "        type: email"
            echo "        settings:"
            echo '          addresses: $ALERT_EMAIL_TO'
            echo "          singleEmail: true"
        fi
    } >> "$out/alerting/contact-points.yml"
else
    # A notification policy naming a contact point that does not exist stops
    # Grafana: the policy goes back to Grafana's default instead.
    rm -f "$out/alerting/policies.yml"
    echo "resetPolicies:" >> "$out/alerting/contact-points.yml"
    echo "  - 1" >> "$out/alerting/contact-points.yml"
    warn "No alert recipient is set (ALERT_WEBHOOK_URL or ALERT_EMAIL_TO with ALERT_SMTP_HOST). Alerts show in Grafana but reach nobody. Run update.sh to set one."
fi

if [ "$render_only" = true ]; then
    exit 0
fi

# Security boundary: never serve with a missing or publicly known admin password.
case "${GF_SECURITY_ADMIN_PASSWORD:-}" in
    ""|admin|change-me-in-production)
        echo "ERROR: GRAFANA_ADMIN_PASSWORD in .env is missing or a known default, so Grafana is not started. Run ./update.sh to generate one." >&2
        exit 1
        ;;
esac
# Grafana reads the admin password from the environment only when it creates
# its database. On an existing volume it is set again here, so the password in
# .env is the one that works, also after it replaced a known default. Fail
# closed: if it cannot be set, the stored password is unknown.
if [ -f "${GF_PATHS_DATA:-/var/lib/grafana}/grafana.db" ]; then
    if ! printf '%s\n' "$GF_SECURITY_ADMIN_PASSWORD" | grafana cli \
            --homepath "${GF_PATHS_HOME:-/usr/share/grafana}" --config "${GF_PATHS_CONFIG:-/etc/grafana/grafana.ini}" \
            admin reset-admin-password --password-from-stdin >/dev/null 2>&1; then
        echo "ERROR: the Grafana admin password could not be set from GRAFANA_ADMIN_PASSWORD, so Grafana is not started." >&2
        exit 1
    fi
fi

export GF_PATHS_PROVISIONING="$out"
exec /run.sh "$@"

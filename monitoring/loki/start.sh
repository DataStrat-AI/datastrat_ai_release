#!/bin/sh
# Loki's entrypoint: refuses to start on a retention the check refuses, so no
# setting can make Loki keep logs for less than 90 days. LOKI_BIN and
# RETENTION_CHECK exist for the tests only.

check="${RETENTION_CHECK:-/etc/loki/retention.sh}"
loki="${LOKI_BIN:-/usr/bin/loki}"

if ! period=$(sh "$check" "${LOKI_RETENTION_PERIOD:-}"); then
    echo "Loki was not started." >&2
    exit 1
fi
export LOKI_RETENTION_PERIOD="$period"
echo "Loki keeps logs for ${period}."
exec "$loki" "$@" -config.expand-env=true

#!/bin/sh
# usage: sh retention.sh [period]
# Checks a LOKI_RETENTION_PERIOD value and prints it in hours (for example
# 8760h). An empty or missing value means 365d. Exits 1, printing nothing on
# stdout, for any value that is not a whole number of days (d), weeks (w) or
# hours (h), or that is shorter than 90 days. Loki's start, deploy.sh and
# update.sh all run this one check.

value="${1:-365d}"

refuse() {
    echo "ERROR: LOKI_RETENTION_PERIOD $1. Use a whole number of days such as 365d (the default); the minimum is 90d." >&2
    exit 1
}

# At most 6 digits: larger numbers would overflow the shell's arithmetic.
case "$value" in
    *[!0-9dwh]* | [!0-9]* ) refuse "is not a valid period" ;;
esac
number="${value%[dwh]}"
unit="${value#"$number"}"
case "$number" in
    "" | *[!0-9]* ) refuse "is not a valid period" ;;
esac
case "$unit" in
    d | w | h ) ;;
    * ) refuse "is not a valid period" ;;
esac
if [ "${#number}" -gt 6 ]; then
    refuse "is not a valid period"
fi
number=$(printf '%s' "$number" | sed 's/^0*//')
number="${number:-0}"

case "$unit" in
    d ) hours=$((number * 24)) ;;
    w ) hours=$((number * 168)) ;;
    h ) hours=$number ;;
esac

# SOC 2 CC7.2 floor (Khizar, DEV-358): logs are kept at least 90 days (2160h),
# so a typo or a short value can never shorten the audit trail.
if [ "$hours" -lt 2160 ]; then
    refuse "is shorter than 90 days"
fi

echo "${hours}h"

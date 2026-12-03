#!/bin/sh
set -eu

# A provider can inject the public CA as a multiline environment value, or mount
# a file and set SUPABASE_DB_SSL_ROOT_CERT. No database credentials enter images.
if [ -n "${SUPABASE_DB_SSL_ROOT_CERT_PEM:-}" ]; then
  umask 077
  certificate_file=$(mktemp /tmp/teamflow-ca.XXXXXX)
  printf '%s\n' "$SUPABASE_DB_SSL_ROOT_CERT_PEM" > "$certificate_file"
  export SUPABASE_DB_SSL_ROOT_CERT="$certificate_file"
  unset SUPABASE_DB_SSL_ROOT_CERT_PEM
fi

if [ -z "${SUPABASE_DB_SSL_ROOT_CERT:-}" ] || [ ! -r "$SUPABASE_DB_SSL_ROOT_CERT" ]; then
  echo 'Supply the Supabase CA through SUPABASE_DB_SSL_ROOT_CERT_PEM or a readable SUPABASE_DB_SSL_ROOT_CERT file.' >&2
  exit 1
fi

exec java -jar /app/app.jar

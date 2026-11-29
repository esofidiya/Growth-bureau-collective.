#!/usr/bin/env bash
# Runs the schema + RLS tests against a local PostgreSQL (see supabase/README.md).
# Usage: PGHOST=/srv/pgt PGPORT=5499 PGUSER=postgres supabase/tests/run.sh
set -euo pipefail
cd "$(dirname "$0")/.."
psql -q -d postgres -c 'drop database if exists gbc_test' -c 'create database gbc_test'
psql -q -d gbc_test -v ON_ERROR_STOP=1 -f tests/supabase_stub.sql
for f in migrations/*.sql; do psql -q -d gbc_test -v ON_ERROR_STOP=1 -f "$f"; done
psql -q -d gbc_test -v ON_ERROR_STOP=1 -f tests/rls_tests.sql 2>&1 | sed 's/^psql:[^ ]* //'

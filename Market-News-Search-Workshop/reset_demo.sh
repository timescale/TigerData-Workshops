#!/usr/bin/env bash
#
# reset_demo.sh: rebuild the Market News Search tables from scratch.
#
# Orchestration only. It runs the SQL steps in order with psql; 01_load.sql
# streams the two data files from S3. It computes no data: the files hold
# every sentence and embedding, and all the rest is SQL.
#
#   ./reset_demo.sh              rebuild (asks before it starts)
#   ./reset_demo.sh --yes        rebuild without asking
#   ./reset_demo.sh --teardown   drop the sec8k_* tables and display functions
#   ./reset_demo.sh --help
#
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
# A workshop-local .env wins; otherwise the one at the repo root, shared by
# every workshop.
if [ -f "$SCRIPT_DIR/.env" ]; then ENV_FILE="$SCRIPT_DIR/.env"; else ENV_FILE="$REPO_ROOT/.env"; fi


ASSUME_YES="no"
TEARDOWN="no"

if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_BLUE=$'\033[36m'
else
  C_RESET=""; C_BOLD=""; C_RED=""; C_GREEN=""; C_BLUE=""
fi
say()   { printf '%s\n' "$*"; }
head1() { printf '\n%s%s%s\n' "$C_BOLD$C_BLUE" "$*" "$C_RESET"; }
ok()    { printf '%s%s%s\n' "$C_GREEN" "$*" "$C_RESET"; }
die()   { printf '%s%s%s\n' "$C_RED" "$*" "$C_RESET" >&2; exit 1; }

usage() {
  cat <<'EOF'
reset_demo.sh: rebuild the Market News Search tables

USAGE
  ./reset_demo.sh [options]

OPTIONS
  --teardown   Drop sec8k_sentences, sec8k_queries and the sec8k_* display
               functions, and nothing else. The extensions stay, because other
               workshops on the same database may use them. Does not rebuild.
  --yes, -y    Do not ask for confirmation.
  --help, -h   Show this.

DATA
  01_load.sql streams two files (about 37 MB) from S3 with curl and gzip.
  Nothing is saved to disk.

ENVIRONMENT
  Read from ./.env if present, otherwise ../.env (the repo root). Either the
  PG* variables:
      PGHOST PGPORT PGDATABASE PGUSER PGPASSWORD PGSSLMODE
  or one connection string:
      TIMESCALE_SERVICE_URL=postgres://user:pw@host:port/db?sslmode=require
  If neither file exists, the PG* variables already set in your shell are
  used, which is how the README's Docker setup runs it.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --teardown) TEARDOWN="yes"; shift ;;
    -y|--yes)   ASSUME_YES="yes"; shift ;;
    -h|--help)  usage; exit 0 ;;
    *)          die "Unknown option: $1  (try --help)" ;;
  esac
done

for tool in psql curl gzip; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool not found on PATH."
done

if [ -f "$ENV_FILE" ]; then
  set -a
  # shellcheck disable=SC1090
  . "$ENV_FILE"
  set +a
  ENV_SOURCE="$ENV_FILE"
else
  ENV_SOURCE="the shell environment"
fi

CONNINFO=""
if [ -n "${PGHOST:-}" ]; then
  : # psql reads the PG* variables itself
elif [ -n "${TIMESCALE_SERVICE_URL:-}" ]; then
  CONNINFO="$TIMESCALE_SERVICE_URL"
else
  die "No connection settings: set PGHOST (and PGPORT, PGUSER, PGPASSWORD, PGDATABASE)
or TIMESCALE_SERVICE_URL, in $REPO_ROOT/.env or in your shell."
fi
psql_run() { if [ -n "$CONNINFO" ]; then psql "$CONNINFO" "$@"; else psql "$@"; fi; }
psql_val() { psql_run -X -tA -v ON_ERROR_STOP=1 -c "$1"; }

head1 "Target"
say "  settings from : $ENV_SOURCE"
SERVER="$(psql_val "SELECT current_database() || ' on PostgreSQL ' || current_setting('server_version')" 2>/dev/null)" \
  || die "Could not connect. Check the connection settings."
ok "  connected     : $SERVER"

confirm() {
  [ "$ASSUME_YES" = "yes" ] && return 0
  printf '\n%s [y/N] ' "$1"
  read -r reply
  case "$reply" in y|Y|yes|YES) ;; *) say "Aborted."; exit 1 ;; esac
}

if [ "$TEARDOWN" = "yes" ]; then
  confirm "Drop the sec8k_* tables and display functions in $SERVER?"
  # The reset block of 01_load.sql is the one list of what these files create.
  sed -n '/^-- ## Reset/,/^-- ## Extensions/p' "$SCRIPT_DIR/01_load.sql" | grep -E '^DROP ' \
    | psql_run -X -q -v ON_ERROR_STOP=1 >/dev/null
  ok "  dropped sec8k_sentences, sec8k_queries, sec8k_preview() and sec8k_highlight()"
  exit 0
fi

head1 "Preflight"
PGNUM="$(psql_val "SELECT current_setting('server_version_num')")"
[ "$PGNUM" -ge 180000 ] || die "PostgreSQL 18 or newer is required (pg_vectorsearch)."
MISSING="$(psql_val "SELECT string_agg(e, ', ') FROM unnest(ARRAY['vector','pg_textsearch','pg_vectorsearch']) e
                      WHERE NOT EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = e)")"
[ -z "$MISSING" ] || die "Not available on this server: $MISSING"
ok "  PostgreSQL 18+, with vector, pg_textsearch and pg_vectorsearch available"

confirm "This drops and rebuilds the sec8k_* tables in $SERVER. Continue?"

# psql -f below names the SQL files relative to this directory.
cd "$SCRIPT_DIR"

head1 "SQL steps"
LOG_DIR="$(mktemp -d)"
trap 'rm -rf "$LOG_DIR"' EXIT
START=$(date +%s)
for step in 01_load 02_keyword_search 03_semantic_search 04_hybrid_search; do
  printf '  %-24s' "$step.sql"
  if psql_run -X -q -v ON_ERROR_STOP=1 -f "$step.sql" >"$LOG_DIR/$step.log" 2>&1; then
    ok "ok"
  else
    printf '%sFAILED%s\n' "$C_RED" "$C_RESET"; sed 's/^/      /' "$LOG_DIR/$step.log" >&2; exit 1
  fi
done

head1 "Verification"
psql_run -X -v ON_ERROR_STOP=1 -c "
SELECT (SELECT count(*) FROM sec8k_sentences) AS sentences,
       (SELECT count(*) FROM sec8k_queries)   AS queries,
       (SELECT string_agg(indexrelid::regclass::text, ', ' ORDER BY 1) FROM pg_index
         WHERE indrelid = 'sec8k_sentences'::regclass AND NOT indisunique) AS search_indexes"

ok "Done in $(( $(date +%s) - START ))s. Start reading at 01_load.sql, or follow the README."

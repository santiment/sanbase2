#!/bin/bash
# Fail fast on errors, undefined vars, and pipeline failures
set -euo pipefail

RECREATE_DB=false
TRACE_ARGS=()
PARTITIONS=""

for arg in "$@"; do
  if [ "$arg" = "--recreate-db" ]; then
    RECREATE_DB=true
  elif [ "$arg" = "--trace" ]; then
    # --trace forces --max-cases 1, so every test in the partition runs serially
    TRACE_ARGS=(--trace)
  elif [ -z "$PARTITIONS" ]; then
    PARTITIONS="$arg"
  fi
done

PARTITIONS=${PARTITIONS:-4}
FAILURES_DIR="_build/test/failures"

# Validate PARTITIONS is a positive integer
if ! [[ "$PARTITIONS" =~ ^[0-9]+$ ]] || [ "$PARTITIONS" -lt 1 ]; then
  echo "Usage: $0 [PARTITIONS] [--recreate-db] [--trace]" >&2
  echo "PARTITIONS must be a positive integer (default: 4)" >&2
  exit 1
fi

# --- Safety: never touch a non-local database -------------------------------
# These tests insert, delete, drop and recreate databases. Refuse to run unless
# every place a database host can come from points at this machine.

refuse() {
  echo "REFUSING TO RUN: $1" >&2
  echo "test_parallel.sh only runs against a local Postgres (localhost/127.0.0.1)." >&2
  exit 1
}

is_local_host() {
  case "$1" in
  "" | localhost | 127.0.0.1 | ::1 | "[::1]") return 0 ;;
  *) return 1 ;;
  esac
}

# Host part of a postgres/ecto URL: scheme://user:pass@HOST:port/db
url_host() {
  local rest
  rest=$(echo "$1" | sed -E 's#^[a-z]+://##; s#^[^@/]*@##')
  case "$rest" in
  \[*) echo "$rest" | sed -E 's#^(\[[^]]*\]).*#\1#' ;;
  *) echo "$rest" | sed -E 's#[:/?].*$##' ;;
  esac
}

check_database_url() {
  local source=$1 url=$2
  [ -z "$url" ] && return 0
  local host
  host=$(url_host "$url")
  is_local_host "$host" || refuse "DATABASE_URL from $source points at '$host'"
}

# 1. MIX_ENV: the tests and the --recreate-db tasks must run in the test env
if [ -n "${MIX_ENV:-}" ] && [ "$MIX_ENV" != "test" ]; then
  refuse "MIX_ENV is '$MIX_ENV'"
fi

# 2. DATABASE_URL: Sanbase.Repo uses it in the test env too, and the `mix test`
#    alias loads it from .env and .env.test (Sanbase.EnvConfigLoader)
check_database_url "the environment" "${DATABASE_URL:-}"
for file in .env .env.test; do
  if [ -f "$file" ]; then
    url=$(grep -E '^[[:space:]]*DATABASE_URL=' "$file" | tail -1 | sed -E 's/^[^=]*=//; s/^"//; s/"$//' || true)
    check_database_url "$file" "$url"
  fi
done

# 3. The Repo config the tests will use (catches config/test.secret.exs). `mix run
#    --no-start` evaluates the config without starting the app or connecting.
repo_hosts=$(MIX_ENV=test mix run --no-start -e '
  config = Application.get_env(:sanbase, Sanbase.Repo, [])
  url_host = if url = config[:url], do: URI.parse(url).host
  IO.puts("REPO_HOSTS:#{config[:hostname]}|#{url_host}")
' 2>/dev/null | grep '^REPO_HOSTS:' | sed 's/^REPO_HOSTS://') ||
  refuse "could not read the Sanbase.Repo config"
for host in ${repo_hosts//|/ }; do
  is_local_host "$host" || refuse "Sanbase.Repo config points at '$host'"
done

# SECONDS is a bash built-in that auto-increments; assigning 0 resets the timer
SECONDS=0

echo "==> Running tests with $PARTITIONS partitions"

rm -rf "$FAILURES_DIR"

# Optionally recreate partition DBs from the latest structure.sql.
# The `mix test` alias uses `ecto.load --skip-if-loaded` which won't reload
# the schema if the DB already exists from a previous run. Use --recreate-db
# after migrations or schema changes to ensure all partitions are up to date.
# NOTE: Do not pass `-r Sanbase.Repo` — the mix aliases already include it,
# and duplicating it causes double execution (structure loads twice and fails).
if [ "$RECREATE_DB" = true ]; then
  echo "==> Recreating test databases for $PARTITIONS partitions"
  for i in $(seq 1 "$PARTITIONS"); do
    echo "  Setting up partition $i database..."
    # --force-drop closes other connections first (DROP DATABASE ... WITH (FORCE)).
    # A failed drop must stop the script: ecto.create would then reuse the old
    # database and the schema load fails with "type ... already exists".
    # Dropping a database that does not exist succeeds.
    MIX_ENV=test MIX_TEST_PARTITION=$i mix ecto.drop --quiet --force-drop
    MIX_ENV=test MIX_TEST_PARTITION=$i mix ecto.create --quiet
    MIX_ENV=test MIX_TEST_PARTITION=$i mix ecto.load --force --quiet
  done
fi

echo "==> Running $PARTITIONS test partitions in parallel"

# Run each partition in parallel; subshell + pipefail so wait gets pipeline status
pids=()
for i in $(seq 1 "$PARTITIONS"); do
  (
    set -euo pipefail
    MIX_TEST_PARTITION=$i mix test --partitions "$PARTITIONS" \
      --formatter Sanbase.FailedTestFormatter \
      --formatter ExUnit.CLIFormatter \
      ${TRACE_ARGS[@]+"${TRACE_ARGS[@]}"} \
      2>&1 | sed "s/^/[partition $i] /"
  ) &
  pids+=($!)
done

# Capture any partition failure; || prevents set -e from exiting early
exit_code=0
for pid in "${pids[@]}"; do
  wait "$pid" || exit_code=1
done

echo ""
echo "========================================"
echo "  Combined results from all partitions"
echo "========================================"

if ls "$FAILURES_DIR"/partition_*.txt 1>/dev/null 2>&1; then
  error_tests=()
  exit_tests=()
  invalid_tests=()

  # || [[ -n "${kind:-}" ]] handles files without trailing newline (read returns false at EOF)
  for f in "$FAILURES_DIR"/partition_*.txt; do
    while IFS=$'\t' read -r kind test_id || [[ -n "${kind:-}" ]]; do
      case "$kind" in
      error) error_tests+=("$test_id") ;;
      exit) exit_tests+=("$test_id") ;;
      invalid) invalid_tests+=("$test_id") ;;
      esac
    done <"$f"
  done

  RED='\033[0;31m'
  YELLOW='\033[0;33m'
  NC='\033[0m'

  total=$((${#error_tests[@]} + ${#exit_tests[@]} + ${#invalid_tests[@]}))
  echo -e "${RED}$total failing test(s) across all partitions:${NC}"

  if [ ${#error_tests[@]} -gt 0 ]; then
    echo -e "\n${RED}Error tests (${#error_tests[@]}):${NC}"
    for t in "${error_tests[@]}"; do echo "  $t"; done
  fi

  if [ ${#exit_tests[@]} -gt 0 ]; then
    echo -e "\n${YELLOW}Exit tests (${#exit_tests[@]}):${NC}"
    for t in "${exit_tests[@]}"; do echo "  $t"; done
  fi

  if [ ${#invalid_tests[@]} -gt 0 ]; then
    echo -e "\n${YELLOW}Invalid tests (${#invalid_tests[@]}):${NC}"
    for t in "${invalid_tests[@]}"; do echo "  $t"; done
  fi

  echo ""
  echo "Re-run all failing tests with:"
  # ${a[@]+"${a[@]}"}: /bin/bash on macOS (3.2) treats an empty array as unbound
  # under `set -u`
  all_tests=(
    ${error_tests[@]+"${error_tests[@]}"}
    ${exit_tests[@]+"${exit_tests[@]}"}
    ${invalid_tests[@]+"${invalid_tests[@]}"}
  )
  # printf %q safely escapes test names with spaces or special chars for copy-paste
  printf '  mix test'
  printf ' %q' "${all_tests[@]}"
  echo
else
  echo -e "\033[0;32mAll $PARTITIONS partitions passed!\033[0m"
fi

elapsed=$SECONDS
mins=$((elapsed / 60))
secs=$((elapsed % 60))
echo ""
echo "Total time: ${mins}m ${secs}s"

exit $exit_code

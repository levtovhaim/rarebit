# shellcheck shell=bash
# Throwaway Postgres containers for the validator's tests. Sourced by the Makefile
# (validator-integration) and by image-smoke.sh, so both start it the same way.
#
#   pg_start <name> <image> [network]
#
# Starts a container with a random password and waits until it accepts TCP connections. With a
# network, other containers reach it as <name>:5432; without one, it's published on a random
# loopback port (pg_port prints it). Sets PG_PASSWORD. Removing the container is the caller's
# job (docker rm -fv <name>, usually in a trap: -v removes the anonymous volume the image
# declares for its data, which `docker rm -f` alone leaves behind).

pg_start() {
  local name="$1" image="$2" network="${3:-}"
  PG_PASSWORD="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  # The password goes by name (-e VAR), so it stays out of docker's command line.
  local args=(-d --name "$name" -e POSTGRES_PASSWORD)
  if [ -n "$network" ]; then
    args+=(--network "$network")
  else
    args+=(-p 127.0.0.1::5432)
  fi
  POSTGRES_PASSWORD="$PG_PASSWORD" docker run "${args[@]}" "$image" >/dev/null
  # TCP, not the socket: during its first start the image runs a socket-only server, then restarts.
  for _ in $(seq 60); do
    docker exec "$name" pg_isready -q -h 127.0.0.1 -U postgres && return 0
    sleep 1
  done
  echo "Postgres didn't start" >&2
  return 1
}

pg_port() {
  docker port "$1" 5432/tcp | head -n1 | sed 's/.*://'
}

#   pg_roles <name>
#
# Makes the roles the validator runs as, the same as each environment's Postgres has them (ADR 0155): app, the
# owner of the database app (migrate connects as it), and validator, a plain login role (serve). Sets
# PG_APP_PASSWORD and PG_VALIDATOR_PASSWORD; like PG_PASSWORD, they go to the container by name.
pg_roles() {
  local name="$1"
  PG_APP_PASSWORD="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  PG_VALIDATOR_PASSWORD="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  # shellcheck disable=SC2016 # the container's shell expands these, from its environment
  APP_PW="$PG_APP_PASSWORD" VALIDATOR_PW="$PG_VALIDATOR_PASSWORD" docker exec -i -e APP_PW -e VALIDATOR_PW "$name" \
    sh -c 'psql -q --no-psqlrc -v ON_ERROR_STOP=1 -U postgres -d postgres -v app_pw="$APP_PW" -v validator_pw="$VALIDATOR_PW"' <<'SQL'
CREATE ROLE app LOGIN PASSWORD :'app_pw';
CREATE DATABASE app OWNER app;
CREATE ROLE validator LOGIN PASSWORD :'validator_pw';
SQL
}

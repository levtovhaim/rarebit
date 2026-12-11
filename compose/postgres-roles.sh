#!/usr/bin/env bash
# The local stack's roles, the same as in the cluster (ADR 0155): app owns the database app, and only migrate
# connects as it; validator can only log in, and migrate grants it read access to the tables. The postgres image
# runs this once, when it creates the database (/docker-entrypoint-initdb.d), as the superuser over its socket.
# The passwords come from compose/.env, which make up writes; an empty one stops the database's start. The image
# sources a file that isn't executable, so this sets no shell options: an error (psql's status, a missing password)
# ends the image's start. psql reads the passwords from its environment (\getenv), never from its command line,
# which any user of the host can read while it runs.
: "${RAREBIT_PG_APP_PASSWORD:?is empty: make down, then make up}" "${RAREBIT_PG_VALIDATOR_PASSWORD:?is empty: make down, then make up}"
psql --no-psqlrc --set ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres <<'SQL'
\getenv app_password RAREBIT_PG_APP_PASSWORD
\getenv validator_password RAREBIT_PG_VALIDATOR_PASSWORD
CREATE ROLE app LOGIN PASSWORD :'app_password';
CREATE DATABASE app OWNER app;
CREATE ROLE validator LOGIN PASSWORD :'validator_password';
SQL

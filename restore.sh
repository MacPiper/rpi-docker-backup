#!/bin/sh
# Run a restore command of docker-backup.sh in a one-off container with the configuration of
# docker-compose.yml and .env (the root fs of the host mounted read-write), e.g.
#   ./restore.sh list
#   ./restore.sh restore-dir /home/pi/app
#   ./restore.sh browse
# Run "./restore.sh help" for all commands and options.
cd "$(dirname "$0")" || exit 1
case "$1" in
	browse) service=browse ;;
	*) service=restore ;;
esac
exec docker compose run --rm "$service" /bin/docker-backup.sh "$@"

# Status
[![CI](https://github.com/MacPiper/rpi-docker-backup/actions/workflows/ci.yml/badge.svg)](https://github.com/MacPiper/rpi-docker-backup/actions/workflows/ci.yml)

Fork of [napnap75/rpi-docker-backup](https://github.com/napnap75/rpi-docker-backup).

# Content
This image is based on the official [Alpine Linux image](https://hub.docker.com/_/alpine) and runs on every architecture Alpine supports (e.g. Raspberry Pi / ARM and x86_64).

This image contains :
- [Restic](https://restic.net/) (installed from the Alpine package repository).

This image runs a backup every day (at the time set in `BACKUP_TIME`, or at a random time between midnight and 7 AM chosen at container start) on all the containers running on the host. For each container, the script will backup the following parts (depending on the container labels) :
- The directories specified by the label `napnap75.backup.dirs`
- The databases specified by the label `napnap75.backup.databases` (must be a MySQL/MariaDB database)
- The volumes specified by the label `napnap75.backup.volumes`

After each backup run, old snapshots are removed with `restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 75 --prune`.

# Build
There is no published image for this fork, build it yourself (on the machine where it shall run, or with `docker buildx build --platform ...` for another architecture) :
```
docker build --pull -t rpi-docker-backup .
```
Or use the provided `docker-compose.yml` together with a `.env` file (see `sample.env`) : `docker compose build --pull && docker compose up -d` (or `make update`).

Always build with `--pull`: restic is installed from the Alpine package repository, without `--pull` an outdated cached `alpine:latest` image would be used and could install an older restic version. Check the version with `docker exec %NAME_OF_YOUR_CONTAINER% restic version` before and after an update.

# Usage (installation)
## Common rules
1. Map the root directory of your host with the `/root_fs` folder in the container (this will allow the script to access the files to backup).
2. Map the Docker socket inside the container (this will allow the script to discover automatically the containers and list the things to backup).
3. Set the password used by Restic to protect the repository, either:
   - the `RESTIC_PASSWORD` environment variable to the password itself, or
   - the `RESTIC_PASSWORD_FILE` environment variable to the name of a file containing the password. I advise to make this file available through Docker secrets (see the compose example below).
4. Set the `RESTIC_REPOSITORY` environment variable to the description of the repository (see below).

## Local backup
5. Map the directory where you want to store your backups in the container.
6. Set `RESTIC_REPOSITORY` environment variable to the path (inside the container) of this directory.

## SFTP backup
5. Set the `RESTIC_REPOSITORY` environment variable to the form `sftp:%USERNAME_ON_THE_REMOTE_HOST%@%NAME_OF_THE_REMOTE_HOST%:%DIRECTORY_WHERE_TO_BACKUP_ON_THE_REMOTE_HOST%`.
6. Set the `SFTP_HOST` environment variable to the name of the remote host (the same name as in `RESTIC_REPOSITORY`, it is used for the SSH configuration).
7. Set the `SFTP_KEY_FILE` environment variable to the name of a file (inside the container) containing the SSH key that will be used to connect to the remote host. I advise to make this key available through Docker secrets (see the compose example below).
8. If it's not 22, set the `SFTP_PORT` environment variable to the SSH port number on the remote host.

Note : the SSH host key of the remote host is not verified (`StrictHostKeyChecking no`).

## S3 backup
5. Set the `RESTIC_REPOSITORY` environment variable to the form `s3:%URL_OF_YOUR_S3_BUCKET%`. Create the bucket before (restic retries for up to 15 minutes if it does not exist; an empty bucket is initialised automatically).
6. Set the `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` variables to your access and secret key (these values could be the absolute path of a file inside the container containing the secret, especially to use with Docker secrets).

## Optional settings
- `BACKUP_TIME` : daily start time of the backup in the format `HH:MM` (in the time zone `TZ`), e.g. `BACKUP_TIME=02:30`. If not set (or invalid), a random time between 0:00 and 7:00 is chosen at container start (useful if several hosts backup to the same repository).
- `TZ` : time zone used for the backup schedule and the log output, e.g. `TZ=Europe/Berlin`.
- `NO_CHECK=true` : skip the `restic check` of the repository at container start.

# Usage (telling what to backup)
On your other containers (because the Docker socket is mounted on the backup container, the script will be able to read it directly), add the following labels to tell what to backup. Multiple values are separated by **spaces** (so paths and names must not contain spaces) :
- `napnap75.backup.dirs=%DIRECTORY_ON_THE_HOST% %ANOTHER_DIRECTORY%` to backup directories from the Docker host
- `napnap75.backup.databases=%DATABASE_NAME% %ANOTHER_DATABASE%` to backup MySQL/MariaDB databases. The dump runs inside the database container as `root` with `mariadb-dump` (or `mysqldump` if not available), the root password is taken from the container's environment variables `MARIADB_ROOT_PASSWORD`, `MYSQL_ROOT_PASSWORD` or their `_FILE` variants (as used by the official images), otherwise root must have no password on localhost. The dump is stored as `/%CONTAINER_NAME%—%DATABASE_NAME%.sql.gz` in the snapshot. Tested with MariaDB 10.11, LTS and latest and MySQL 8.4 and latest.
- `napnap75.backup.volumes=%VOLUME_NAME% %ANOTHER_VOLUME%` to backup Docker volumes (local driver). For a container started by Docker Compose, the volume name as written in the compose file is enough (the compose project prefix, e.g. `myproject_data` for `data`, is added automatically if needed). The data is backed up from the volume's directory on the host (e.g. `/root_fs/var/lib/docker/volumes/%VOLUME_NAME%/_data` in the snapshot).

# Usage (additional functionalities)
- If the script shall stop the container during backup, add the label `napnap75.backup.stopstart` to the container (it is stopped once for all its directories and volumes, databases are dumped while it is running). Otherwise it will remain running during backup, in case of
  modifications during the backup it may be unusable.
- The script is able to post a message to a Slack webhook when a backup is finished or failed. Add the `SLACK_URL` environment variable with the URL of your Slack webhook.
- The script is able to store the results of the backup to an InfluxDB (1.x) database. Add the `INFLUXDB_URL` environment variable with the write URL of your database (e.g. `http://influxdb:8086/write?db=supervision`). After each run a point of the measurement `backups` (tag `host`) with the fields `success`, `failure`, `duration` and `added_bytes` is written, if the repository is not reachable a point with the field `error_code`.
- The script is able to send the same values to Graphite (plaintext protocol). Add the environment variables `CARBON_SERVER` (host name or IP address of carbon) and optionally `CARBON_PORT` (TCP port of the plaintext receiver, default 2003). The provided `docker-compose.yml` reads them from an optional file `graphite.env` next to it (e.g. a symbolic link to an env file shared by several services). The metrics are `backup.%HOSTNAME%.success`, `.failure`, `.duration` (seconds needed for the backups), `.added_bytes` (data added to the repository by the new snapshots) and `.error_code` (only if the repository is not reachable). `%HOSTNAME%` is the Docker host name, characters other than letters, digits, `-` and `_` are replaced by `_`. Hints:
  - Make sure carbon keeps the values long enough, e.g. in `storage-schemas.conf` (before the default rule) `[backup]` / `pattern = ^backup\.` / `retentions = 1h:2y` (the retention only applies to newly created metrics).
  - Alerts can be set up in Grafana (Alerting → Alert rules) with any contact point (e.g. Pushover): one rule on `backup.*.failure` (alert if above 0) and one rule on `backup.*.success` over the last 26 hours with "Alert state if no data" set to "Alerting", which also alerts when no backup has run at all (e.g. the container is stopped).

# Usage (troubleshooting / managing backups)
If you want to troubleshoot or manage your backups, run `docker exec -it %NAME_OF_YOUR_CONTAINER% bash` with a running container and use the `restic` command (see https://restic.readthedocs.io/en/stable/manual.html) :
- In case of a problem with the repository use `restic check`, `restic prune` or `restic repair index`.
- To reduce the size of the repository use `restic forget --prune`.
- To restore some backup use `restic restore`.
- To restore a database dump (on the host) : `docker exec %NAME_OF_YOUR_CONTAINER% restic dump latest "/%CONTAINER_NAME%—%DATABASE_NAME%.sql.gz" | gunzip | docker exec -i %CONTAINER_NAME% sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"'` (use `mysql` and `$MYSQL_ROOT_PASSWORD` for MySQL; dumps of MySQL servers with GTIDs enabled can only be restored into a server without GTID history).

To run a single backup immediately (e.g. for testing), start the container with the command `/bin/docker-backup.sh run-once`.

# Examples
## Backup a directory, a volume or a database to a local repo (docker run on a single host)
1. Run the backup script container : `docker run -d -v /home/backup/repo:/restic_repo -e "RESTIC_REPOSITORY=/restic_repo" -v /home/backup/password:/restic_pass -e "RESTIC_PASSWORD_FILE=/restic_pass" -v /var/run/docker.sock:/var/run/docker.sock:ro -v /:/root_fs:ro rpi-docker-backup`
2. Run a Transmission container and tell the backup script to backup its home directory : `docker run -d -v /home/transmission:/config --label "napnap75.backup.dirs=/home/transmission" lscr.io/linuxserver/transmission:latest`
3. Same with a volume : `docker run -d -v transmission_config:/config --label "napnap75.backup.volumes=transmission_config" lscr.io/linuxserver/transmission:latest`
4. Run a MariaDB container and tell the backup script to backup the database `mydb` : `docker run -d -e "MARIADB_ROOT_PASSWORD=my-secret-pw" -e "MARIADB_DATABASE=mydb" --label "napnap75.backup.databases=mydb" mariadb:lts`

## Backup a directory to a sftp repo (docker compose)
This compose file runs the backup container and an example application whose data directory is backed up. The restic password and the SSH key are passed as Compose secrets (files on the host).
```
services:
  portainer:
    image: portainer/portainer-ce:latest
    ports:
      - 9000:9000
    volumes:
      - /home/portainer:/data
      - /var/run/docker.sock:/var/run/docker.sock
    labels:
      - "napnap75.backup.dirs=/home/portainer"
  docker-backup:
    build: .
    restart: unless-stopped
    volumes:
      - /:/root_fs:ro
      - /var/run/docker.sock:/var/run/docker.sock:ro
    environment:
      - TZ=Europe/Berlin
      - SFTP_HOST=myhost.com
      - SFTP_PORT=22
      - SFTP_KEY_FILE=/run/secrets/private.key
      - RESTIC_PASSWORD_FILE=/run/secrets/restic.password
      - RESTIC_REPOSITORY=sftp:myuser@myhost.com:restic
      - SLACK_URL=https://hooks.slack.com/services/ABCDE/FGHIJ/KLMNOPQRSTUVWXYZ
      - INFLUXDB_URL=http://192.168.1.1:8086/write?db=supervision
    secrets:
      - private.key
      - restic.password
secrets:
  private.key:
    file: ./secrets/private.key
  restic.password:
    file: ./secrets/restic.password
```

# Development
- `make build` builds the image, `make update` rebuilds the image with the current base image and restarts the container, `make test-local` runs a backup against a test repository in `/tmp/restic_repo`, `make clean` removes the test files.
- `make shell` opens a bash in the container with the configuration from `docker-compose.yml`/`.env` (instead of starting the backup loop), `make debug-once` runs a single backup with trace output (`bash -x`).
- The GitHub Actions workflow (`.github/workflows/ci.yml`) builds the image and tests backups to a local, SFTP and S3 repository, of directories (restored and compared), volumes and MariaDB/MySQL databases (restored), stop/start of containers, the scheduled start time, waiting for a locked repository, error cases and the Slack/InfluxDB/Graphite notifications.

# Status
[![CI](https://github.com/MacPiper/rpi-docker-backup/actions/workflows/ci.yml/badge.svg)](https://github.com/MacPiper/rpi-docker-backup/actions/workflows/ci.yml)

Fork of [napnap75/rpi-docker-backup](https://github.com/napnap75/rpi-docker-backup).

# Content
This image is based on the official [Alpine Linux image](https://hub.docker.com/_/alpine) and runs on every architecture Alpine supports (e.g. Raspberry Pi / ARM and x86_64).

This image contains :
- [Restic](https://restic.net/) (installed from the Alpine package repository).

This image runs a backup every day (at the time set in `BACKUP_TIME`, or at a random time between midnight and 7 AM chosen at container start) on all the containers running on the host. For each container, the script will backup the following parts (depending on the container labels) :
- The directories specified by the label `napnap75.backup.dirs`
- The databases specified by the label `napnap75.backup.databases` (MySQL/MariaDB or PostgreSQL databases)
- The volumes specified by the label `napnap75.backup.volumes`

After each backup run, old snapshots of this host are removed. By default 7 daily, 4 weekly, 12 monthly and 75 yearly snapshots are kept of each directory, volume and database, see `BACKUP_KEEP` in the [optional settings](#optional-settings).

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
6. Set the `SFTP_KEY_FILE` environment variable to the name of a file (inside the container) containing the SSH key that will be used to connect to the remote host. I advise to make this key available through Docker secrets (see the compose example below).
7. If it's not 22, set the `SFTP_PORT` environment variable to the SSH port number on the remote host.

Note : the SSH host key of the remote host is not verified (`StrictHostKeyChecking no`).

## S3 backup
5. Set the `RESTIC_REPOSITORY` environment variable to the form `s3:%URL_OF_YOUR_S3_BUCKET%`. Create the bucket before (restic retries for up to 15 minutes if it does not exist; an empty bucket is initialised automatically).
6. Set the `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` variables to your access and secret key, or `AWS_ACCESS_KEY_ID_FILE` and `AWS_SECRET_ACCESS_KEY_FILE` to the names of files (inside the container) containing them, e.g. Docker secrets.

## Optional settings
- `BACKUP_TIME` : daily start time of the backup in the format `HH:MM` (in the time zone `TZ`), e.g. `BACKUP_TIME=02:30`. If not set (or invalid), a random time between 0:00 and 7:00 is chosen at container start (useful if several hosts backup to the same repository).
- `TZ` : time zone used for the backup schedule and the log output, e.g. `TZ=Europe/Berlin`.
- `NO_CHECK=true` (also `yes`, `1` or `on`) : skip the `restic check` of the repository at container start.
- `BACKUP_KEEP` : which snapshots are kept when old ones are removed after each backup, as [`--keep-...` options of `restic forget`](https://restic.readthedocs.io/en/stable/060_forget.html#removing-snapshots-according-to-a-policy), e.g. `BACKUP_KEEP=--keep-within 30d --keep-monthly 12`. Default: `--keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 75`. With an invalid value the backups run, but nothing is removed and an error is logged.
  - Only snapshots of this host are removed, so several hosts using the same repository can have different settings. Older versions of this image removed the snapshots of all hosts: update the image on all hosts before using different settings.
  - Snapshots of hosts which do not exist any more are kept until you remove them, e.g. all but the latest ones: `docker exec %NAME_OF_YOUR_CONTAINER% restic forget --host OLD_HOST --keep-last 1 --prune`.
- `BACKUP_EXTRA_DIRS` : additional directories of the host to backup, separated by spaces, which do not belong to a container (e.g. a directory with env files shared by several services, or the directory of the backup container itself with its `.env`).

# Usage (telling what to backup)
On your other containers (because the Docker socket is mounted on the backup container, the script will be able to read it directly), add the following labels to tell what to backup. Multiple values are separated by **spaces** (so paths and names must not contain spaces) :
- `napnap75.backup.dirs=%DIRECTORY_ON_THE_HOST% %ANOTHER_DIRECTORY%` to backup directories from the Docker host
- `napnap75.backup.databases=%DATABASE_NAME% %ANOTHER_DATABASE%` to backup databases, on the database container (not on the application container). The type is detected in the container: PostgreSQL if `pg_dump` is available, MySQL/MariaDB otherwise. The dump is stored as `/%CONTAINER_NAME%—%DATABASE_NAME%.sql.gz` in the snapshot.
  - PostgreSQL: the dump runs inside the database container with `pg_dump --clean --if-exists` as the user `POSTGRES_USER` (default `postgres`, as used by the official images) over the local socket, with the password from `POSTGRES_PASSWORD` or `POSTGRES_PASSWORD_FILE` if the socket requires one. Roles are not part of the dump, they are created by the database container (`POSTGRES_USER`, init scripts). Tested with PostgreSQL 16, 17 and latest and the PostgreSQL image of immich (vector extensions).
  - MySQL/MariaDB: the dump runs inside the database container as `root` with `mariadb-dump` (or `mysqldump` if not available), the root password is taken from the container's environment variables `MARIADB_ROOT_PASSWORD`, `MYSQL_ROOT_PASSWORD` or their `_FILE` variants (as used by the official images), otherwise root must have no password on localhost. The dump contains `CREATE DATABASE` and no GTIDs, so that it can be restored into any server. Tested with MariaDB 10.11, LTS and latest and MySQL 8.4 and latest.
- `napnap75.backup.volumes=%VOLUME_NAME% %ANOTHER_VOLUME%` to backup Docker volumes (local driver). For a container started by Docker Compose, the volume name as written in the compose file is enough (the compose project prefix, e.g. `myproject_data` for `data`, is added automatically if needed). The data is backed up from the volume's directory on the host (e.g. `/root_fs/var/lib/docker/volumes/%VOLUME_NAME%/_data` in the snapshot).
- `napnap75.backup.exclude=%PATTERN% %ANOTHER_PATTERN%` to exclude files from the directories and volumes of this container. The patterns are relative to each directory or volume (`cache` excludes `%DIRECTORY%/cache`, but not `%DIRECTORY%/data/cache`), with the wildcards of restic (`*`, `?`, `[...]`, `**` for any number of directories, e.g. `**/*.tmp`). A leading `!` includes files again which are excluded by a previous pattern. This does not work inside of an excluded directory, so exclude its contents instead: `thumbs/* !thumbs/.immich`. Example for immich with its default directories, where the database is backed up as a dump and thumbnails and transcoded videos can be generated again:
  ```yaml
  immich-server:
    labels:
      - napnap75.backup.dirs=/home/user/immich
      - napnap75.backup.exclude=postgres library/thumbs/* library/encoded-video/* !library/thumbs/.immich !library/encoded-video/.immich
  database:
    labels:
      - napnap75.backup.databases=immich
  ```

# Usage (additional functionalities)
- If the script shall stop the container during backup, add the label `napnap75.backup.stopstart` to the container, with no value or any value except `false`, `no`, `0` or `off` (it is stopped once for all its directories and volumes, databases are dumped while it is running). Otherwise it will remain running during backup, in case of
  modifications during the backup it may be unusable.
- The script is able to post a message to a Slack webhook when a backup is finished or failed. Add the `SLACK_URL` environment variable with the URL of your Slack webhook.
- The script is able to store the results of the backup to an InfluxDB (1.x) database. Add the `INFLUXDB_URL` environment variable with the write URL of your database (e.g. `http://influxdb:8086/write?db=supervision`). After each run a point of the measurement `backups` (tag `host`) with the fields `success`, `failure`, `duration` and `added_bytes` is written, if the repository is not reachable a point with the field `error_code`.
- The script is able to send the same values to Graphite (plaintext protocol). Add the environment variables `CARBON_SERVER` (host name or IP address of carbon) and optionally `CARBON_PORT` (TCP port of the plaintext receiver, default 2003). The provided `docker-compose.yml` reads them from an optional file `graphite.env` next to it (e.g. a symbolic link to an env file shared by several services). The metrics are `backup.%HOSTNAME%.success`, `.failure`, `.duration` (seconds needed for the backups), `.added_bytes` (data added to the repository by the new snapshots) and `.error_code` (only if the repository is not reachable). `%HOSTNAME%` is the Docker host name, characters other than letters, digits, `-` and `_` are replaced by `_`. Hints:
  - Make sure carbon keeps the values long enough, e.g. in `storage-schemas.conf` (before the default rule) `[backup]` / `pattern = ^backup\.` / `retentions = 1h:2y` (the retention only applies to newly created metrics).
  - Alerts can be set up in Grafana (Alerting → Alert rules) with any contact point (e.g. Pushover): one rule on `backup.*.failure` (alert if above 0) and, for each host, one rule on `removeEmptySeries(backup.%HOSTNAME%.success)` over the last 26 hours with "Alert state if no data" set to "Alerting", which also alerts when no backup has run at all (e.g. the container is stopped). Do not use a wildcard for this rule: when the series of one host disappears while other hosts still send values, Grafana resolves it as "MissingSeries" instead of alerting.

# Usage (troubleshooting / managing backups)
If you want to troubleshoot or manage your backups, run `docker exec -it %NAME_OF_YOUR_CONTAINER% bash` with a running container and use the `restic` command (see https://restic.readthedocs.io/en/stable/manual.html) :
- In case of a problem with the repository use `restic check`, `restic prune` or `restic repair index`.
- To reduce the size of the repository use `restic forget --prune`.
- To restore directories, volumes or databases see [Restore](#restore).

To run a single backup immediately (e.g. for testing), start the container with the command `/bin/docker-backup.sh run-once`.

# Restore
## Be prepared
- **Keep the restic password outside of the backed up hosts**, e.g. in a password manager that also works offline, and a copy on paper. Without the password the repository can not be read at all. `restic key add` adds a second password to the repository (e.g. one only on paper).
- The SSH key is only used to log in to the SFTP host: on a new host create a new key pair and add the public key to the `authorized_keys` of the backup user (and remove the key of a lost host).
- Symbolic links are backed up as links, not their targets: also backup directories which are linked from the application directories (e.g. shared env files) and the directory of the backup container, with `BACKUP_EXTRA_DIRS`.
- **Recommended layout**: one directory per application, containing the compose file, the `.env` and the data as relative bind mounts (`./data:/data`), backed up with `napnap75.backup.dirs`. Such a directory can be restored, inspected and swapped as a whole. On Linux, bind mounts are as fast as volumes. Named volumes are supported too, but can only be restored in place (or as files). Backup databases as dumps (`napnap75.backup.databases`), not their data directories.

## How the backups are stored
Each directory, volume and database dump is a separate snapshot, with the Docker host name as host and tags describing it (`container=`, `extra=` with the name of an extra directory, `type=dir|volume|db`, `volume=`, `compose_project=`, `compose_volume=`, `database=`, `excludes=yes` if files were excluded; snapshots of older versions of this image have no tags).

| What | Path in the snapshot |
|---|---|
| Directory | `/root_fs/%DIRECTORY%` |
| Volume | `/root_fs/var/lib/docker/volumes/%VOLUME%/_data` |
| Database | `/%CONTAINER%—%DATABASE%.sql.gz` |

## Restore commands
Run `./restore.sh %COMMAND%` in the directory of the provided `docker-compose.yml`: it starts a one-off container with the configuration of `docker-compose.yml`/`.env` and the root fs of the host mounted read-write (the services `restore` and `browse`, which are not started by `docker compose up`). Without this compose file, run `/bin/docker-backup.sh %COMMAND%` in a container with the same settings as the backup container, but `-v /:/root_fs` (read-write). `./restore.sh help` shows all options.

Without `--snapshot ID` the latest snapshot is used, of this host or of the host given with `--host` (the old host name when restoring on a new host). Directories are paths on the host.

- `./restore.sh list [--host HOST|all]` : the latest snapshot of each directory, volume and database dump, with the argument for the restore commands. Older snapshots: `docker exec %NAME_OF_YOUR_CONTAINER% restic snapshots --path /root_fs/%DIRECTORY%`.
- `./restore.sh restore-dir DIRECTORY` : restores the directory to `DIRECTORY-restore` (which must not exist or be empty), with the owner and permissions of the snapshot. `--target OTHER_DIRECTORY` restores it elsewhere. `--in-place` restores it to its original place: files which are not in the snapshot are deleted, running containers using the directory (mount or label) are stopped before and started after. Files excluded from the backup (`napnap75.backup.exclude`) are left unchanged by `--in-place`, but are missing in a copy. If the restored directory contains a compose file, the commands to replace the original by the copy are shown (the original is kept as `DIRECTORY-old`). Do not start the copy under the name `DIRECTORY-restore` if its compose file uses absolute paths to the original directory or fixed project or volume names (`name:`, `COMPOSE_PROJECT_NAME`, `external`): it would use the data of the original.
- `./restore.sh restore-volume VOLUME` : restores the volume in place: files which are not in the snapshot are deleted, running containers using the volume are stopped before and started after. A missing volume is created, with the compose labels of the snapshot, so that `docker compose up` uses it. `--target DIRECTORY` restores the files of the volume to a directory instead.
- `./restore.sh restore-db CONTAINER DATABASE` : restores the dump into the running database container (as the same user and with the password from its environment like the backup), existing tables are replaced, other tables are kept. Stop the application containers using the database before (not the database container). PostgreSQL: a missing database is created, the dump is restored in a single transaction, if an error occurs (e.g. a missing role) nothing is changed. `--from OLD_CONTAINER` if the dump was made from a container with another name, `--target DIRECTORY` writes the SQL file to a directory instead.
- `./restore.sh browse` : mounts the repository with FUSE at `/mnt/restic` and opens a shell there: `ids/ID/...` (IDs from `list`), `hosts/HOST/TIME/...`, `tags/container=NAME/TIME/...`, `tags/extra=NAME/TIME/...` (extra directories by their name, e.g. `extra=env-files`). The root fs of the host is `/root_fs`, to copy single files back. Needs `/dev/fuse` on the host. Without FUSE, a single file can be written with `docker exec %NAME_OF_YOUR_CONTAINER% restic dump ID /root_fs/%PATH% > file`.

The restore commands can not run while the daily backup removes old snapshots (the repository is locked), run them again later.

## Use cases
### Roll back the data of an application
1. Find the snapshot: `./restore.sh list` (or the older snapshots, see above).
2. Inspect it: `./restore.sh restore-dir /home/pi/app --snapshot ID` and compare `/home/pi/app-restore` with `/home/pi/app`.
3. Restore it: `./restore.sh restore-dir /home/pi/app --snapshot ID --in-place`, or replace the original by the copy with the commands shown.
4. Volumes and databases of the application: `./restore.sh restore-volume VOLUME --snapshot ID`, `./restore.sh restore-db CONTAINER DATABASE --snapshot ID`.

### Restore single files or only the configuration
Use `./restore.sh browse` and copy the files to `/root_fs/...`, or restore the directory to another place (`restore-dir DIRECTORY --target /tmp/app`) and copy what is needed.

### Complete restore on a new host
1. Install Docker, clone this repository, create the `.env` (repository, restic password, new SSH key added on the SFTP host, see above) and build the image: `docker compose build --pull`. Do not start the backup yet.
2. `./restore.sh list --host OLD_HOST` shows what can be restored.
3. Restore the directories to their original places, first the extra directories (e.g. shared env files): `./restore.sh restore-dir DIRECTORY --in-place --host OLD_HOST` for each one.
4. Applications with named volumes: run `docker compose create` in the application directory (creates the volumes without starting the containers), then `./restore.sh restore-volume VOLUME --host OLD_HOST`. Volumes must be restored before the application starts for the first time, otherwise it initialises them with new data.
5. Applications with databases: start the database service only (`docker compose up -d %DB_SERVICE%`), restore the dump with `./restore.sh restore-db CONTAINER DATABASE --host OLD_HOST`, then start the application (`docker compose up -d`). Applications without database: `docker compose up -d`.
6. Start the backup: `docker compose up -d` in the directory of this repository. If the new host has another name, its snapshots are stored under the new name.

### Restore immich
For immich with its default directories and the labels of the [example above](#usage-telling-what-to-backup) (database as a dump, `postgres`, `thumbs` and `encoded-video` excluded). Tested with immich 4.0.1. On a new host, add `--host OLD_HOST` to the restore commands.

1. If immich is still running, stop it in its directory: `docker compose down`.
2. Restore the directory: `./restore.sh restore-dir /home/user/immich --in-place`. External libraries are not part of it: restore or mount them at their original paths before immich starts.
3. Start only the database, in the directory of immich: `docker compose up -d database`. If its data directory is missing, an empty database is created.
4. Restore the dump: `./restore.sh restore-db immich_postgres immich`. The rebuild of the vector indexes takes some time (about a minute for 60,000 photos).
5. Start immich: `docker compose up -d`. Use the immich version of the backup and update it afterwards.
6. Generate the excluded files again, in the administration of immich under the job queues: first extract the metadata of all files, then generate the missing thumbnails and transcode the missing videos. The metadata job is required for motion photos: immich stores their video parts in `encoded-video` and extracts them from the photos again if they are missing.

### Test the backups
Restoring on another host is the best test of the backups (and of the complete restore): the copy does not conflict with the running original, e.g. `./restore.sh restore-dir /home/pi/app --host OLD_HOST --target /tmp/restore-test/app`.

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
- The GitHub Actions workflow (`.github/workflows/ci.yml`) builds the image and tests backups to a local, SFTP and S3 repository, of directories (restored and compared), volumes and MariaDB/MySQL and PostgreSQL databases (restored), excludes, the restore commands, stop/start of containers, the scheduled start time, waiting for a locked repository, error cases and the Slack/InfluxDB/Graphite notifications.

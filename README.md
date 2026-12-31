# rpi-docker-backup

[![CI](https://github.com/MacPiper/rpi-docker-backup/actions/workflows/ci.yml/badge.svg)](https://github.com/MacPiper/rpi-docker-backup/actions/workflows/ci.yml)
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)

Automated, encrypted backups for Docker hosts, configured with container labels and stored with [restic](https://restic.net/).

One container per host discovers what to back up through the Docker API, creates deduplicated snapshots of directories, named volumes and databases every day, and brings the commands to restore them. It is designed for small self-hosted environments, from a Raspberry Pi to an x86-64 server.

```yaml
services:
  app:
    image: example/app
    volumes:
      - ./data:/data
    labels:
      - napnap75.backup.dirs=/srv/app   # that's all: /srv/app is backed up every day
```

**Contents:** [Features](#features) · [How it works](#how-it-works) · [Quick start](#quick-start) · [Configuration](#configuration) · [Use cases](#use-cases) · [Restore](#restore) · [Monitoring](#monitoring) · [Operation](#operation) · [Security](#security) · [Limitations](#limitations) · [Development](#development)

## Features

- **Declarative**: each application declares its own backup with labels in its compose file. New applications need no change of the backup container.
- **Directories, named volumes and databases**: PostgreSQL, MariaDB and MySQL are backed up as consistent dumps while they are running.
- **Consistent file backups**: containers can be stopped during the backup of their files.
- **Any restic repository on local disks, SFTP or S3**: encrypted, deduplicated and shareable by several hosts, each with its own retention policy.
- **Restore included**: commands to restore a directory, volume or database, in place or as a copy, and to browse all snapshots.
- **Monitoring**: metrics for Graphite and InfluxDB, notifications in Slack.
- **Tested**: every push runs backup and restore tests against real databases, SFTP and S3 servers in GitHub Actions.

## How it works

```mermaid
flowchart LR
    subgraph host[Docker host]
        apps[Application containers<br/>with labels]
        files[(Directories<br/>and volumes)]
        backup[rpi-docker-backup]
    end
    repo[(restic repository<br/>local, SFTP or S3)]
    mon[Graphite, InfluxDB,<br/>Slack]
    backup -- "Docker API: discover, stop/start, dump" --> apps
    files -- "read-only" --> backup
    backup -- "encrypted snapshots" --> repo
    backup -- "results" --> mon
```

Every day the backup container

1. lists the running containers and reads their labels through the Docker socket,
2. stops containers which request it, backs up their directories and volumes, and starts them again,
3. runs the dump tool inside the labelled database containers and stores the dumps,
4. reports the result, and removes old snapshots of this host according to the retention policy.

Each directory, volume and database becomes a separate restic snapshot, tagged with its origin. The repository remains a standard restic repository, which can be read with restic alone.

## Quick start

Requirements: Docker with the Compose plugin, and an SFTP server for the backups. For other storage see [Repository](#repository).

1. Get the code and create the configuration:
   ```sh
   git clone https://github.com/MacPiper/rpi-docker-backup.git
   cd rpi-docker-backup
   cp sample.env .env
   ```
2. Edit `.env`:
   ```sh
   RESTIC_REPOSITORY=sftp:backup@nas.example.com:/backups/restic
   RESTIC_PASSWORD=a-long-random-password
   # SSH key of the host, seen from inside the container
   SFTP_KEY_FILE=/root_fs/home/user/.ssh/id_ed25519
   BACKUP_TIME=02:30
   ```
   **Store the restic password outside of this host as well.** Without it the backups cannot be read.
3. Build and start the container. The repository is created if it does not exist:
   ```sh
   docker compose up -d --build
   docker compose logs -f
   ```
4. Add [labels](#labels) to your applications and recreate them with `docker compose up -d`.
5. Run the first backup immediately and check the result:
   ```sh
   docker exec rpi-backup /bin/docker-backup.sh run-once
   ./restore.sh list
   ```

There is no published image, the image is built on the host. It uses the architecture of the host and is in use on x86-64 and 64-bit ARM (Raspberry Pi 4).

## Configuration

### Labels

Labels are set on the application containers. Several values are separated by spaces.

| Label | Value | Set on |
|---|---|---|
| `napnap75.backup.dirs` | Absolute paths of directories on the host | any container |
| `napnap75.backup.volumes` | Named volumes, as written in the compose file or with their full name. Volumes mounted by the container take precedence over others with the same name | any container |
| `napnap75.backup.databases` | Names of databases to dump | the database container |
| `napnap75.backup.stopstart` | No value: stop the container while its directories and volumes are backed up. `false`, `no`, `0` or `off` disables it | the container using the files |
| `napnap75.backup.exclude` | Patterns of files to skip in the directories and volumes of this container | same container as `dirs` or `volumes` |

**Exclude patterns** are relative to each directory or volume: `cache` excludes `DIRECTORY/cache`, but not `DIRECTORY/data/cache`. The wildcards of restic are supported (`*`, `?`, `[...]`, and `**` for any number of directories, as in `**/*.tmp`). A leading `!` includes files again. This does not work inside an excluded directory, so exclude its contents instead: `thumbs/* !thumbs/.keep`.

**Databases** are dumped inside their container, with the credentials from its environment:

| | PostgreSQL | MariaDB, MySQL |
|---|---|---|
| Tool | `pg_dump --clean --if-exists` | `mariadb-dump`, or `mysqldump` if not available |
| User | `POSTGRES_USER` (default `postgres`) | `root` |
| Password | `POSTGRES_PASSWORD` or `POSTGRES_PASSWORD_FILE`, if the local socket requires one | `MARIADB_ROOT_PASSWORD`, `MYSQL_ROOT_PASSWORD` or their `_FILE` variants |
| Not included | Roles: they have to be created by the container (`POSTGRES_USER`, init scripts) | GTIDs, users, stored routines, events |
| Tested versions | 16, 17, latest | MariaDB 10.11, LTS, latest; MySQL 8.4, latest |

### Settings

Settings are environment variables of the backup container. Those marked with ● are read from `.env` by the provided `docker-compose.yml`. Set the others in a `docker-compose.override.yml`, as shown for the [repository](#repository).

| Variable | | Description |
|---|---|---|
| `RESTIC_REPOSITORY` | ● | Location of the repository |
| `RESTIC_PASSWORD` | ● | Password of the repository. Alternative: `RESTIC_PASSWORD_FILE` |
| `SFTP_KEY_FILE` | ● | SSH private key for SFTP, as a path inside the container. The file system of the host is available below `/root_fs` |
| `SFTP_PORT` | | SSH port, if it is not 22 |
| `BACKUP_TIME` | ● | Daily start time as `HH:MM`. Default: a random time between 0:00 and 7:00, chosen at container start |
| `BACKUP_EXTRA_DIRS` | ● | Directories of the host which do not belong to a container, separated by spaces |
| `BACKUP_KEEP` | ● | Retention policy, see below |
| `TZ` | | Time zone of the schedule and the log (`Europe/Berlin` in the provided compose file) |
| `NO_CHECK` | | `true` skips the `restic check` of the repository at container start |
| `CARBON_SERVER`, `CARBON_PORT` | | Graphite server, read from an optional file `graphite.env`, see [Monitoring](#monitoring) |
| `INFLUXDB_URL`, `SLACK_URL` | | See [Monitoring](#monitoring) |

**Retention:** `BACKUP_KEEP` takes the [`--keep-...` options of `restic forget`](https://restic.readthedocs.io/en/stable/060_forget.html#removing-snapshots-according-to-a-policy), for example `BACKUP_KEEP=--keep-within 30d --keep-monthly 12`. The default is `--keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 75`. The policy applies to each directory, volume and database separately, and only to snapshots of this host. With an invalid value the backups still run, but nothing is removed and an error is logged.

### Repository

**SFTP** works with the provided compose file, as shown in the [quick start](#quick-start). The public key has to be added to `authorized_keys` on the server.

**Local disk or S3** need additional mounts or variables. Create a `docker-compose.override.yml` next to `docker-compose.yml`, and add them to all three services, so that the restore commands can access the repository too.

Local disk, with `RESTIC_REPOSITORY=/restic_repo` in `.env`:
```yaml
x-repository: &repository
  volumes:
    - /mnt/backup-disk/restic:/restic_repo

services:
  docker-backup: *repository
  restore: *repository
  browse: *repository
```

S3, with `RESTIC_REPOSITORY=s3:https://s3.example.com/my-bucket` in `.env`. The bucket has to exist:
```yaml
x-repository: &repository
  environment:
    - AWS_ACCESS_KEY_ID_FILE=/root_fs/home/user/secrets/s3-access-key
    - AWS_SECRET_ACCESS_KEY_FILE=/root_fs/home/user/secrets/s3-secret-key

services:
  docker-backup: *repository
  restore: *repository
  browse: *repository
```
The credentials can also be set directly with `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`.

## Use cases

### Application with bind mounts

Recommended layout: one directory per application, which contains the compose file, the `.env` and the data. One label backs up everything needed to run the application again, and the directory can be restored, compared and swapped as a whole.

```
/srv/wiki
├── .env
├── data/
└── docker-compose.yml
```
```yaml
services:
  wiki:
    image: example/wiki
    volumes:
      - ./data:/data
    labels:
      - napnap75.backup.dirs=/srv/wiki
```

### Application with SQLite or other files in constant use

Files which change during the backup can be inconsistent in the snapshot. Stop the container for the duration of its backup. After the first run only changed files are read, so the interruption is usually short:

```yaml
    labels:
      - napnap75.backup.dirs=/srv/vaultwarden
      - napnap75.backup.stopstart
```

### Application with PostgreSQL, MariaDB or MySQL

Back up the database as a dump, not its data directory. The application keeps running.

```yaml
services:
  app:
    image: example/app
    volumes:
      - ./data:/data
    labels:
      - napnap75.backup.dirs=/srv/app
      - napnap75.backup.exclude=postgres     # data directory of the database
  db:
    image: postgres:17
    environment:
      - POSTGRES_USER=app
      - POSTGRES_PASSWORD=${DB_PASSWORD}
      - POSTGRES_DB=app
    volumes:
      - ./postgres:/var/lib/postgresql/data
    healthcheck:                             # used by "docker compose up --wait" before a restore
      test: pg_isready -U app -d app -h localhost
      interval: 5s
    labels:
      - napnap75.backup.databases=app
```

### Application with named volumes

```yaml
services:
  app:
    image: example/app
    volumes:
      - data:/data
    labels:
      - napnap75.backup.volumes=data    # the prefix of the compose project is added automatically
volumes:
  data:
```

### Large files which can be generated again

Example for the photo server [Immich](https://immich.app/) with its default directories. Thumbnails and transcoded videos make up most of its data, but can be recreated from the originals. The marker files `.immich` are kept, because Immich checks them at start:

```yaml
services:
  immich-server:
    labels:
      - napnap75.backup.dirs=/srv/immich
      - >-
        napnap75.backup.exclude=postgres
        library/thumbs/* !library/thumbs/.immich
        library/encoded-video/* !library/encoded-video/.immich
  database:
    labels:
      - napnap75.backup.databases=immich
```

See [Restore Immich](#restore-immich) for the way back.

### Files outside of any application

Symbolic links are stored as links, not with their targets. Back up shared files, such as env files used by several applications, as extra directories. The directory of this project belongs there too, because it contains the configuration of the backup:

```sh
BACKUP_EXTRA_DIRS=/srv/env-files /srv/rpi-docker-backup
```

### Several hosts, one repository

Use the same `RESTIC_REPOSITORY` and `RESTIC_PASSWORD` on all hosts. Data which exists on several hosts is stored only once. The snapshots are distinguished by the Docker host name, and each host removes only its own old snapshots. Choose different start times: backups wait while another host has locked the repository.

Snapshots of a decommissioned host are kept until you remove them, for example all but the latest of each directory:
```sh
docker exec rpi-backup restic forget --host OLD_HOST --keep-last 1 --prune
```

## Restore

### Before you need it

- Keep the **restic password** in a place which is available when all backed up hosts are lost, such as an offline password manager or paper. `restic key add` adds a second password.
- The **SSH key** is replaceable: create a new one on the new host and add it to the SFTP server.
- **Test the restore**, preferably on another host: `./restore.sh restore-dir /srv/app --host OLD_HOST --target /tmp/restore-test`.

### Commands

Run the commands in the directory of this project. They start a one-off container with the configuration of the backup and write access to the file system of the host.

| Command | Result |
|---|---|
| `./restore.sh list` | Latest snapshot of each directory, volume and database |
| `./restore.sh restore-dir DIRECTORY` | Copy in `DIRECTORY-restore`, the original stays unchanged |
| `./restore.sh restore-dir DIRECTORY --in-place` | Directory is set back to the state of the snapshot |
| `./restore.sh restore-volume VOLUME` | Volume is set back to the state of the snapshot, or created |
| `./restore.sh restore-db CONTAINER DATABASE` | Content of the database in the running container is replaced with the dump |
| `./restore.sh browse` | Shell with all snapshots mounted at `/mnt/restic` and the host at `/root_fs` |

| Option | Meaning |
|---|---|
| `--snapshot ID` | Use an older snapshot instead of the latest one |
| `--host HOST` | Use snapshots of another host. `list --host all` shows all hosts |
| `--target DIRECTORY` | Write the files, or the SQL file of a database, to another directory |
| `--from CONTAINER` | `restore-db`: name of the container at the time of the backup, if it has changed |

What to know before restoring:

- **In place means exact:** files which are not in the snapshot are deleted, except those excluded from the backup. Running containers using the directory (or a parent directory) or volume are stopped and started again, except containers which mount the whole root file system `/`. If one of them cannot be stopped, nothing is restored.
- **Copies** of directories with excluded files are incomplete, use `--in-place` to go back. For complete copies with a compose file, the commands to replace the original are shown.
- **Do not start a copy** next to the original if its compose file contains absolute paths, or fixed project, container or volume names. It would use the data of the original.
- **Databases:** the content of the database is replaced. Tables which are not in the dump are deleted, for example those added by a newer version of the application. The settings of the database are kept, as are stored routines and events of MariaDB and MySQL. PostgreSQL restores in a single transaction: in case of an error nothing is changed (except for databases with large objects, whose dumps contain a commit of their own). A missing database is created. Incomplete dumps are refused.

List older snapshots with restic, by path or by tag:
```sh
docker exec rpi-backup restic snapshots --path /root_fs/srv/app
docker exec rpi-backup restic snapshots --tag container=app-db-1,type=db
```

### Which procedure do I need?

| Situation | Procedure |
|---|---|
| A file was deleted or a configuration broken | [Single files](#single-files) |
| An update or a mistake damaged an application | [Roll back an application](#roll-back-an-application) |
| The host is lost or gets replaced | [Move to a new host](#move-to-a-new-host) |
| Immich has to be restored | [Restore Immich](#restore-immich) |

### Single files

```sh
./restore.sh browse
# in the shell of the container, with an ID shown by ./restore.sh list:
cp -a /mnt/restic/ids/ID/root_fs/srv/app/config.yml /root_fs/srv/app/
```
Each snapshot contains a single directory, volume or database. Besides `ids/`, they are listed by host (`hosts/HOST/`) and tag (`tags/container=NAME/`), sorted by time. Alternatively, restore a copy with `restore-dir` and take the files from there.

### Roll back an application

Without a database, or with a file-based one, a single command is enough:
```sh
./restore.sh restore-dir /srv/app --snapshot ID --in-place
```

With a database server, restore the files and the dump of the same backup run while the application is stopped:
```sh
(cd /srv/app && docker compose down)
./restore.sh restore-dir /srv/app --snapshot DIR_ID --in-place
(cd /srv/app && docker compose up -d --wait db)              # only the database
./restore.sh restore-db app-db-1 app --snapshot DB_ID
(cd /srv/app && docker compose up -d)
```
`--wait` returns when the health check of the database succeeds. Without a health check, wait until the log shows that the database accepts connections.

After a failed update, also set the image to the previous version before starting the application. Otherwise it is updated again.

### Move to a new host

1. Install Docker, clone this project and create `.env` with the same repository and restic password, and a new SSH key. Build the image with `docker compose build --pull`, but do not start the backup yet.
2. Show what is available: `./restore.sh list --host OLD_HOST`.
3. Restore the directories, shared extra directories first: `./restore.sh restore-dir DIRECTORY --in-place --host OLD_HOST`.
4. For each application, before its first start:
   - **Named volumes:** `./restore.sh restore-volume VOLUME --host OLD_HOST`. The volume is created with the labels of Compose, so that the application uses it.
   - **Databases:** start only the database with `docker compose up -d --wait DB_SERVICE`, then `./restore.sh restore-db CONTAINER DATABASE --host OLD_HOST`.
5. Start the application with `docker compose up -d`.
6. When everything works, start the backup: `docker compose up -d`. If the new host has another name, its snapshots are stored under the new name.

### Restore Immich

For the setup [described above](#large-files-which-can-be-generated-again), tested with Immich 4.0.1. On a new host add `--host OLD_HOST` to the restore commands.

1. Stop Immich if it is still running: `docker compose down`.
2. Restore its directory: `./restore.sh restore-dir /srv/immich --in-place`. External libraries are not part of it. They have to be available at their original paths before Immich starts.
3. Start only the database in the directory of Immich: `docker compose up -d --wait database`.
4. Restore the dump: `./restore.sh restore-db immich_postgres immich`.
5. Start the Immich version of the backup with `docker compose up -d`. Update it afterwards.
6. In the administration of Immich, run the jobs to extract the metadata of all files, and then to generate missing thumbnails and transcode missing videos. The metadata job also recreates the video parts of motion photos.

## Monitoring

After each run the following values are reported:

| Value | Meaning |
|---|---|
| `success`, `failure` | Number of successful and failed backups |
| `duration` | Duration of the backups in seconds |
| `added_bytes` | Data added to the repository |
| `error_code` | Exit code of restic, only reported if the check of the repository at container start fails |

- **Graphite:** set `CARBON_SERVER` and optionally `CARBON_PORT` (default 2003) in a file `graphite.env` next to `docker-compose.yml`. The metrics are named `backup.HOST.VALUE`. Set a retention for them in `storage-schemas.conf`, before the default rule:
  ```ini
  [backup]
  pattern = ^backup\.
  retentions = 1h:2y
  ```
- **InfluxDB 1.x:** set `INFLUXDB_URL` to the write URL, such as `http://influxdb:8086/write?db=monitoring`. The values are fields of the measurement `backups` with the tag `host`.
- **Slack:** set `SLACK_URL` to an incoming webhook.

### Alerts with Grafana and Graphite

A backup which does not run at all reports nothing. Two kinds of alert rules cover both cases:

| Rule | Query | Condition |
|---|---|---|
| Failed backups, one rule for all hosts | `backup.*.failure` | above 0 |
| Missing backup, one rule **per host** | `removeEmptySeries(backup.HOST.success)` over the last 26 hours | "Alert state if no data" set to "Alerting" |

Do not use a wildcard for the second rule. If only one of several series disappears, Grafana resolves its alert as `MissingSeries` instead of firing.

## Operation

| Task | Command |
|---|---|
| Update the image, including restic | `git pull && make update` |
| Run a backup now | `docker exec rpi-backup /bin/docker-backup.sh run-once` |
| Show the log | `docker compose logs -f` |
| Check the repository | `docker exec rpi-backup restic check` |
| Any other restic command | `docker exec -it rpi-backup restic ...` |

`make update` pulls the current Alpine base image. Without `--pull`, a build can use an outdated cached image with an older version of restic.

Only one backup runs at a time: `run-once` is refused while another backup is running, and the daily backup waits for it. Interrupting `docker exec` with Ctrl+C does not stop the backup, it continues in the container.

If the repository is locked by another host, the backup waits and tries again. The restore commands do not wait: run them again later.

## Security

- **Access to the Docker socket is equivalent to root access on the host.** The backup needs it to stop containers and to run the dumps. The read-only mount of the socket does not restrict this.
- The file system of the host is mounted read-only for the backup. Only the one-off containers of the restore commands can write to it.
- restic encrypts all data before it leaves the host. The password and the keys are stored on the host in plain text, protect `.env` with file permissions.
- The backup host can delete its backups, and so can an attacker who controls it. Keep an additional copy which the host cannot access, for example an offline disk.
- The SSH host key of the SFTP server is not verified (`StrictHostKeyChecking no`). Use SFTP in trusted networks only.

## Limitations

- Only containers running at the time of the backup are considered.
- Paths and names in labels must not contain spaces.
- Volumes are supported for the `local` driver only.
- Files and databases of an application are backed up one after the other, not at exactly the same time.
- Docker Swarm is not supported.

## Development

The backup is a Bash script ([docker-backup.sh](docker-backup.sh)) which uses the Docker Engine API with `curl` and `jq`, in an Alpine image with restic from the Alpine package repository.

| Command | Purpose |
|---|---|
| `make build` | Build the image |
| `make test-local` | Back up a test directory to a temporary local repository |
| `make shell` | Shell in the container with the configuration from `.env` |
| `make debug-once` | Single backup with trace output |
| `make clean` | Remove the test files |

The [CI workflow](.github/workflows/ci.yml) builds the image and runs end-to-end tests for each push:

- backup and restore of directories, volumes and databases, with content comparison, for all database versions listed [above](#labels)
- local, SFTP and S3 repositories
- excludes, retention with several hosts, stop and start of containers, schedule
- error cases: failing backups, locked repository, wrong password, invalid settings
- metrics in Graphite and InfluxDB, notifications to a mock of the Slack webhook

## Credits

This project is a fork of [TribuneX/rpi-docker-backup](https://github.com/TribuneX/rpi-docker-backup), which is based on [napnap75/rpi-docker-backup](https://github.com/napnap75/rpi-docker-backup). The prefix `napnap75` of the labels is kept for compatibility.

This fork adds, among other things, the backup of named volumes and PostgreSQL databases, exclude patterns, the restore commands, metrics for Graphite, configurable schedule and retention, and the CI tests.

## License

[GNU General Public License v3.0](LICENSE)

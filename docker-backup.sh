#!/bin/bash

DOCKER_SOCKET=/var/run/docker.sock

# Call the Docker Engine API: docker_api METHOD PATH [curl options...]
# Uses the API version of the Docker daemon (DOCKER_API_VERSION, detected at startup)
function docker_api {
	local method=$1 path=$2
	shift 2
	curl -s --unix-socket "$DOCKER_SOCKET" -X "$method" "$@" "http://localhost/v${DOCKER_API_VERSION}${path}"
}

# Send a message to Slack (SLACK_URL) ; notify_slack TEXT
function notify_slack {
	[[ "$SLACK_URL" != "" ]] || return 0
	local payload
	payload=$(jq -nc --arg text "$1" '{username: "rpi-docker-backup", icon_emoji: ":dvd:", text: $text}')
	curl -s -X POST --data-urlencode "payload=$payload" "$SLACK_URL"
}

# Write a point of the measurement "backups" to InfluxDB 1.x (INFLUXDB_URL)
# notify_influxdb FIELDS (line protocol, e.g. success=1,failure=0)
function notify_influxdb {
	[[ "$INFLUXDB_URL" != "" ]] || return 0
	curl -s -X POST --data-binary "backups,host=$HOSTNAME $1" "$INFLUXDB_URL"
}

# Send metrics to Graphite (carbon at CARBON_SERVER:CARBON_PORT, plaintext protocol over TCP, default port 2003)
# as backup.<hostname>.<name> ; notify_graphite NAME=VALUE...
function notify_graphite {
	[[ "$CARBON_SERVER" != "" ]] || return 0
	local host=$CARBON_SERVER port=${CARBON_PORT:-2003} now prefix metric
	now=$(date +%s)
	prefix="backup.${HOSTNAME//[^A-Za-z0-9_-]/_}"
	for metric in "$@" ; do
		echo "$prefix.${metric%%=*} ${metric#*=} $now"
	done | timeout 10 bash -c 'cat > "/dev/tcp/$0/$1"' "$host" "$port" 2> /dev/null \
		|| echo "[WARNING] Unable to send the metrics to Graphite at $host:$port"
}

# Boolean values of settings and labels (case insensitive)
function is_true { [[ "${1,,}" =~ ^(true|yes|1|on)$ ]] ; }

# Remember the id of the snapshot created by the last restic backup (from RESTIC_LOG)
SNAPSHOT_IDS=/tmp/snapshot_ids
function record_snapshot {
	grep -oE 'snapshot [0-9a-f]+ saved' "$RESTIC_LOG" | cut -d' ' -f2 >> $SNAPSHOT_IDS
}

# Policy for the removal of old snapshots: the --keep-... options of "restic forget" in BACKUP_KEEP, or the default
DEFAULT_KEEP="--keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 75"

# Split the policy into KEEP_OPTIONS, fails if BACKUP_KEEP contains anything else than --keep-... options with a value
function parse_keep {
	read -r -d '' -a KEEP_OPTIONS <<< "${BACKUP_KEEP:-$DEFAULT_KEEP}"
	if [ ${#KEEP_OPTIONS[@]} -eq 0 ] ; then read -r -a KEEP_OPTIONS <<< "$DEFAULT_KEEP" ; fi
	if ! [[ "${KEEP_OPTIONS[*]} " =~ ^(--keep-[a-z-]+[=\ ][A-Za-z0-9][^\ ]*\ )+$ ]] ; then
		echo "[ERROR] Invalid BACKUP_KEEP '$BACKUP_KEEP' (expected e.g. $DEFAULT_KEEP), old snapshots are not removed"
		return 1
	fi
}

# Remove the old snapshots of one host only, other hosts using the same repository can have another policy
# remove_old_snapshots HOSTNAME
function remove_old_snapshots {
	if parse_keep ; then
		echo "[INFO] Removing old snapshots of host $1 (${KEEP_OPTIONS[*]})"
		restic forget --host "$1" "${KEEP_OPTIONS[@]}" --prune && return 0
		echo "[ERROR] Unable to remove old snapshots"
	fi
	notify_slack "Unable to remove old snapshots of host $1"
	return 1
}

# Sleep until the given time of the day (today or the next day)
sleep_until() {
	local now next slp
	now=$(date +%s)
	next=$(date +%s --date "$1")
	if [ $now -ge $next ] ; then
		slp=$(($next-$now+86400))
	else
		slp=$(($next-$now))
	fi
	printf 'sleep %ss, -> %(%c)T\n' $slp $((now+slp))
	sleep $slp
}

# Only one backup at a time can run in the container, because the temporary files are shared. This matters if a backup is
# started manually: it continues in the container when "docker exec" is interrupted with Ctrl+C.
# lock_backup [wait], released with unlock_backup or at the end of the script
BACKUP_LOCK=/tmp/backup.lock
function lock_backup {
	exec 9> $BACKUP_LOCK
	flock -n 9 && return 0
	if [ "$1" != "wait" ] ; then
		echo "[ERROR] Another backup is still running in this container, try again when it is finished"
		return 1
	fi
	echo "[INFO] Another backup is still running in this container, waiting until it is finished"
	flock 9
}
function unlock_backup {
	flock -u 9
}

# Check the connection to the host and ensure the repository is created
function check_repository {
	# First check the repository
	echo "[INFO] First checking the repository"
	restic check &> "$RESTIC_LOG"
	return_value=$?

	# If it is locked, wait and check again
	sleep_time=10
	while grep -q "repository is already locked" "$RESTIC_LOG" ; do
		echo "[INFO] Repository locked, waiting ... and trying to unlock before trying to check again"
		sleep $(($sleep_time + $RANDOM % 60))
		sleep_time=$(($sleep_time * 2))
		restic unlock
		restic check &> "$RESTIC_LOG"
		return_value=$?
	done

	# If it does not exist, create it (and ignore any other kind of error)
	if grep -q -E 'Is there a repository at the following location|file does not exist' "$RESTIC_LOG" ; then
		echo "[INFO] Repository not found, creating it"
		restic init &> "$RESTIC_LOG"
		return_value=$?
	fi

	cat "$RESTIC_LOG"
	return $return_value
}

# Run restic, retrying while the repository is locked, and report the result
# backup_with_retry DESCRIPTION INPUT_FILE RESTIC_ARGS... (INPUT_FILE is passed on stdin, may be empty)
# Returns 0 on success, otherwise the exit code of restic (3: snapshot created, but some files could not be read)
function backup_with_retry {
	local description=$1 input=${2:-/dev/null} rc
	shift 2
	while true ; do
		restic "$@" < "$input" &> "$RESTIC_LOG"
		rc=$?
		if [ $rc -ne 0 ] && grep -q "repository is already locked" "$RESTIC_LOG" ; then
			echo "[INFO] Repository locked, waiting ... and trying to unlock before trying to backup again"
			sleep $(($RANDOM % 600))
			restic unlock
			continue
		fi
		cat "$RESTIC_LOG"
		case $rc in
			0)
				record_snapshot
				return 0 ;;
			3)
				record_snapshot
				echo "[ERROR] Backup of $description incomplete: the snapshot was created, but some files could not be read (restic exit code 3)"
				return 3 ;;
			*)
				echo "[ERROR] Backup of $description failed (restic exit code $rc)"
				return $rc ;;
		esac
	done
}

# Escape the wildcards of a path, to use it in an exclude pattern of restic ; escape_pattern PATH
function escape_pattern {
	printf '%s' "$1" | sed 's/[][*?\\]/\\&/g'
}

# Backup one directory of the host ; backup_dir DIRECTORY HOSTNAME TAGS [EXCLUDE_PATTERN...] (tags comma separated,
# patterns relative to the directory, with a leading ! to include files again which are excluded by a previous pattern)
function backup_dir {
	local dir=$1 host=$2 tags=$3 prefix pattern not excludes=()
	shift 3
	# Check if the dir to backup is mounted as a subdirectory of /root_fs inside this container
	if [ ! -d "/root_fs$dir" ] ; then
		echo "[ERROR] Directory $dir not found. Have you mounted the root fs from your host with the following option : '-v /:/root_fs:ro' ?"
		return 1
	fi
	# Anchor the patterns to the directory, otherwise restic applies them at any depth
	prefix=$(escape_pattern "/root_fs${dir%/}")
	for pattern in "$@" ; do
		not=""
		if [[ "$pattern" == "!"* ]] ; then not="!" ; pattern=${pattern:1} ; fi
		pattern=${pattern#./} ; pattern=${pattern#/} ; pattern=${pattern%/}
		if [[ "$pattern" != "" ]] ; then excludes+=(--exclude "$not$prefix/$pattern") ; fi
	done
	if [ ${#excludes[@]} -gt 0 ] ; then tags+=",excludes=yes" ; fi
	backup_with_retry "directory $dir" "" backup --host "$host" --tag "$tags" "${excludes[@]}" "/root_fs$dir"
}

# Backup one file under another name ; backup_file FILE NAME_IN_SNAPSHOT HOSTNAME TAGS (comma separated)
function backup_file {
	backup_with_retry "$2" "$1" backup --host "$3" --tag "$4" --stdin --stdin-filename "$2"
}

# Stop or start a container, fails if Docker reports an error ; control_container NAME stop|start
function control_container {
	local response code
	if [ "$2" == "stop" ] ; then
		echo "[INFO] Stopping container $1"
	else
		echo "[INFO] Starting container $1"
	fi
	response=$(docker_api POST "/containers/$1/$2" -w '\n%{http_code}')
	code=${response##*$'\n'}
	# 204: done, 304: already stopped or started
	if [[ "$code" != "204" && "$code" != "304" ]] ; then
		echo "[ERROR] Unable to $2 container $1 (HTTP status $code): ${response%$'\n'*}"
		return 1
	fi
}

# Split the multiplexed output of a Docker exec without TTY (frames with an 8 byte header:
# stream type, 3 zero bytes, payload size as 32 bit big endian) into stdout and stderr
function docker_demux {
	local header size
	while true ; do
		header=($(dd bs=8 count=1 iflag=fullblock 2>/dev/null | od -An -tu1))
		[ ${#header[@]} -eq 8 ] || return 0
		size=$(( (${header[4]} << 24) | (${header[5]} << 16) | (${header[6]} << 8) | ${header[7]} ))
		[ $size -gt 0 ] || continue
		if [ ${header[0]} -eq 2 ] ; then
			dd bs=$size count=1 iflag=fullblock >&2 2>/dev/null
		else
			dd bs=$size count=1 iflag=fullblock 2>/dev/null
		fi
	done
}

# Scripts run inside a database container (with sh -c) to dump or restore a database.
# PostgreSQL (if pg_dump is available): as POSTGRES_USER (default postgres) over the local socket, the password
# is taken from POSTGRES_PASSWORD or POSTGRES_PASSWORD_FILE if needed.
# MySQL/MariaDB: as root, the password is taken from MARIADB_ROOT_PASSWORD, MYSQL_ROOT_PASSWORD or the *_FILE
# variants, the MariaDB tools are used if available, the MySQL tools otherwise.
DB_ENV_SCRIPT=$(cat <<'EOF'
if command -v pg_dump > /dev/null 2>&1 ; then
	engine=postgresql
	export PGUSER="${POSTGRES_USER:-postgres}"
	pw="$POSTGRES_PASSWORD" ; pwfile="$POSTGRES_PASSWORD_FILE"
else
	engine=mysql
	pw="${MARIADB_ROOT_PASSWORD:-$MYSQL_ROOT_PASSWORD}" ; pwfile="${MARIADB_ROOT_PASSWORD_FILE:-$MYSQL_ROOT_PASSWORD_FILE}"
fi
if [ -z "$pw" ] && [ -n "$pwfile" ] && [ -r "$pwfile" ] ; then pw=$(cat "$pwfile") ; fi
if [ -n "$pw" ] ; then export PGPASSWORD="$pw" MYSQL_PWD="$pw" ; fi
EOF
)
# Dump the database $1 to stdout. PostgreSQL: with DROP ... IF EXISTS before each object, so that it can be restored
# into an existing database. MySQL: with CREATE DATABASE, without GTIDs, so that it can be restored into any server.
DUMP_SCRIPT="$DB_ENV_SCRIPT"$'\n'$(cat <<'EOF'
if [ "$engine" = postgresql ] ; then exec pg_dump -w --clean --if-exists "$1" ; fi
if command -v mariadb-dump > /dev/null 2>&1 ; then dump=mariadb-dump ; else dump=mysqldump ; fi
if $dump --help 2> /dev/null | grep -q -- "--set-gtid-purged" ; then gtid=--set-gtid-purged=OFF ; fi
exec $dump -uroot $gtid --databases "$1"
EOF
)
# Empty a PostgreSQL database before a dump is restored, otherwise objects added after the backup (e.g. by an update
# of the application) would remain, or prevent the restore if they reference objects of the dump. The database itself
# and the schema public are kept, because their settings and permissions are not (completely) part of the dump.
PG_CLEAN_SQL=$(cat <<'EOF'
SET client_min_messages = warning;
DO $clean$
DECLARE
	o record;
BEGIN
	FOR o IN SELECT extname FROM pg_extension WHERE extname <> 'plpgsql' LOOP
		EXECUTE format('DROP EXTENSION IF EXISTS %I CASCADE', o.extname);
	END LOOP;
	FOR o IN SELECT nspname FROM pg_namespace WHERE nspname !~ '^pg_' AND nspname NOT IN ('information_schema', 'public') LOOP
		EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', o.nspname);
	END LOOP;
	-- One object at a time, because CASCADE may drop others as well
	LOOP
		SELECT i.type, i.identity INTO o
			FROM pg_depend d
			JOIN pg_namespace n ON d.refclassid = 'pg_namespace'::regclass AND d.refobjid = n.oid
			CROSS JOIN LATERAL pg_identify_object(d.classid, d.objid, 0) i
			WHERE n.nspname = 'public' AND d.deptype = 'n' LIMIT 1;
		EXIT WHEN NOT FOUND;
		EXECUTE format('DROP %s %s CASCADE',
			CASE o.type WHEN 'statistics object' THEN 'statistics' ELSE o.type END,
			CASE o.type WHEN 'aggregate' THEN replace(o.identity, '()', '(*)') ELSE o.identity END);
	END LOOP;
	PERFORM lo_unlink(oid) FROM pg_largeobject_metadata;
END
$clean$;
EOF
)
# Print the statements which drop all tables and views of the current MySQL/MariaDB database (for the same reason).
# Stored routines and events are kept, because they are not part of the dump.
MYSQL_CLEAN_SQL=$(cat <<'EOF'
SELECT 'SET FOREIGN_KEY_CHECKS = 0;';
SELECT CONCAT('DROP ', IF(TABLE_TYPE = 'VIEW', 'VIEW', 'TABLE'), ' IF EXISTS `', REPLACE(TABLE_NAME, '`', '``'), '`;')
	FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE();
EOF
)
# Replace the content of the database $2 with the SQL file $1 and delete the file ; $3 = PG_CLEAN_SQL,
# $4 = MYSQL_CLEAN_SQL. PostgreSQL: the database is created if missing, everything is done in a single transaction
# which stops at the first error (nothing is changed then, unless the dump contains large objects: pg_dump adds a
# COMMIT after them). MySQL: the dump creates the database if missing.
RESTORE_SCRIPT="$DB_ENV_SCRIPT"$'\n'$(cat <<'EOF'
if [ "$engine" = postgresql ] ; then
	exists=$(echo "SELECT 1 FROM pg_database WHERE datname = :'db'" | psql -w -X -tA -d postgres -v db="$2")
	if [ "$exists" != "1" ] ; then
		echo "Creating database $2"
		createdb -w "$2" || { rm -f "$1" ; exit 1 ; }
	fi
	psql -w -X -q -o /dev/null -v ON_ERROR_STOP=1 --single-transaction -d "$2" -c "$3" -f "$1"
else
	if command -v mariadb > /dev/null 2>&1 ; then cli=mariadb ; else cli=mysql ; fi
	if $cli -uroot -e "SELECT 1" "$2" > /dev/null 2>&1 ; then
		drops=$($cli -uroot -N -r -e "$4" "$2") && printf '%s\n' "$drops" | $cli -uroot "$2" || { rm -f "$1" ; exit 1 ; }
	fi
	$cli -uroot < "$1"
fi
rc=$?
rm -f "$1"
exit $rc
EOF
)

# Create an exec running a script with sh -c in a container and print its id (run it with exec_output)
# create_exec CONTAINER SCRIPT [ARGUMENT...]
function create_exec {
	local request
	request=$(jq -nc --arg script "$2" \
		'{AttachStdout:true, AttachStderr:true, Tty:false, Cmd:(["sh", "-c", $script, "sh"] + $ARGS.positional)}' --args "${@:3}")
	docker_api POST "/containers/$1/exec" -H "Content-Type: application/json" -d "$request" | jq -r '.Id // empty'
}

# Run an exec and write its stdout to stdout and its stderr to stderr ; exec_output EXEC_ID
function exec_output {
	docker_api POST /exec/$1/start -H "Content-Type: application/json" -d '{"Detach":false,"Tty":false}' | docker_demux
}

# Print the JSON description of a volume ; volume_info NAME
function volume_info {
	local info
	info=$(docker_api GET "/volumes/$1")
	[[ "$(echo "$info" | jq -r '.Mountpoint // empty' 2> /dev/null)" != "" ]] || return 1
	echo "$info"
}

# Print the JSON description of the volume meant by a label, given by its name in the compose file or its full name
# labelled_volume NAME CONTAINER_JSON
# The volumes mounted by the container take precedence: another volume of the host can have the same name.
function labelled_volume {
	local name=$1 project mounted volume info
	project=$(echo "$2" | jq -r '.Labels["com.docker.compose.project"] // empty')
	mapfile -t mounted < <(echo "$2" | jq -r '.Mounts[]? | select(.Type == "volume") | .Name // empty')
	# Name in the compose file (the volume can have any name, set with "name:")
	if [[ "$project" != "" ]] ; then
		for volume in "${mounted[@]}" ; do
			info=$(volume_info "$volume") || continue
			if echo "$info" | jq -e --arg p "$project" --arg v "$name" '(.Labels // {})
				| .["com.docker.compose.project"] == $p and .["com.docker.compose.volume"] == $v' > /dev/null ; then
				echo "$info"
				return 0
			fi
		done
	fi
	for volume in ${project:+"${project}_$name"} "$name" ; do
		if [[ " ${mounted[*]} " == *" $volume "* ]] ; then
			volume_info "$volume"
			return
		fi
	done
	# Not mounted by this container (the label can be set on any container): prefer the volume of its project
	for volume in ${project:+"${project}_$name"} "$name" ; do
		volume_info "$volume" && return 0
	done
	return 1
}

# Run a backup command and count its result in count_success / count_failure ; count COMMAND...
function count {
	if "$@" ; then
		((++count_success))
	else
		((++count_failure))
	fi
}

# Find all the directories to backup and call backup_dir for each one
function run_backup {
	count_success=0
	count_failure=0
	start_seconds=$(date +%s)
	: > $SNAPSHOT_IDS

	# Backup the extra directories of the host which do not belong to a container (BACKUP_EXTRA_DIRS)
	for dir_name in $BACKUP_EXTRA_DIRS ; do
		echo "[INFO] Backing up extra dir $dir_name"
		# tagged with the name of the directory (like container=), e.g. extra=env-files
		extra_name=$(basename "$dir_name")
		count backup_dir "$dir_name" "$1" "extra=${extra_name//,/_},type=dir"
	done

	# List all the containers
	if ! containers=$(docker_api GET /containers/json --fail) ; then
		echo "[ERROR] Unable to list the containers"
		((++count_failure))
	fi
	for container_id in $(echo "$containers" | jq -r ".[].Id") ; do
		container=$(echo "$containers" | jq -c --arg id "$container_id" '.[] | select(.Id == $id)')

		# Get the name (without the leading slash)
		container_name=$(echo "$container" | jq -r ".Names[0]" | sed 's#^/##')

		# The dirs labelled with "napnap75.backup.dirs" and the volumes labelled with "napnap75.backup.volumes",
		# as entries "DIRECTORY|TAGS" (the tags identify the container and the volume, used by the restore commands)
		entries=()
		for dir_name in $(echo "$container" | jq -r '.Labels["napnap75.backup.dirs"] // empty') ; do
			entries+=("$dir_name|container=$container_name,type=dir")
		done
		for volume_name in $(echo "$container" | jq -r '.Labels["napnap75.backup.volumes"] // empty') ; do
			volume=$(labelled_volume "$volume_name" "$container")
			if [[ "$volume" == "" ]] ; then
				echo "[ERROR] Volume $volume_name of container $container_name not found"
				((++count_failure))
			else
				mountpoint=$(echo "$volume" | jq -r '.Mountpoint')
				echo "[INFO] Volume $volume_name of container $container_name is stored in $mountpoint"
				entries+=("$mountpoint|$(echo "$volume" | jq -r --arg c "$container_name" '(.Labels // {}) as $l
					| "container=\($c),type=volume,volume=\(.Name)"
					+ (if $l["com.docker.compose.project"] and $l["com.docker.compose.volume"]
						then ",compose_project=\($l["com.docker.compose.project"]),compose_volume=\($l["com.docker.compose.volume"])"
						else "" end)')")
			fi
		done
		if [ ${#entries[@]} -gt 0 ] ; then
			# Stop the container (once for all its dirs and volumes) if labelled with "napnap75.backup.stopstart"
			# (the label without a value or with any value other than false/no/0/off means yes)
			stopstart=$(echo "$container" | jq -r '.Labels["napnap75.backup.stopstart"] as $v
				| if $v == null or ($v | ascii_downcase | test("^(false|no|0|off)$")) then "false" else "true" end')
			if [[ "$stopstart" == "true" ]] ; then
				# a backup of the running container is better than none, but it is reported as a failure
				if ! control_container "$container_name" stop ; then
					echo "[WARNING] Backing up container $container_name while it is running"
					((++count_failure))
				fi
			else
				echo "[INFO] Not stopping container $container_name"
			fi
			# The patterns labelled with "napnap75.backup.exclude" (read into an array: they must not be expanded by the shell)
			read -r -d '' -a exclude_patterns < <(echo "$container" | jq -r '.Labels["napnap75.backup.exclude"] // empty')
			for entry in "${entries[@]}" ; do
				echo "[INFO] Backing up dir ${entry%%|*} for container $container_name${exclude_patterns[*]:+ (excluding ${exclude_patterns[*]})}"
				count backup_dir "${entry%%|*}" "$1" "${entry#*|}" "${exclude_patterns[@]}"
			done
			if [[ "$stopstart" == "true" ]] ; then
				control_container "$container_name" start || ((++count_failure))
			fi
		fi

		# Backup the databases labelled with "napnap75.backup.databases"
		for database_name in $(echo "$container" | jq -r '.Labels["napnap75.backup.databases"] // empty') ; do
			echo "[INFO] Backing up database $database_name for container $container_name"
			exec_id=$(create_exec "$container_id" "$DUMP_SCRIPT" "$database_name")
			exec_output "$exec_id" 2> /tmp/database_backup.err | gzip > /tmp/database_backup.gz
			exit_code=$(docker_api GET "/exec/$exec_id/json" | jq -r '.ExitCode // empty')
			if [[ "$exit_code" != "0" ]]; then
				echo "[ERROR] Unable to backup database $database_name from container $container_name (exit code $exit_code)"
				cat /tmp/database_backup.err
				((++count_failure))
			else
				count backup_file /tmp/database_backup.gz "${container_name}—${database_name}.sql.gz" "$1" \
					"container=$container_name,type=db,database=$database_name"
			fi
			rm -f /tmp/database_backup.gz /tmp/database_backup.err
		done
	done

	# Duration of the backups and amount of data added to the repository by the new snapshots
	duration=$(($(date +%s) - $start_seconds))
	added_bytes=0
	if [ -s $SNAPSHOT_IDS ] ; then
		added_bytes=$(restic snapshots --json $(cat $SNAPSHOT_IDS) | jq '[.[].summary.data_added // 0] | add // 0')
		[[ "$added_bytes" =~ ^[0-9]+$ ]] || added_bytes=0
	fi
	echo "[INFO] Backup finished: $count_success succeeded, $count_failure failed, $added_bytes bytes added in ${duration}s"

	notify_slack "Backup finished on host $HOSTNAME : $count_success succeeded, $count_failure failed"
	notify_influxdb "success=$count_success,failure=$count_failure,duration=$duration,added_bytes=$added_bytes"
	notify_graphite success=$count_success failure=$count_failure duration=$duration added_bytes=$added_bytes

	remove_old_snapshots "$1"
}

########## Restore commands (run with ./restore.sh, see the README) ##########

function usage {
	cat << 'EOF'
Usage: docker-backup.sh [run-once]   run the backup every day (or once)
       docker-backup.sh list [--host HOST|all]
           latest snapshot of each directory, volume and database
       docker-backup.sh restore-dir DIRECTORY [--in-place | --target DIRECTORY] [--snapshot ID] [--host HOST]
           restore a directory to DIRECTORY-restore (default), another directory or its original place
       docker-backup.sh restore-volume VOLUME [--target DIRECTORY] [--snapshot ID] [--host HOST]
           restore a volume in place (created if missing) or its files to a directory
       docker-backup.sh restore-db CONTAINER DATABASE [--from CONTAINER] [--target DIRECTORY] [--snapshot ID] [--host HOST]
           replace a PostgreSQL, MySQL or MariaDB database in the running container with a dump, or write the SQL file to a directory
       docker-backup.sh browse [COMMAND...]
           mount the repository at /mnt/restic and open a shell there (or run COMMAND)
Directories are paths on the Docker host. Without --snapshot the latest snapshot of the host is used
(--host: the Docker host name of the backup, default: this host).
EOF
}

# Parse the options of the restore commands into OPT_* variables, the other arguments into ARGS
function parse_options {
	OPT_HOST=$HOSTNAME OPT_SNAPSHOT="" OPT_TARGET="" OPT_IN_PLACE=false OPT_FROM="" ARGS=()
	while [ $# -gt 0 ] ; do
		case "$1" in
			--host|--snapshot|--target|--from)
				if [ $# -lt 2 ] ; then echo "[ERROR] Missing value for option $1" ; return 1 ; fi
				case "$1" in
					--host) OPT_HOST=$2 ;;
					--snapshot) OPT_SNAPSHOT=$2 ;;
					--target) OPT_TARGET=${2%/} ;;
					--from) OPT_FROM=$2 ;;
				esac
				shift 2 ;;
			--in-place) OPT_IN_PLACE=true ; shift ;;
			-*) echo "[ERROR] Unknown option $1" ; usage ; return 1 ;;
			*) ARGS+=("$1") ; shift ;;
		esac
	done
}

# Print "ID PATH" of the newest snapshot (of host OPT_HOST, or the snapshot OPT_SNAPSHOT) containing a path
# equal to (exact) or ending with (suffix) VALUE ; find_snapshot exact|suffix VALUE DESCRIPTION
function find_snapshot {
	local result
	if [[ "$OPT_SNAPSHOT" != "" ]] ; then
		result=$(restic snapshots --json "$OPT_SNAPSHOT")
	else
		result=$(restic snapshots --json --host "$OPT_HOST")
	fi
	result=$(echo "$result" | jq -r --arg mode "$1" --arg v "$2" '[.[] | . as $s
		| (.paths[] | select(if $mode == "exact" then . == $v else endswith($v) end)) as $p
		| "\($s.id) \($p)"] | last // empty' 2> /dev/null)
	if [[ "$result" == "" ]] ; then
		if [[ "$OPT_SNAPSHOT" != "" ]] ; then
			echo "[ERROR] Snapshot $OPT_SNAPSHOT not found or it does not contain $3" >&2
		else
			echo "[ERROR] No snapshot of $3 found for host $OPT_HOST (see the list command, use --host for another host)" >&2
		fi
		return 1
	fi
	echo "$result"
}

# Check that the root fs of the host is mounted read-write (needed to restore files)
function check_root_fs_writable {
	if [ ! -w /root_fs ] ; then
		echo "[ERROR] The root fs of the host is mounted read-only at /root_fs, restore with ./restore.sh (or mount it with '-v /:/root_fs')"
		return 1
	fi
}

# Check that a directory of the host does not exist or is empty ; check_empty_target DIRECTORY
function check_empty_target {
	if [ -e "/root_fs$1" ] && [ -n "$(ls -A "/root_fs$1" 2> /dev/null)" ] ; then
		echo "[ERROR] Target directory $1 already exists and is not empty"
		return 1
	fi
}

# Print the names of the running containers using a directory of the host (as label, or mounting it, a directory below
# or a parent directory) or a volume. Containers mounting the whole root fs are left out (backup and restore containers).
# containers_using dir|volume NAME
function containers_using {
	local list
	if [[ "$1" == "volume" ]] ; then
		list=$(docker_api GET /containers/json --fail -G --data-urlencode "filters={\"volume\":[\"$2\"]}") || return 1
		echo "$list" | jq -r '.[].Names[0] | ltrimstr("/")'
	else
		list=$(docker_api GET /containers/json --fail) || return 1
		echo "$list" | jq -r --arg d "$2" '.[]
			| select(any(.Mounts[]?; .Source == $d or (.Source | startswith($d + "/"))
					or (.Source as $s | $s != "/" and ($d | startswith($s + "/"))))
				or ((.Labels["napnap75.backup.dirs"] // "") | split(" ") | index($d)))
			| .Names[0] | ltrimstr("/")'
	fi
}

# Print the exclude patterns a snapshot was created with, one per line, relative to its folder (with a leading /)
# snapshot_excludes SNAPSHOT_ID FOLDER
function snapshot_excludes {
	local list prefix pattern not
	list=$(restic snapshots --json "$1" | jq -er 'if length == 1 then (.[0].excludes // [] | join("\n")) else error("snapshot not found") end') || return 1
	prefix=$(escape_pattern "$2")
	while read -r pattern ; do
		not=""
		if [[ "$pattern" == "!"* ]] ; then not="!" ; pattern=${pattern:1} ; fi
		if [[ "$pattern" != "" ]] ; then echo "$not${pattern#"$prefix"}" ; fi
	done <<< "$list"
}

# Restore a snapshot folder to a directory, deleting the files which are not in the snapshot when in place
# (except those which were excluded from the backup), with the containers using it stopped ; restore_folder SNAPSHOT_ID FOLDER TARGET_DIR IN_PLACE CONTAINERS...
function restore_folder {
	local id=$1 folder=$2 target=$3 in_place=$4 rc container meta patterns pattern excludes=() stopped=() not_started=()
	shift 4
	if $in_place ; then
		# Without these patterns restic would delete the excluded files (e.g. the data directory of a database)
		if ! patterns=$(snapshot_excludes "$id" "$folder") ; then
			echo "[ERROR] Unable to read the exclude patterns of snapshot ${id:0:8}, nothing restored"
			return 1
		fi
		while read -r pattern ; do
			if [[ "$pattern" != "" ]] ; then excludes+=(--exclude "$pattern") ; fi
		done <<< "$patterns"
		if [ ${#excludes[@]} -gt 0 ] ; then
			echo "[INFO] Excluded from the backup, left unchanged: ${patterns//$'\n'/ }"
		fi
	fi
	for container in "$@" ; do
		stopped+=("$container")
		if ! control_container "$container" stop ; then
			# Never change files which are in use (start also this container: it may have been stopped nevertheless)
			for container in "${stopped[@]}" ; do control_container "$container" start ; done
			echo "[ERROR] Not all containers using the files could be stopped, nothing restored"
			return 1
		fi
	done
	if $in_place ; then
		restic restore "$id:$folder" --target "/root_fs$target" --delete "${excludes[@]}"
	else
		restic restore "$id:$folder" --target "/root_fs$target"
	fi
	rc=$?
	if [ $rc -eq 0 ] ; then
		# restic restores the contents of the folder: apply the owner and mode of the folder itself to the target
		meta=$(restic ls --json "$id" "$folder" 2> /dev/null | jq -r --arg f "$folder" \
			'select(.struct_type == "node" and .path == $f) | "\(.uid):\(.gid) \(.mode % 512)"' | head -1)
		if [[ "$meta" != "" ]] ; then
			chown "${meta% *}" "/root_fs$target"
			chmod "$(printf '%o' "${meta#* }")" "/root_fs$target"
		fi
	fi
	for container in "$@" ; do control_container "$container" start || not_started+=("$container") ; done
	if [ $rc -ne 0 ] ; then
		echo "[ERROR] Restore failed (restic exit code $rc)"
	elif [ ${#not_started[@]} -gt 0 ] ; then
		echo "[ERROR] The files are restored, but these containers could not be started: ${not_started[*]}"
		rc=1
	fi
	return $rc
}

function cmd_list {
	parse_options "$@" || return 1
	local host_args=(--host "$OPT_HOST")
	if [[ "$OPT_HOST" == "all" ]] ; then host_args=() ; fi
	printf "%-6s  %-16s  %-8s  %-12s  %s\n" TYPE DATE SNAPSHOT HOST "NAME (restore argument)"
	restic snapshots --json --latest 1 "${host_args[@]}" | jq -r '
		sort_by(.paths[0]) | .[] | .paths[0] as $p
		| (if ($p | test("^/root_fs/.*/volumes/[^/]+/_data$")) then ["volume", ($p | capture("/volumes/(?<v>[^/]+)/_data$").v)]
			elif ($p | startswith("/root_fs/")) then ["dir", ($p | ltrimstr("/root_fs"))]
			else ["db", ($p | ltrimstr("/") | rtrimstr(".sql.gz") | sub("—"; " "))] end) as [$type, $name]
		| ((.tags // []) | map(select(startswith("container=")) | ltrimstr("container=")) | first // "") as $c
		| [$type, (.time[0:16] | sub("T"; " ")), .short_id, .hostname,
			$name + (if $c != "" and $type != "db" then "  (container \($c))" else "" end)
				+ (if (.excludes // []) != [] then "  (with excludes)" else "" end)] | @tsv' \
	| while IFS=$'\t' read -r type time id host name ; do
		printf "%-6s  %-16s  %-8s  %-12s  %s\n" "$type" "$time" "$id" "$host" "$name"
	done
}

function cmd_restore_dir {
	parse_options "$@" || return 1
	local dir=${ARGS[0]%/} target found patterns list containers=()
	if [ ${#ARGS[@]} -ne 1 ] || [[ "$dir" != /?* ]] ; then usage ; return 1 ; fi
	check_root_fs_writable || return 1
	found=$(find_snapshot exact "/root_fs$dir" "directory $dir") || return 1
	if $OPT_IN_PLACE ; then
		target=$dir
		if ! list=$(containers_using dir "$dir") ; then
			echo "[ERROR] Unable to list the containers using $dir, nothing restored"
			return 1
		fi
		mapfile -t containers < <(printf '%s' "$list")
	else
		target=${OPT_TARGET:-$dir-restore}
		check_empty_target "$target" || return 1
	fi
	echo "[INFO] Restoring directory $dir from snapshot ${found:0:8} to $target"
	restore_folder "${found%% *}" "${found#* }" "$target" $OPT_IN_PLACE "${containers[@]}" || return 1
	echo "[INFO] Directory $dir restored to $target"
	if $OPT_IN_PLACE ; then return 0 ; fi
	patterns=$(snapshot_excludes "${found%% *}" "${found#* }")
	if [[ "$patterns" != "" ]] ; then
		echo "[WARNING] The copy is not complete, excluded from the backup: ${patterns//$'\n'/ }"
		echo "          Do not replace the original by it. Use --in-place, which leaves the excluded files unchanged."
	elif ls "/root_fs$target" | grep -q -E '^(docker-)?compose\.ya?ml$' ; then
		echo "[INFO] To replace the original by the restored copy (named volumes are not restored by this):"
		echo "       cd $dir && docker compose down && cd .. && mv $dir $dir-old && mv $target $dir && cd $dir && docker compose up -d"
	fi
}

function cmd_restore_volume {
	parse_options "$@" || return 1
	local name=${ARGS[0]} found id folder volume tags labels mountpoint list containers=()
	if [ ${#ARGS[@]} -ne 1 ] ; then usage ; return 1 ; fi
	check_root_fs_writable || return 1
	found=$(find_snapshot suffix "/volumes/$name/_data" "volume $name") || return 1
	id=${found%% *} folder=${found#* }
	if [[ "$OPT_TARGET" != "" ]] ; then
		check_empty_target "$OPT_TARGET" || return 1
		echo "[INFO] Restoring the files of volume $name from snapshot ${id:0:8} to $OPT_TARGET"
		restore_folder "$id" "$folder" "$OPT_TARGET" false || return 1
		echo "[INFO] Files of volume $name restored to $OPT_TARGET"
		return 0
	fi
	volume=$(volume_info "$name")
	if [[ "$volume" == "" ]] ; then
		# Create the volume, with the compose labels recorded in the snapshot tags so that compose adopts it
		tags=$(restic snapshots --json "$id" | jq -c '.[0].tags // [] | map(capture("^(?<key>[^=]+)=(?<value>.*)$")) | from_entries')
		labels=$(echo "$tags" | jq -c 'if .compose_project and .compose_volume then
			{"com.docker.compose.project": .compose_project, "com.docker.compose.volume": .compose_volume} else {} end')
		echo "[INFO] Creating volume $name (labels: $labels)"
		volume=$(docker_api POST /volumes/create -H "Content-Type: application/json" \
			-d "$(jq -nc --arg n "$name" --argjson l "$labels" '{Name: $n, Labels: $l}')")
		if [[ "$(echo "$volume" | jq -r '.Name // empty' 2> /dev/null)" != "$name" ]] ; then
			echo "[ERROR] Unable to create volume $name: $volume"
			return 1
		fi
	else
		if ! list=$(containers_using volume "$name") ; then
			echo "[ERROR] Unable to list the containers using volume $name, nothing restored"
			return 1
		fi
		mapfile -t containers < <(printf '%s' "$list")
	fi
	mountpoint=$(echo "$volume" | jq -r '.Mountpoint')
	echo "[INFO] Restoring volume $name from snapshot ${id:0:8} to $mountpoint"
	restore_folder "$id" "$folder" "$mountpoint" true "${containers[@]}" || return 1
	echo "[INFO] Volume $name restored"
}

function cmd_restore_db {
	parse_options "$@" || return 1
	local container=${ARGS[0]} database=${ARGS[1]} file found container_id code exec_id exit_code
	if [ ${#ARGS[@]} -ne 2 ] ; then usage ; return 1 ; fi
	file="/${OPT_FROM:-$container}—${database}.sql.gz"
	found=$(find_snapshot exact "$file" "database dump $file") || return 1
	if [[ "$OPT_TARGET" != "" ]] ; then
		check_root_fs_writable || return 1
		mkdir -p "/root_fs$OPT_TARGET"
		echo "[INFO] Writing database dump $file from snapshot ${found:0:8} to $OPT_TARGET"
		restic dump "${found%% *}" "$file" | gunzip > "/root_fs$OPT_TARGET${file%.gz}" || return 1
		echo "[INFO] Database dump written to $OPT_TARGET${file%.gz}"
		return 0
	fi
	container_id=$(docker_api GET "/containers/$container/json" | jq -r 'select(.State.Running) | .Id // empty')
	if [[ "$container_id" == "" ]] ; then
		echo "[ERROR] Container $container not found or not running"
		return 1
	fi
	echo "[INFO] Restoring database dump $file from snapshot ${found:0:8} into container $container"
	# Old dumps of MySQL servers contain the GTIDs, which can only be set in a server without GTID history
	restic dump "${found%% *}" "$file" | gunzip | sed '/^SET @@GLOBAL.GTID_PURGED/d' > /tmp/restore.sql
	if [ "${PIPESTATUS[0]}${PIPESTATUS[1]}" != "00" ] ; then
		echo "[ERROR] Unable to read the database dump from the repository"
		rm -f /tmp/restore.sql
		return 1
	fi
	# The database is emptied before, so never use the dump of an interrupted backup
	if ! tail -n 20 /tmp/restore.sql | grep -q -E '^-- (PostgreSQL database dump complete|Dump completed)' ; then
		echo "[ERROR] The database dump is incomplete, nothing was changed (use --target to get the SQL file)"
		rm -f /tmp/restore.sql
		return 1
	fi
	# Copy the SQL file into the container (the Docker API can not pass stdin to an exec without a hijacked connection)
	code=$(tar -C /tmp -cf - restore.sql | docker_api PUT "/containers/$container_id/archive?path=/tmp" \
		-T - -H "Content-Type: application/x-tar" -o /dev/null -w "%{http_code}")
	rm -f /tmp/restore.sql
	if [[ "$code" != "200" ]] ; then
		echo "[ERROR] Unable to copy the database dump into container $container (HTTP status $code)"
		return 1
	fi
	exec_id=$(create_exec "$container_id" "$RESTORE_SCRIPT" /tmp/restore.sql "$database" "$PG_CLEAN_SQL" "$MYSQL_CLEAN_SQL")
	exec_output "$exec_id"
	exit_code=$(docker_api GET "/exec/$exec_id/json" | jq -r '.ExitCode // empty')
	if [[ "$exit_code" != "0" ]] ; then
		echo "[ERROR] Unable to restore the database dump into container $container (exit code $exit_code)"
		return 1
	fi
	echo "[INFO] Database $database restored into container $container"
}

function cmd_browse {
	local i rc=0
	if [ ! -c /dev/fuse ] ; then
		echo "[ERROR] /dev/fuse not available, use ./restore.sh browse (or '--device /dev/fuse --cap-add SYS_ADMIN --security-opt apparmor:unconfined')"
		return 1
	fi
	mkdir -p /mnt/restic
	restic mount /mnt/restic > /tmp/restic_mount.log 2>&1 &
	for i in $(seq 60) ; do
		[ -d /mnt/restic/snapshots ] && break
		sleep 1
	done
	if [ ! -d /mnt/restic/snapshots ] ; then
		echo "[ERROR] Unable to mount the repository"
		cat /tmp/restic_mount.log
		kill %1 2> /dev/null
		return 1
	fi
	if [ $# -gt 0 ] ; then
		"$@"
		rc=$?
	else
		echo "[INFO] The repository is mounted at /mnt/restic. Each snapshot contains one directory, volume or database"
		echo "       dump: ids/ID/... (IDs from the list command), hosts/HOST/TIME/..., tags/container=NAME/TIME/..., tags/extra=NAME/TIME/..."
		echo "       The root fs of the host is /root_fs (to copy files back). Exit the shell to unmount."
		(cd /mnt/restic && bash -i)
	fi
	fusermount -u /mnt/restic
	wait
	return $rc
}

if [[ "$1" =~ ^(help|-h|--help)$ ]] ; then
	usage
	exit 0
fi

# Detect the API version of the Docker daemon (the unversioned /version endpoint works with every version)
if [ ! -S "$DOCKER_SOCKET" ] ; then
	echo "[ERROR] Docker socket $DOCKER_SOCKET not found. Have you mounted it with the following option : '-v /var/run/docker.sock:/var/run/docker.sock:ro' ?"
	exit 1
fi
DOCKER_API_VERSION=$(curl -s --unix-socket "$DOCKER_SOCKET" http://localhost/version | jq -r '.ApiVersion // empty')
if [[ "$DOCKER_API_VERSION" == "" ]] ; then
	echo "[ERROR] Unable to get the API version from the Docker daemon"
	exit 1
fi
echo "[INFO] Using Docker API version $DOCKER_API_VERSION"

# Use the name of the Docker host (instead of the random container id) as hostname for the snapshots
NODE_NAME=$(docker_api GET /info | jq -r '.Name // empty')
if [[ "$NODE_NAME" != "" && "$NODE_NAME" != "$HOSTNAME" ]] ; then
	echo "[INFO] Using Docker host name $NODE_NAME instead of $HOSTNAME as hostname"
	HOSTNAME="$NODE_NAME"
fi

# When used with SFTP set the SSH configuration file
if [[ "$RESTIC_REPOSITORY" = sftp:* ]] ; then
	# Copy the key and make it readable only by the current user to meet SSH security requirements
	if [ ! -r "$SFTP_KEY_FILE" ] ; then
		echo "[ERROR] SSH key file '$SFTP_KEY_FILE' (SFTP_KEY_FILE) not found or not readable"
	fi
	cp "$SFTP_KEY_FILE" /tmp/foreign_host_key
	chmod 400 /tmp/foreign_host_key

	# Initialize the SSH config file with the values provided in the environment
	# (for all hosts: the only SSH connection of this container is the one to the repository)
	mkdir -p /root/.ssh
	echo "Host *" > /root/.ssh/config
	if [[ "$SFTP_PORT" != "" ]] ; then echo "Port $SFTP_PORT" >> /root/.ssh/config ; fi
	echo "IdentityFile /tmp/foreign_host_key" >> /root/.ssh/config
	echo "StrictHostKeyChecking no" >> /root/.ssh/config
fi

# Restore commands (without the check of the repository)
case "$1" in
	list|restore-dir|restore-volume|restore-db|browse)
		command=$1
		shift
		"cmd_${command//-/_}" "$@"
		exit $?
		;;
	""|run-once) ;;
	*)
		echo "[ERROR] Unknown command $1"
		usage
		exit 1
		;;
esac

# Do not start a second backup manually while another one is running (or waiting for the repository)
if [ "$1" == "run-once" ] ; then
	lock_backup || exit 1
fi

# Output of the last restic command, not shared with other processes in this container
RESTIC_LOG=$(mktemp /tmp/restic.XXXXXX)
trap 'rm -f "$RESTIC_LOG"' EXIT

# Report an invalid BACKUP_KEEP already at the start (the backups run nevertheless)
parse_keep

# First check the connection and the repository
check_ok=0
if ! is_true "$NO_CHECK" ; then
	check_repository
	check_ok=$?
fi

# Run the script if everything was fine
if [ $check_ok == 0 ] ; then
	if [ "$1" == "run-once" ] ; then
		# Run only once, mainly for tests purpose
		echo "[INFO] Starting backup immediatly"
		run_backup $HOSTNAME
	else
		# Run everyday at $BACKUP_TIME (HH:MM), or at a random time between 0:00 and 7:00 if not set
		if [[ "$BACKUP_TIME" =~ ^([01]?[0-9]|2[0-3]):[0-5][0-9]$ ]] ; then
			start_time=$BACKUP_TIME
		else
			if [[ "$BACKUP_TIME" != "" ]] ; then
				echo "[WARNING] Invalid BACKUP_TIME '$BACKUP_TIME' (expected HH:MM), using a random time instead"
			fi
			start_time=$(printf "%02d:%02d" $(($RANDOM % 7)) $(($RANDOM % 60)))
		fi
		echo "[INFO] Backup will start at $start_time every day"
		while true ; do
			sleep_until $start_time
			lock_backup wait
			run_backup $HOSTNAME
			unlock_backup
		done
	fi
else
	echo "[ERROR] Unable to check the connection and the repository (error code $check_ok)"
	notify_slack "Unable to connect to repository $RESTIC_REPOSITORY while trying to run the backup on host $HOSTNAME"
	notify_influxdb "error_code=$check_ok"
	notify_graphite error_code=$check_ok
	exit 1
fi

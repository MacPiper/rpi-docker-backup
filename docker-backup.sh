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

# Remember the id of the snapshot created by the last restic backup (from restic_check.log)
SNAPSHOT_IDS=/tmp/snapshot_ids
function record_snapshot {
	grep -oE 'snapshot [0-9a-f]+ saved' restic_check.log | cut -d' ' -f2 >> $SNAPSHOT_IDS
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

# Check the connection to the host and ensure the repository is created
function check_repository {
	# First check the repository
	echo "[INFO] First checking the repository"
	restic check &> restic_check.log
	return_value=$?

	# If it is locked, wait and check again
	sleep_time=10
	while grep -q "repository is already locked" restic_check.log ; do
		echo "[INFO] Repository locked, waiting ... and trying to unlock before trying to check again"
		sleep $(($sleep_time + $RANDOM % 60))
		sleep_time=$(($sleep_time * 2))
		restic unlock
		restic check &> restic_check.log
		return_value=$?
	done

	# If it does not exist, create it (and ignore any other kind of error)
	if grep -q -E 'Is there a repository at the following location|file does not exist' restic_check.log ; then
		echo "[INFO] Repository not found, creating it"
		restic init &> restic_check.log
		return_value=$?
	fi

	cat restic_check.log
	return $return_value
}

# Run restic, retrying while the repository is locked, and report the result
# backup_with_retry DESCRIPTION INPUT_FILE RESTIC_ARGS... (INPUT_FILE is passed on stdin, may be empty)
# Returns 0 on success, otherwise the exit code of restic (3: snapshot created, but some files could not be read)
function backup_with_retry {
	local description=$1 input=${2:-/dev/null} rc
	shift 2
	while true ; do
		restic "$@" < "$input" &> restic_check.log
		rc=$?
		if [ $rc -ne 0 ] && grep -q "repository is already locked" restic_check.log ; then
			echo "[INFO] Repository locked, waiting ... and trying to unlock before trying to backup again"
			sleep $(($RANDOM % 600))
			restic unlock
			continue
		fi
		cat restic_check.log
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

# Backup one directory of the host ; backup_dir DIRECTORY HOSTNAME
function backup_dir {
	# Check if the dir to backup is mounted as a subdirectory of /root_fs inside this container
	if [ ! -d "/root_fs$1" ] ; then
		echo "[ERROR] Directory $1 not found. Have you mounted the root fs from your host with the following option : '-v /:/root_fs:ro' ?"
		return 1
	fi
	backup_with_retry "directory $1" "" backup --host "$2" "/root_fs$1"
}

# Backup one file under another name ; backup_file FILE NAME_IN_SNAPSHOT HOSTNAME
function backup_file {
	backup_with_retry "$2" "$1" backup --host "$3" --stdin --stdin-filename "$2"
}

# Stop or start a container ; control_container NAME stop|start
function control_container {
	if [ "$2" == "stop" ] ; then
		echo "[INFO] Stopping container $1"
	else
		echo "[INFO] Starting container $1"
	fi
	docker_api POST /containers/$1/$2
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
			dd bs=$size count=1 iflag=fullblock 2>/dev/null >&2
		else
			dd bs=$size count=1 iflag=fullblock 2>/dev/null
		fi
	done
}

# Dump a MySQL/MariaDB database inside its container to stdout (errors to stderr)
# The root password is taken from the container's environment (MARIADB_ROOT_PASSWORD, MYSQL_ROOT_PASSWORD
# or the *_FILE variants) inside the container, mariadb-dump is used if available, mysqldump otherwise.
# database_dump_exec CONTAINER_ID DATABASE prints the id of the exec to run with exec_output
DUMP_SCRIPT='pw="${MARIADB_ROOT_PASSWORD:-$MYSQL_ROOT_PASSWORD}"
pwfile="${MARIADB_ROOT_PASSWORD_FILE:-$MYSQL_ROOT_PASSWORD_FILE}"
if [ -z "$pw" ] && [ -n "$pwfile" ] && [ -r "$pwfile" ] ; then pw=$(cat "$pwfile") ; fi
if [ -n "$pw" ] ; then export MYSQL_PWD="$pw" ; fi
if command -v mariadb-dump > /dev/null 2>&1 ; then dump=mariadb-dump ; else dump=mysqldump ; fi
exec $dump -uroot --databases "$1"'
function database_dump_exec {
	local request
	request=$(jq -nc --arg script "$DUMP_SCRIPT" --arg db "$2" \
		'{AttachStdout:true, AttachStderr:true, Tty:false, Cmd:["sh", "-c", $script, "sh", $db]}')
	docker_api POST /containers/$1/exec -H "Content-Type: application/json" -d "$request" | jq -r '.Id // empty'
}

# Run an exec and write its stdout to stdout and its stderr to stderr ; exec_output EXEC_ID
function exec_output {
	docker_api POST /exec/$1/start -H "Content-Type: application/json" -d '{"Detach":false,"Tty":false}' | docker_demux
}

# Print the mountpoint on the host of a volume, given by its name or by its name inside a compose project
# volume_mountpoint NAME [COMPOSE_PROJECT]
function volume_mountpoint {
	local name mountpoint
	for name in "$1" ${2:+"${2}_$1"} ; do
		mountpoint=$(docker_api GET "/volumes/$name" | jq -r '.Mountpoint // empty')
		if [[ "$mountpoint" != "" ]] ; then
			echo "$mountpoint"
			return 0
		fi
	done
	return 1
}

# Find all the directories to backup and call backup_dir for each one
function run_backup {
	count_success=0
	count_failure=0
	start_seconds=$(date +%s)
	: > $SNAPSHOT_IDS

	# List all the containers
	containers=$(docker_api GET /containers/json)
	for container_id in $(echo $containers | jq ".[].Id") ; do
		container=$(echo $containers | jq -c ".[] | select(.Id==$container_id)")

		# Get the name (without the leading slash)
		container_name=$(echo $container | jq -r ".Names | .[0]" | sed 's#^/##')

		# Backup the dirs labelled with "napnap75.backup.dirs" and the volumes labelled with "napnap75.backup.volumes"
		dirs=$(echo $container | jq -r '.Labels["napnap75.backup.dirs"] // empty')
		volumes=$(echo $container | jq -r '.Labels["napnap75.backup.volumes"] // empty')
		project=$(echo $container | jq -r '.Labels["com.docker.compose.project"] // empty')
		for volume_name in $volumes ; do
			mountpoint=$(volume_mountpoint "$volume_name" "$project")
			if [[ "$mountpoint" == "" ]] ; then
				echo "[ERROR] Volume $volume_name of container $container_name not found"
				((++count_failure))
			else
				echo "[INFO] Volume $volume_name of container $container_name is stored in $mountpoint"
				dirs="$dirs $mountpoint"
			fi
		done
		if [[ "${dirs// /}" != "" ]] ; then
			# Stop the container (once for all its dirs and volumes) if labelled with "napnap75.backup.stopstart"
			# (the label without a value or with any value other than false/no/0/off means yes)
			stopstart=$(echo $container | jq -r '.Labels["napnap75.backup.stopstart"] as $v
				| if $v == null or ($v | ascii_downcase | test("^(false|no|0|off)$")) then "false" else "true" end')
			if [[ "$stopstart" == "true" ]] ; then
				control_container $container_name stop
			else
				echo "[INFO] Not stopping container $container_name"
			fi
			for dir_name in $dirs ; do
				echo "[INFO] Backing up dir" $dir_name "for container" $container_name
				backup_dir $dir_name $1
				if [ $? -ne 0 ]; then
					((++count_failure))
				else
					((++count_success))
				fi
			done
			if [[ "$stopstart" == "true" ]] ; then
				control_container $container_name start
			fi
		fi

		# Backup the databases labelled with "napnap75.backup.databases"
		databases=$(echo $container | jq -r '.Labels["napnap75.backup.databases"] // empty')
		container_id=$(echo $container_id | sed "s/\"//g")
		for database_name in $databases ; do
			echo "[INFO] Backing up database" $database_name "for container" $container_name
			exec_id=$(database_dump_exec $container_id $database_name)
			exec_output $exec_id 2> /tmp/database_backup.err | gzip > /tmp/database_backup.gz
			exit_code=$(docker_api GET /exec/$exec_id/json | jq -r '.ExitCode // empty')
			if [[ "$exit_code" != "0" ]]; then
				echo "[ERROR] Unable to backup database $database_name from container $container_name (exit code $exit_code)"
				cat /tmp/database_backup.err
				((++count_failure))
			else
				backup_file /tmp/database_backup.gz ${container_name}—${database_name}.sql.gz $1
				if [ $? -ne 0 ]; then
					((++count_failure))
				else
					((++count_success))
				fi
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

	echo "[INFO] Removing old snapshots"
	restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 75 --prune
}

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
if [[ "$NODE_NAME" != "" ]] ; then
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
			run_backup $HOSTNAME
		done
	fi
else
	echo "[ERROR] Unable to check the connection and the repository (error code $check_ok)"
	notify_slack "Unable to connect to repository $RESTIC_REPOSITORY while trying to run the backup on host $HOSTNAME"
	notify_influxdb "error_code=$check_ok"
	notify_graphite error_code=$check_ok
	exit 1
fi

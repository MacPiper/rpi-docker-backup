#!/bin/bash

DOCKER_SOCKET=/var/run/docker.sock

# Call the Docker Engine API: docker_api METHOD PATH [curl options...]
# Uses the API version of the Docker daemon (DOCKER_API_VERSION, detected at startup)
function docker_api {
	local method=$1 path=$2
	shift 2
	curl -s --unix-socket "$DOCKER_SOCKET" -X "$method" "$@" "http://localhost/v${DOCKER_API_VERSION}${path}"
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
	while grep -q "repository is already locked by" restic_check.log ; do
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

# Backup one directory using Restic
function backup_dir {
	# Check if the dir to backup is mounted as a subdirectory of /root inside this container
	if [ -d "/root_fs$1" ] ; then
		while true ; do
			restic --host $2 backup /root_fs$1 &> restic_check.log
			if [ $? -ne 0 ]; then
				if grep -q "repository is already locked by" restic_check.log ; then
					echo "[INFO] Repository locked, waiting ... and trying to unlock before trying to backup again"
					sleep $(($RANDOM % 600))
					restic unlock
					continue
				else
					echo "[ERROR] Unable to create repository"
					cat restic_check.log
					return $?
				fi
			else
				cat restic_check.log
				return 0
			fi
		done
	else
		echo "[ERROR] Directory $1 not found. Have you mounted the root fs from your host with the following option : '-v /:/root_fs:ro' ?"
		return -1
	fi
}

# Backup one file using Restic
function backup_file {
	while true ; do
		cat $1 | restic backup --host $3 --stdin --stdin-filename $2 &> restic_check.log
		if [ $? -ne 0 ]; then
			if grep -q "repository is already locked by" restic_check.log ; then
				echo "[INFO] Repository locked, waiting ... and trying to unlock before trying to backup again"
				sleep $(($RANDOM % 600))
				restic unlock
				continue
			else
				echo "[ERROR] Unable to create repository"
				cat restic_check.log
				return $?
			fi
		else
			cat restic_check.log
			return 0
		fi
	done
}

function control_container {
	docker_api POST /containers/$1/$2
	echo "[INFO] "$2"(p)ing container" $1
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
			stopstart=$(echo $container | jq '.Labels | has("napnap75.backup.stopstart")')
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
		if $(echo $container | jq ".Labels | has(\"napnap75.backup.databases\")") ; then
			container_id=$(echo $container_id | sed "s/\"//g")
			database_password=$(docker_api GET /containers/$container_id/json | jq -r ".Config.Env[] | match(\"MYSQL_ROOT_PASSWORD=(.*)\") | .captures[0].string")
			for database_name in $(echo $container | jq -r ".Labels | .[\"napnap75.backup.databases\"]") ; do
				echo "[INFO] Backing up database" $database_name "for container" $container_name
				if [[ "$database_password" != "" ]] ; then
					exec_id=$(docker_api POST /containers/$container_id/exec -H "Content-Type: application/json" -d '{"AttachStdout":true,"AttachStderr":true,"Tty":true,"Cmd":["/bin/bash", "-c", "mysqldump -p'$database_password' --databases '$database_name'"]}' | jq ".Id" | sed "s/\"//g")
				else
					exec_id=$(docker_api POST /containers/$container_id/exec -H "Content-Type: application/json" -d '{"AttachStdout":true,"AttachStderr":true,"Tty":true,"Cmd":["/bin/bash", "-c", "mysqldump --databases '$database_name'"]}' | jq ".Id" | sed "s/\"//g")
				fi
				docker_api POST /exec/$exec_id/start -H "Content-Type: application/json" -d '{"Detach":false,"Tty":false}' | gzip > /tmp/database_backup.gz
				exit_code=$(docker_api GET /exec/$exec_id/json | jq ".ExitCode")
				if [ $exit_code -ne 0 ]; then
					echo "[ERROR] Unable to backup database $database_name from container $container_name"
					cat /tmp/database_backup.gz | gzip -d
					((++count_failure))
				else
					backup_file /tmp/database_backup.gz ${container_name}—${database_name}.sql.gz $1
					if [ $? -ne 0 ]; then
						((++count_failure))
					else
						((++count_success))
					fi
				fi
				rm /tmp/database_backup.gz
			done
		fi
	done

	if [[ "$SLACK_URL" != "" ]] ; then
		curl -s -X POST --data-urlencode "payload={\"username\": \"rpi-docker-backup\", \"icon_emoji\": \":dvd:\", \"text\": \"Backup finished on host $HOSTNAME : $count_success succeeded, $count_failure failed\"}" $SLACK_URL
	fi
	if [[ "$INFLUXDB_URL" != "" ]] ; then
		curl -s -X POST --data-binary "backups,host=$HOSTNAME success=$count_success,failure=$count_failure" $INFLUXDB_URL
	fi

	echo "Remove old snapshots"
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
	cp $SFTP_KEY /tmp/foreign_host_key
	chmod 400 /tmp/foreign_host_key
	SFTP_KEY=/tmp/foreign_host_key

	# Initialize the SSH config file with the values provided in the environment
	mkdir -p /root/.ssh
	echo "Host $SFTP_HOST" > /root/.ssh/config
	if [[ "$SFTP_PORT" != "" ]] ; then echo "Port $SFTP_PORT" >> /root/.ssh/config ; fi
	echo "IdentityFile $SFTP_KEY" >> /root/.ssh/config
	echo "StrictHostKeyChecking no" >> /root/.ssh/config
fi

# First check the connection and the repository
check_ok=0
if [[ "$NO_CHECK" != "true" ]] ; then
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
	if [[ "$SLACK_URL" != "" ]] ; then
		curl -s -X POST --data-urlencode "payload={\"username\": \"rpi-docker-backup\", \"icon_emoji\": \":dvd:\", \"text\": \"Unable to connect to repository $RESTIC_REPOSITORY while trying to run the backup on host $HOSTNAME\"}" $SLACK_URL
	fi
	if [[ "$INFLUXDB_URL" != "" ]] ; then
		curl -s -X POST --data-binary "backups,host=$HOSTNAME error_code=$check_ok" $INFLUXDB_URL
	fi
	exit 1
fi

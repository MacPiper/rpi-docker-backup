build:
	docker build --pull -t napnap75/rpi-docker-backup:dev .

# Rebuild with the current Alpine base image (and its restic) and restart the backup container
update:
	docker compose build --pull
	docker compose up -d

test-init:
	echo "1234567890" > restic_pass
	mkdir -p backup
	touch backup/file

test-local: test-init
	docker run --rm -v /tmp/restic_repo:/restic_repo -e "RESTIC_REPOSITORY=/restic_repo" -v $(PWD)/restic_pass:/restic_pass -e "RESTIC_PASSWORD_FILE=/restic_pass" --name docker-backup-local --label "napnap75.backup.dirs=$(PWD)/backup" -v /var/run/docker.sock:/var/run/docker.sock:ro -v /:/root_fs:ro napnap75/rpi-docker-backup:dev /bin/docker-backup.sh run-once
	docker run --rm -v /tmp/restic_repo:/restic_repo -e "RESTIC_REPOSITORY=/restic_repo" -v $(PWD)/restic_pass:/restic_pass -e "RESTIC_PASSWORD_FILE=/restic_pass" --name docker-backup-local napnap75/rpi-docker-backup:dev restic snapshots

run-bash:
	docker run --rm -it -v /tmp/restic_repo:/restic_repo -e "RESTIC_REPOSITORY=/restic_repo" -v $(PWD)/restic_pass:/restic_pass -e "RESTIC_PASSWORD_FILE=/restic_pass" --name docker-backup-local --label "napnap75.backup.dirs=$(PWD)/backup" -v /var/run/docker.sock:/var/run/docker.sock:ro -v /:/root_fs:ro napnap75/rpi-docker-backup:dev bash

# Interactive shell in the container instead of the backup loop, with the real
# configuration from docker-compose.yml/.env (e.g. to run 'bash -x /bin/docker-backup.sh run-once')
shell:
	docker compose run --rm --build docker-backup bash

# Run a single backup with the real configuration and trace output
debug-once:
	docker compose run --rm --build docker-backup bash -x /bin/docker-backup.sh run-once

clean:
	rm -fr restic_pass backup

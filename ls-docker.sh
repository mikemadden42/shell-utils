#!/bin/sh

# Records the Docker and Compose versions in ~/docker.txt. Compose v2 is the
# "docker compose" plugin; the standalone v1 docker-compose is included only
# where it is still installed.
command -v docker >/dev/null || {
	echo "Error: required command not found: docker" >&2
	exit 1
}

{
	docker --version 2>&1
	echo
	docker compose version 2>&1
	echo
	if command -v docker-compose >/dev/null; then
		docker-compose --version 2>&1
		echo
	fi
} >~/docker.txt

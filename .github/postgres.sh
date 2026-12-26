#!/bin/bash
# Install a version of PostgreSQL, and any other packages, without starting it: .github/postgres.sh 17 [package...]
set -euo pipefail
sudo apt-get update -qq && sudo apt-get install -y -qq postgresql-common
sudo sed -i 's/^#\?create_main_cluster.*/create_main_cluster = false/' /etc/postgresql-common/createcluster.conf
sudo /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y
sudo apt-get install -y -qq "postgresql-$1" "${@:2}"

#!/usr/bin/env bash
# $1 = OS
# $2 = OMD version: master (daily; alias nightly), latest (stable), a release
#      like 5.80, or a dated daily like 5.81.20261126

# script must fail on errors, otherwise build would just continue and result in a broken image
set -e
set -x

function main() {
  VERSION=$2
  case $VERSION in
    nightly) VERSION=master;;
    master|latest|[0-9]*.[0-9]*) ;;
    *) { echo "OMD_VERSION '$VERSION' is invalid: use master (alias nightly), latest, a release like 5.80, or a dated daily like 5.81.20261126 (only the most recent dailies stay in the repository)" >&2; exit 1; };;
  esac

  case $1 in
    rocky)  install_omd_rocky  $VERSION;;
    debian) install_omd_debian $VERSION;;
    *) { echo "$1: Unknown OS type!"; exit 1; }
  esac

  normalize_omd_units "$1"

  # Logrotate settings
  find /omd/versions/default/skel/etc/logrotate.d -type f -exec sed -i 's/rotate [0-9]*/rotate 0/' {} \;
}

function pkgName() {
  case $1 in
    "master")
      echo "omd-labs-edition-daily"
      ;;
    "latest")
      echo "omd-labs-edition"
      ;;
    *)
      echo "omd-${1}-labs-edition"
      ;;
  esac
}

function normalize_omd_units() {
  case $1 in
    rocky)  units='sshd.service crond.service httpd.service';;
    debian) units='ssh.service cron.service apache2.service';;
    *) { echo "$1: Unknown OS type!"; exit 1; }
  esac
  systemctl unmask omd.service
  systemctl enable omd.service omd-ready.service $units
  # A live installation may already have a running system database. Disabling
  # it changes the next boot without interrupting that existing service.
  if [ -e /usr/lib/systemd/system/mariadb.service ] || [ -e /lib/systemd/system/mariadb.service ]; then
    systemctl disable mariadb.service
  fi
  for unit in mariadb.socket mariadb-extra.socket; do
    if [ -e "/usr/lib/systemd/system/$unit" ] || [ -e "/lib/systemd/system/$unit" ]; then
      systemctl disable "$unit"
    fi
  done
  mkdir -p /etc/omd-labs
  printf '%s\n' $units omd.service > /etc/omd-labs/required-units
  test "$(readlink -f /etc/systemd/system/multi-user.target.wants/omd.service)" = /usr/lib/systemd/system/omd.service
}

function install_omd_rocky() {
  VERSION=$1
  PACKAGENAME=`pkgName $VERSION`

  # -y: non-interactive, symmetric with install_common.sh's `dnf -y update`.
  # A bare `yum update` prompts "Is this ok [y/N]:" whenever a baseos
  # point release landed in the mirror between the base stage's update pass
  # and this layer (mirror sync skew) - with stdin at EOF in a build the
  # prompt aborts the transaction (EMPIRICAL 2026-11-17: the el10_3.24
  # util-linux release broke the amd64 master test build exactly here).
  yum -y update
  yum -y install $PACKAGENAME
  test -f /usr/bin/ping && chmod +s /usr/bin/ping
}

function install_omd_debian() {
  VERSION=$1
  PACKAGENAME=`pkgName $VERSION`

  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y ${PACKAGENAME}
  # Debian's default Exim listener includes ::1, while this image disables
  # IPv6 on loopback. Preserve customized listener configurations.
  if grep -Fxq "dc_local_interfaces='127.0.0.1 ; ::1'" /etc/exim4/update-exim4.conf.conf 2>/dev/null; then
    sed -i "s/^dc_local_interfaces='127.0.0.1 ; ::1'$/dc_local_interfaces='127.0.0.1'/" /etc/exim4/update-exim4.conf.conf
    update-exim4.conf
  fi
  apt-get clean

  rm -rf /var/lib/apt/lists/*
  if [ ! -d /run/systemd/system ]; then
    rm -rf /tmp/* /var/tmp/*
  fi
}


main $@

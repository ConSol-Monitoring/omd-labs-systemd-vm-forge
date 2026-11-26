#!/usr/bin/env bash
# $1 = OS
# $2 = OMD version (master/latest/vX.XX)

# script must fail on errors, otherwise build would just continue and result in a broken image
set -e
set -x

function main() {
  BRANCH=$2
  BRANCH=${BRANCH#refs/heads/}
  BRANCH=${BRANCH#v}

  case $1 in
    rocky)  install_omd_rocky  $BRANCH;;
    debian) install_omd_debian $BRANCH;;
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

function repoVersion() {
  if [ "x$1" == "xlatest" ] || [[ "x$1" =~ [0-9].[0-9]{2} ]]; then
    echo "stable"
  else
    echo "testing"
  fi
}

function normalize_omd_units() {
  # An older image may still have the project controller enabled. Disable it
  # before restoring the package service so both do not start on the next boot.
  if [ -f /usr/lib/systemd/system/omd-site.service ] &&
     grep -Fq 'ExecStart=/usr/local/bin/omd-site-start' /usr/lib/systemd/system/omd-site.service; then
    systemctl disable omd-site.service
  fi
  # Remove the old project's alias without changing the package unit.
  if [ -L /etc/systemd/system/omd.service ] &&
     [ "$(readlink -f /etc/systemd/system/omd.service)" = /usr/lib/systemd/system/omd-site.service ]; then
    rm /etc/systemd/system/omd.service
  fi

  case $1 in
    rocky)  units='sshd.service crond.service httpd.service';;
    debian) units='ssh.service cron.service apache2.service';;
    *) { echo "$1: Unknown OS type!"; exit 1; }
  esac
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
  REPOVERSION=`repoVersion $VERSION`

  # Stage 2 base images already carry the lab channel repo. Its .repo file is
  # %config(noreplace), so RPM preserves stale local edits during reinstall.
  # Download first so a failed refresh does not remove the existing definition.
  REPO_RPM=$(mktemp --suffix=.rpm)
  trap 'rm -f "$REPO_RPM"' EXIT
  curl -fsS -o "$REPO_RPM" "https://labs.consol.de/repo/${REPOVERSION}/rhel10/x86_64/labs-consol-${REPOVERSION}.rhel10.noarch.rpm"
  rm -f "/etc/yum.repos.d/labs-consol-${REPOVERSION}.repo"
  rpm -Uvh --replacepkgs "$REPO_RPM"
  rm -f "$REPO_RPM"
  trap - EXIT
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
  REPOVERSION=`repoVersion $VERSION`

  export DEBIAN_FRONTEND=noninteractive
  KEY_FILE=/etc/apt/trusted.gpg.d/monitoring-repo-consol-de-gpg-2026.asc
  # Older bases may have stale repository metadata or key material. Refresh
  # both before resolving the selected channel; keep the same scoped trust
  # form used by the base image's stable/testing definitions.
  curl -fsS "https://labs.consol.de/repo/stable/monitoring-repo-consol-de-gpg-2026.asc" -o "$KEY_FILE"
  echo "deb [signed-by=$KEY_FILE] http://labs.consol.de/repo/${REPOVERSION}/debian $(lsb_release -cs) main" > /etc/apt/sources.list.d/labs-consol-${REPOVERSION}.list
  apt-get update
  apt-get install -y ${PACKAGENAME}
  # Debian's default Exim listener includes ::1, while this image disables
  # IPv6 on loopback. Preserve customized listener configurations.
  if grep -Fxq "dc_local_interfaces='127.0.0.1 ; ::1'" /etc/exim4/update-exim4.conf.conf 2>/dev/null; then
    sed -i "s/^dc_local_interfaces='127.0.0.1 ; ::1'$/dc_local_interfaces='127.0.0.1'/" /etc/exim4/update-exim4.conf.conf
    update-exim4.conf
  fi
  apt-get clean

  rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*
}


main $@

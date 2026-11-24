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
  # Remove the package's all-sites unit enablement and any shadowing alias,
  # then activate the chassis site controller and supported base units.
  # Leave the package-owned vendor omd.service file untouched.
  rm -f /etc/systemd/system/omd.service \
        /etc/systemd/system/multi-user.target.wants/omd.service

  case $1 in
    rocky)  systemctl enable omd-site.service omd-ready.service sshd httpd crond;;
    debian) systemctl enable omd-site.service omd-ready.service ssh apache2 cron;;
    *) { echo "$1: Unknown OS type!"; exit 1; }
  esac

  test -L /etc/systemd/system/omd.service
  test "$(readlink -f /etc/systemd/system/omd.service)" = /usr/lib/systemd/system/omd-site.service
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
  apt-get clean

  rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*
}


main $@

# Systemd service policy

The base image enables the independent `omd-ready.service`, SSH, cron and the
system Apache front end. Rocky uses `sshd.service`, `crond.service` and
`httpd.service`; Debian uses `ssh.service`, `cron.service` and
`apache2.service`. `/etc/omd-labs/required-units` records the applicable
stage and distribution's required units.

Installing OMD enables its unmodified package `omd.service` and adds it to
the next-boot required-unit manifest. Its oneshot lifecycle starts and stops
all sites according to OMD's AUTOSTART settings. The package unit's active
state is a cached startup result; use `omd status` for current site health.
The installer disables the recognized former single-site controller and leaves
system MariaDB disabled for the next boot without stopping a database already
running during a live installation. `getty@tty1.service` is disabled in the
container.

`omd-ready.service` runs independently of the required units' start jobs. Its
startup decision is exposed by `systemctl is-active omd-ready`. By default it
uses service states; optional strict mode uses OMD's own site status. The
watchdog is the only unit with the container-fatal failure action, so a later
service failure leaves the container running for inspection. Its transient
backstop is configured from `OMD_READY_TIMEOUT` before systemd starts. See
[README startup readiness](../README.md#startup-readiness-and-failures).

Third-party APKs placed in gbos/apps/ are installed with pm at boot_completed by usb/apps_install.sh
(hook.sh queues the gbos_apps_install service when this folder holds any *.apk). Each APK is
re-installed only when its sha256 changes; stamps live at /data/local/tmp/.gbos-app-<name>.sha256.
Log: gbos/logs/boot-N/apps-install.txt.

This folder is empty by default (no third-party APKs are bundled in this fork).
Only freely-licensed APKs belong here (the repo is public). Nothing here is a Google OS binary.

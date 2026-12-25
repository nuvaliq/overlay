#!/bin/bash
. "${OVERLAY_STARTUP_ROOT:-}/usr/local/lib/onlyoffice/startup/startup-resources.sh" || exit $?

if [ "${OVERLAY_STARTUP_CALL:-0}" != 1 ]; then
  overlay_resources_lock || exit $?
  OVERLAY_RESOURCES_PATH=upstream
  OVERLAY_RESOURCES_REASON='manual font generation'
fi
overlay_resources_ready pending || exit $?
overlay_resources_remove_set || exit $?
"${OVERLAY_STARTUP_ROOT:-}/usr/bin/documentserver-generate-allfonts.sh" "$@" || exit $?
if [ "${OVERLAY_STARTUP_CALL:-0}" != 1 ]; then
  documentserver-static-gzip.sh "$@" || exit $?
  overlay_resources_check_outputs || exit $?
  overlay_resources_ready final || exit $?
fi

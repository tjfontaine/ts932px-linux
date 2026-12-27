#!/bin/sh
# ZED zedlet (all events): a one-line record of every ZFS event on ts-state, and the kernel log for
# the ones a person should see (vdev state changes, I/O and checksum errors, scrub/resilver results).
# Alerting comes from the metrics (ts-nas-metrics zfs); this keeps the timeline for the drills.
line="$(date -u +%FT%TZ) ${ZEVENT_CLASS:-?} pool=${ZEVENT_POOL:-} vdev=${ZEVENT_VDEV_PATH:-} state=${ZEVENT_VDEV_STATE_STR:-} eid=${ZEVENT_EID:-}"
echo "$line" >> /var/log/zed-events.log
case ${ZEVENT_SUBCLASS:-} in
  statechange|io|checksum|data|scrub_finish|resilver_start|resilver_finish|scrub_start|vdev_remove|pool_import|deadman)
    echo "zed: $line" > /dev/kmsg 2>/dev/null ;;
esac
exit 0

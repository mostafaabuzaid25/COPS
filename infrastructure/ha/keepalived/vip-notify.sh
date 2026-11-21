#!/usr/bin/env bash
# keepalived notify — record VIP transitions for audit + alerting.
# Called as: vip-notify.sh <group|instance> <name> <state>
set -u
TAG="cops-vip"
logger -t "$TAG" "vip_transition name=${2:-VI_CA} state=${3:-unknown} host=$(hostname -s)"
case "${3:-}" in
  MASTER) : ;;
  BACKUP|FAULT) : ;;
esac
exit 0

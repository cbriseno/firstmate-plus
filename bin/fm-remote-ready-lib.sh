#!/usr/bin/env bash
# Parse the branch claim shared by a remote ship's live done note, its terminal
# receipt producer and the mirrored landing consumer. The caller supplies only
# the note, before any structured fields appended by the producer.

# The sourcing caller reads the parsed branch and head.
# shellcheck disable=SC2034
fm_remote_ready_claim() {  # <note> -> FM_REMOTE_READY_BRANCH, FM_REMOTE_READY_HEAD
  local note=$1 detail branch
  local claim='^ready in branch ([^[:space:]]+)( (.*))?$'
  local reserved='(^|[[:space:]])((mode|yolo|head|return|report)=|ready[[:space:]]+in[[:space:]]+branch([[:space:]]|$))'
  local explicit_head='^at ([0-9a-f]{40})[.]?([[:space:]]|$)'
  FM_REMOTE_READY_BRANCH=''
  FM_REMOTE_READY_HEAD=''
  [[ "$note" != *[[:cntrl:]]* && "$note" =~ $claim ]] || return 1
  branch=${BASH_REMATCH[1]} detail=${BASH_REMATCH[3]:-}
  [[ ! "$detail" =~ $reserved ]] || return 1
  if [[ "$detail" = 'at '* ]]; then
    [[ "$detail" =~ $explicit_head ]] || return 1
    FM_REMOTE_READY_HEAD=${BASH_REMATCH[1]}
  fi
  FM_REMOTE_READY_BRANCH=$branch
}

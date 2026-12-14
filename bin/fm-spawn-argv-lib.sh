#!/usr/bin/env bash
# Parse spawn argv without dispatching or acquiring locks. The launcher keeps
# the original argv and owns all home, profile, capacity and launch checks.
# shellcheck disable=SC2034 # Parsed fields are outputs for fm-spawn.sh.

fm_spawn_parse_arguments() {
  local a want_value='' other_kind=0 index=-1
  HOST_PATHS=()
  KIND=ship
  KIND_SET=0
  INSTALLATION=0
  HARNESS_ARG=
  MODEL=
  EFFORT=
  BACKEND_ARG=
  MODE=
  YOLO=
  BRANCH_PREFIX=fm/
  TRACEPARENT_ARG=
  HARNESS_SET=0
  MODEL_SET=0
  EFFORT_SET=0
  BACKEND_SET=0
  MODE_SET=0
  YOLO_SET=0
  BRANCH_PREFIX_SET=0
  BASE_BRANCH=
  BASE_BRANCH_SET=0
  LOCAL_BASE_COMMIT=
  LOCAL_BASE_SET=0
  UPSTREAM_CONSENT=
  UPSTREAM_CONSENT_SET=0
  TRACEPARENT_SET=0
  RELAUNCH=0
  CATEGORY_OVERRIDE=0
  # Opt-in only: exact-resume presentation-order lock waits instead of refusing.
  # Absent/unset keeps upstream refuse-on-contention. See header.
  HERDR_RESUME_LOCK_WAIT=0
  POS=()
  PROJECT_ARG_INDEX=
  for a in "$@"; do
    index=$((index + 1))
    if [ -n "$want_value" ]; then
      case "$a" in
      --*)
        echo "error: --$want_value requires a value" >&2
        return 1
        ;;
      esac
      case "$want_value" in
      path) HOST_PATHS+=("$a") ;;
      harness)
        HARNESS_ARG=$a
        HARNESS_SET=1
        ;;
      model)
        MODEL=$a
        MODEL_SET=1
        ;;
      effort)
        EFFORT=$a
        EFFORT_SET=1
        ;;
      backend)
        BACKEND_ARG=$a
        BACKEND_SET=1
        ;;
      mode)
        MODE=$a
        MODE_SET=1
        ;;
      yolo)
        YOLO=$a
        YOLO_SET=1
        ;;
      branch-prefix)
        BRANCH_PREFIX=$a
        BRANCH_PREFIX_SET=1
        ;;
      local-base-commit) LOCAL_BASE_COMMIT=$a; LOCAL_BASE_SET=1 ;;
      base-branch)
        BASE_BRANCH=$a
        BASE_BRANCH_SET=1
        ;;
      upstream-consent)
        UPSTREAM_CONSENT=$a
        UPSTREAM_CONSENT_SET=1
        ;;
      traceparent)
        TRACEPARENT_ARG=$a
        TRACEPARENT_SET=1
        ;;
      *)
        echo "error: internal parser state for --$want_value" >&2
        return 1
        ;;
      esac
      want_value=
      continue
    fi
    case "$a" in
    --host) KIND=host; KIND_SET=1; other_kind=1 ;;
    --installation) INSTALLATION=1 ;;
    --path) want_value=path ;;
    --path=*) HOST_PATHS+=("${a#--path=}") ;;
    --scout)
      KIND=scout
      KIND_SET=1
      ;;
    --secondmate)
      KIND=secondmate
      KIND_SET=1
      other_kind=1
      ;;
    --relaunch) RELAUNCH=1 ;;
    --category-override) CATEGORY_OVERRIDE=1 ;;
    --herdr-resume-lock-wait) HERDR_RESUME_LOCK_WAIT=1 ;;
    --harness) want_value=harness ;;
    --harness=*)
      HARNESS_ARG=${a#--harness=}
      HARNESS_SET=1
      ;;
    --model) want_value=model ;;
    --model=*)
      MODEL=${a#--model=}
      MODEL_SET=1
      ;;
    --effort) want_value=effort ;;
    --effort=*)
      EFFORT=${a#--effort=}
      EFFORT_SET=1
      ;;
    --backend) want_value=backend ;;
    --backend=*)
      BACKEND_ARG=${a#--backend=}
      BACKEND_SET=1
      ;;
    --mode) want_value=mode ;;
    --mode=*)
      MODE=${a#--mode=}
      MODE_SET=1
      ;;
    --yolo) want_value=yolo ;;
    --yolo=*)
      YOLO=${a#--yolo=}
      YOLO_SET=1
      ;;
    --branch-prefix) want_value="branch-prefix" ;;
    --branch-prefix=*)
      BRANCH_PREFIX=${a#--branch-prefix=}
      BRANCH_PREFIX_SET=1
      ;;
    --local-base-commit) want_value=local-base-commit ;;
    --local-base-commit=*) LOCAL_BASE_COMMIT=${a#--local-base-commit=}; LOCAL_BASE_SET=1 ;;
    --base-branch) want_value="base-branch" ;;
    --base-branch=*)
      BASE_BRANCH=${a#--base-branch=}
      BASE_BRANCH_SET=1
      ;;
    --upstream-consent) want_value="upstream-consent" ;;
    --upstream-consent=*)
      UPSTREAM_CONSENT=${a#--upstream-consent=}
      UPSTREAM_CONSENT_SET=1
      ;;
    --traceparent) want_value=traceparent ;;
    --traceparent=*)
      TRACEPARENT_ARG=${a#--traceparent=}
      TRACEPARENT_SET=1
      ;;
    *)
      POS+=("$a")
      [ "${#POS[@]}" -ne 2 ] || PROJECT_ARG_INDEX=$index
      ;;
    esac
  done
  [ -z "$want_value" ] || {
    echo "error: --$want_value requires a value" >&2
    return 1
  }
  [ "$HARNESS_SET" -eq 0 ] || [ -n "$HARNESS_ARG" ] || {
    echo "error: --harness requires a non-empty value" >&2
    return 1
  }
  [ "$MODEL_SET" -eq 0 ] || [ -n "$MODEL" ] || {
    echo "error: --model requires a non-empty value" >&2
    return 1
  }
  [ "$EFFORT_SET" -eq 0 ] || [ -n "$EFFORT" ] || {
    echo "error: --effort requires a non-empty value" >&2
    return 1
  }
  [ "$BACKEND_SET" -eq 0 ] || [ -n "$BACKEND_ARG" ] || {
    echo "error: --backend requires a non-empty value" >&2
    return 1
  }
  [ "$MODE_SET" -eq 0 ] || [ -n "$MODE" ] || {
    echo "error: --mode requires a non-empty value" >&2
    return 1
  }
  [ "$YOLO_SET" -eq 0 ] || [ -n "$YOLO" ] || {
    echo "error: --yolo requires a non-empty value" >&2
    return 1
  }
  [ "$UPSTREAM_CONSENT_SET" -eq 0 ] || [ -n "$UPSTREAM_CONSENT" ] || {
    echo "error: --upstream-consent requires a non-empty <host>/<owner>/<repo> value" >&2
    return 1
  }
  [ "$TRACEPARENT_SET" -eq 0 ] || [ -n "$TRACEPARENT_ARG" ] || {
    echo "error: --traceparent requires a non-empty value" >&2
    return 1
  }
  if [ "$INSTALLATION" -eq 1 ]; then
    if [ "$KIND" != scout ] || [ "$other_kind" -eq 1 ] || [ "$RELAUNCH" -eq 1 ] || [ "$BASE_BRANCH_SET" -eq 1 ]; then
      echo 'error: --installation requires a fresh --scout without a base branch' >&2
      return 2
    fi
    if [ "${#POS[@]}" -ne 1 ]; then
      echo 'error: --installation takes one scout task id and no project' >&2
      return 2
    fi
    if [ "${#HOST_PATHS[@]}" -ne 0 ]; then
      echo 'error: installation audits do not take host paths' >&2
      return 2
    fi
  fi

  if [ "$LOCAL_BASE_SET" -eq 1 ]; then
    if [ "$KIND" != ship ] || [ "$MODE" != local-only ] || [ "$RELAUNCH" != 0 ] ||
       [ "$INSTALLATION" != 0 ] || [ "$BASE_BRANCH_SET" != 0 ] ||
       [[ ! "$LOCAL_BASE_COMMIT" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
      echo "error: --local-base-commit requires a full commit ID and a fresh local-only ship without --base-branch" >&2
      return 1
    fi
  fi
  # A parent-delivered carrier replaces this home's own resolution, so it is
  # refused unless it is a secondmate spawn carrying a strictly valid W3C value.
  # Nothing else may reach the pane's TRACEPARENT export.
  if [ "$TRACEPARENT_SET" -eq 1 ]; then
    [ "$KIND" = secondmate ] || {
      echo "error: --traceparent applies only to --secondmate spawns; every other spawn resolves its own carrier from this home's frozen trace-context decision" >&2
      return 1
    }
    fm_trace_context_valid "$TRACEPARENT_ARG" || {
      echo "error: --traceparent is not a valid W3C traceparent" >&2
      return 1
    }
  fi
  case "$EFFORT" in
  '' | default | low | medium | high | xhigh | max | ultra) ;;
  *)
    echo "error: --effort must be one of default, low, medium, high, xhigh, max, ultra" >&2
    return 1
    ;;
  esac

  # --relaunch reuses an existing task's endpoint, worktree, project, and kind,
  # so every axis this block resolves for a fresh spawn instead comes from that
  # task's own durable record below. Contradicting it on the command line is a
  # refusal rather than a silently-ignored flag.
  if [ "$RELAUNCH" -eq 1 ]; then
    [ "$BACKEND_SET" -eq 0 ] || {
      echo "error: --relaunch reuses the task's recorded backend; --backend cannot override it" >&2
      return 1
    }
    [ "$KIND_SET" -eq 0 ] || {
      echo "error: --relaunch reuses the task's recorded kind; --scout/--secondmate cannot override it" >&2
      return 1
    }
    [ "$MODE_SET" -eq 0 ] || {
      echo "error: --relaunch reuses the task's recorded delivery mode; --mode cannot override it" >&2
      return 1
    }
    [ "$YOLO_SET" -eq 0 ] || {
      echo "error: --relaunch reuses the task's recorded yolo posture; --yolo cannot override it" >&2
      return 1
    }
    [ "$BRANCH_PREFIX_SET" -eq 0 ] || {
      echo "error: --relaunch reuses the task's recorded ship branch; --branch-prefix cannot override it" >&2
      return 1
    }
    [ "$BASE_BRANCH_SET" -eq 0 ] || {
      echo "error: --relaunch reuses the task's recorded base branch; --base-branch cannot override it" >&2
      return 1
    }
    [ "$UPSTREAM_CONSENT_SET" -eq 0 ] || {
      echo "error: --relaunch reuses the task's recorded upstream consent; --upstream-consent cannot override it" >&2
      return 1
    }
  else
    # Delivery contract (SUPERVISOR.md section 7). A ship task's mode and yolo are
    # firstmate's per-task decision, so they are required and closed-set validated
    # here rather than resolved from the project registry. Scouts deliver a report
    # and record no delivery posture; secondmate spawns hardcode theirs.
    if [ "$KIND" = ship ]; then
      [ "$MODE_SET" -eq 1 ] || {
        echo "error: ship spawns require --mode <no-mistakes|direct-PR|local-only>; resolve it at intake from the captain's instruction and the project's registered posture in data/projects.md" >&2
        return 1
      }
      [ "$YOLO_SET" -eq 1 ] || {
        echo "error: ship spawns require --yolo <on|off>; it is this task's merge authority, not a project lookup" >&2
        return 1
      }
      case "$MODE" in
      no-mistakes | direct-PR | local-only) ;;
      no-mistakes-prod-only)
        echo "error: no-mistakes-prod-only is a registry policy, not a task mode; classify this task's surface and resolve it to no-mistakes or direct-PR at intake" >&2
        return 1
        ;;
      *)
        echo "error: --mode must be one of no-mistakes, direct-PR, local-only (got '$MODE')" >&2
        return 1
        ;;
      esac
      case "$YOLO" in
      on | off) ;;
      *)
        echo "error: --yolo must be on or off (got '$YOLO')" >&2
        return 1
        ;;
      esac
      if [ "$UPSTREAM_CONSENT_SET" -eq 1 ]; then
        if [ "$MODE" = local-only ]; then
          echo "error: --upstream-consent is meaningless on local-only, which publishes nothing; drop it" >&2
          return 1
        fi
        fm_role_scope_valid "$UPSTREAM_CONSENT" || {
          echo "error: --upstream-consent must be <host>/<owner>/<repo> (got '$UPSTREAM_CONSENT')" >&2
          return 1
        }
        UPSTREAM_CONSENT=$(fm_role_scope_norm "$UPSTREAM_CONSENT") || return 1
      fi
    else
      [ "$MODE_SET" -eq 0 ] || {
        echo "error: --mode applies only to ship spawns; a scout delivers a report and a secondmate records its own fixed posture" >&2
        return 1
      }
      [ "$YOLO_SET" -eq 0 ] || {
        echo "error: --yolo applies only to ship spawns; a scout delivers a report and a secondmate records its own fixed posture" >&2
        return 1
      }
      [ "$BRANCH_PREFIX_SET" -eq 0 ] || {
        echo "error: --branch-prefix applies only to ship spawns; a scout makes no branch and a secondmate records no ship branch" >&2
        return 1
      }
      [ "$KIND" != secondmate ] || [ "$BASE_BRANCH_SET" -eq 0 ] || {
        echo "error: --base-branch applies only to ship and scout spawns; a secondmate charter has no task base" >&2
        return 1
      }
      [ "$UPSTREAM_CONSENT_SET" -eq 0 ] || {
        echo "error: --upstream-consent applies only to ship spawns; a scout publishes nothing and a secondmate records no delivery contract" >&2
        return 1
      }
    fi
  fi

  return 0
}

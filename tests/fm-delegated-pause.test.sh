#!/usr/bin/env bash
# Task creation and admission share a delegated worker's actual parent.
set -euo pipefail
# shellcheck source=tests/creation-time-helpers.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/creation-time-helpers.sh"
fm_creation_case delegation

#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -euo pipefail

CDPATH='' cd -- "$(dirname -- "$0")/../../.."
# shellcheck source=scripts/ci/host-test-jobs.sh
source scripts/ci/host-test-jobs.sh
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/piano-camera-host.XXXXXX")
trap 'rm -r -- "$build_dir"' EXIT

# The parser self-test uses synthetic tables, so it can run alongside validation of the checked-in tables.
check_camera_tables() {
  if [[ $1 == parser_self_test ]]; then
    python3 tooling/camera/sensor-tables.py --self-test
  else
    python3 tooling/camera/sensor-tables.py check data/camera
  fi
}
run_host_jobs "$build_dir" check_camera_tables parser_self_test manifest
python3 tooling/camera/sensor-tables.py header data/camera "$build_dir/CameraTables.h"

# The model writes whole 16 MiB frames, so use the native build's -O1.
"${CXX:-c++}" -std=c++20 -O1 -g -Wall -Wextra -Werror \
  -fsanitize=address,undefined -fno-sanitize-recover=all \
  -I drivers/PianoCamera -I drivers/PianoPower -I drivers/PianoKeyboard -I drivers/include -I "$build_dir" \
  drivers/PianoCamera/tests/camera_host.cpp -o "$build_dir/camera_host"
PIANO_CAMERA_MANIFEST=data/camera/MANIFEST "$build_dir/camera_host"

for t in camera_pix_host camera_af_host camera_live_handover_host cam_switch_privacy_host camera_stream_lifecycle_stress_host; do
  "${CXX:-c++}" -std=c++20 -O1 -g -Wall -Wextra -Werror \
    -fsanitize=address,undefined -fno-sanitize-recover=all \
    -pthread -I drivers/PianoCamera -I drivers/PianoPower -I drivers/PianoKeyboard -I drivers/include -I "$build_dir" \
    "drivers/PianoCamera/tests/${t}.cpp" -o "$build_dir/${t}"
  "$build_dir/${t}"
done

"${CC:-cc}" -std=c11 -O1 -g -Wall -Wextra -Werror \
  -fsanitize=address,undefined -fno-sanitize-recover=all \
  tooling/camera/extension/tests/output_host.c -lm -o "$build_dir/output_host"
"$build_dir/output_host"

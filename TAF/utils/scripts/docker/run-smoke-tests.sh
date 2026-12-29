#!/bin/bash
# Run the smoke test: functional (API, device-virtual), then integration (MQTT bus).
# Usage: WORK_DIR=<edgex-taf root> ./run-smoke-tests.sh [SECURITY_SERVICE_NEEDED: false | true]
#
# TUC always exits 0, even when tests fail or no test matches, so the result is
# read from the Robot Framework output files instead of the container exit code.
set -u

SECURITY_SERVICE_NEEDED=${1:-false}

export USE_SHA1=${USE_SHA1:-palau}  # edgex-compose branch or SHA1, also used by get-uri-test-files.sh
TAF_COMMON_IMAGE=${TAF_COMMON_IMAGE:-iotechsys/dev-testing-edgex-taf-common:palau}
COMPOSE_IMAGE=${COMPOSE_IMAGE:-docker:29.5.2}
ARCH=${ARCH:-x86_64}  # x86_64 or arm64

[ "$SECURITY_SERVICE_NEEDED" = true ] && USE_SECURITY=-security- || USE_SECURITY=-

SCRIPT_DIR=${WORK_DIR}/TAF/utils/scripts/docker
REPORT_DIR=TAF/testArtifacts/reports/smoke  # relative to WORK_DIR
SUMMARY=${GITHUB_STEP_SUMMARY:-/dev/null}
FAILED=0

run_taf() {
  docker run --rm --network host -v "${WORK_DIR}:${WORK_DIR}:z" -w "${WORK_DIR}" \
    --security-opt label:disable -v /var/run/docker.sock:/var/run/docker.sock \
    -e COMPOSE_IMAGE="${COMPOSE_IMAGE}" -e ARCH="${ARCH}" \
    -e SECURITY_SERVICE_NEEDED="${SECURITY_SERVICE_NEEDED}" \
    --env-file "${SCRIPT_DIR}/common-taf.env" "${TAF_COMMON_IMAGE}" "$@"
}

run_compose() {
  docker run --rm -v "${WORK_DIR}:${WORK_DIR}:z" -w "${WORK_DIR}" \
    --security-opt label:disable -v /var/run/docker.sock:/var/run/docker.sock \
    -e WORK_DIR="${WORK_DIR}" -e CONFIG_DIR=/custom-config \
    --env-file "${SCRIPT_DIR}/common-taf.env" "${COMPOSE_IMAGE}" \
    docker compose -f "${SCRIPT_DIR}/docker-compose.yml" "$@"
}

# Fail unless the output file exists, at least one test passed and none failed
check_result() {
  local name=$1 file=${WORK_DIR}/${REPORT_DIR}/$2 stat pass=0 fail=0 result=FAIL
  stat=$(grep -o '<stat [^>]*>All Tests</stat>' "$file" 2>/dev/null)
  if [ -n "$stat" ]; then
    pass=$(echo "$stat" | sed 's/.*pass="\([0-9]*\)".*/\1/')
    fail=$(echo "$stat" | sed 's/.*fail="\([0-9]*\)".*/\1/')
    [ "$pass" -gt 0 ] && [ "$fail" -eq 0 ] && result=PASS
  else
    result="FAIL (no result)"
  fi
  echo "===== ${name}: ${result}, passed ${pass}, failed ${fail} ====="
  echo "| ${name} | ${result} | ${pass} | ${fail} | ${SECONDS} |" >> "$SUMMARY"
  [ "$result" = PASS ] || { FAILED=1; return 1; }
}

# The deployment doesn't wait for device-virtual to register, and tests create devices for it
wait_for_device_virtual() {
  for _ in $(seq 1 60); do
    docker logs edgex-device-virtual 2>&1 | grep -q "Service started in" && return 0
    sleep 2
  done
  echo "Timeout waiting for edgex-device-virtual to start"
  return 1
}

deploy() {
  local strategy=$1
  (cd "$SCRIPT_DIR" && bash get-compose-file.sh "$USE_SHA1" "$USE_SECURITY" "$strategy")
  # The compose file is downloaded without checking the HTTP status, so validate it first
  if run_compose config -q && run_compose pull -q; then
    run_taf --include deploy-base-service -t deploy.robot -cd default \
      --name "deploy-${strategy}" -d smoke/deploy -o "$strategy" --no-cleanup
    wait_for_device_virtual
  fi
  check_result "Deploy for ${strategy}" "deploy/${strategy}-report.xml"
}

shutdown() {
  local strategy=$1 container
  mkdir -p "${WORK_DIR}/${REPORT_DIR}/container-logs/${strategy}"
  for container in $(docker ps -a --filter name=edgex --format '{{.Names}}'); do
    docker logs "$container" > "${WORK_DIR}/${REPORT_DIR}/container-logs/${strategy}/${container}.log" 2>&1
  done
  run_compose down -v
}

# Remove previous reports, which are owned by root, so they can't be mistaken for new results
docker run --rm -v "${WORK_DIR}:${WORK_DIR}:z" -w "${WORK_DIR}" --entrypoint rm \
  "${TAF_COMMON_IMAGE}" -rf "$REPORT_DIR" || exit 1
mkdir -p "${WORK_DIR}/${REPORT_DIR}"
{
  echo "| Stage | Result | Passed | Failed | Elapsed (s) |"
  echo "| --- | --- | --- | --- | --- |"
} >> "$SUMMARY"

if deploy functional-test; then
  run_taf --exclude Skipped --include SmokeTest -t functionalTest/API -cd default \
    --name functional -d smoke/tests -o functional --no-cleanup
  check_result "Functional API" tests/functional-report.xml

  run_taf --exclude Skipped --include SmokeTest -t functionalTest/device-service -cd device-virtual \
    --name device-virtual -d smoke/tests -o device-virtual --no-cleanup
  check_result "Functional device-virtual" tests/device-virtual-report.xml
fi
shutdown functional-test

if deploy integration-test; then
  run_taf --exclude Skipped --include SmokeTest -t integrationTest -cd device-virtual \
    --name integration -d smoke/tests -o integration-mqtt --no-cleanup
  check_result "Integration MQTT" tests/integration-mqtt-report.xml
fi
shutdown integration-test

run_taf rebot "${REPORT_DIR}/tests" "${REPORT_DIR}/merged"

exit $FAILED

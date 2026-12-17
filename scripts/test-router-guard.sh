#!/bin/bash
#
################################################################################
# test-router-guard.sh: Test the ingress router handling in create-cluster.sh
#
# Covers, against a fake "oc" (no cluster or OpenStack access is needed):
#   - router_guard_run: relabels the second worker's zone, logs repeated
#     failures only once, ignores router pods that Failed before the relabel,
#     records diagnostics when new router pods Fail, reapplies a reset label,
#     starts over when the relabeled worker is replaced, and stops quickly
#   - verify_router_placement: healthy routers, routers on one worker, a
#     degraded ingress operator, an unreachable API, earlier Failed pods,
#     retries while routers settle, and the two "skip" cases
#
# How it works:
#   The functions under test are extracted from create-cluster.sh (so the test
#   always runs the current code) and evaluated here.  The fake oc, placed
#   first in PATH, answers from state files in a temporary directory.  The
#   guard runs in the background and logs to a file; the test changes the
#   state files and checks what the guard logged.
#
# Requirements: bash, jq, pkill (procps), and GNU date, sed and seq.
# Run time:     about 25 seconds.
# Usage:        ./test-router-guard.sh
# Environment:  CREATE_CLUSTER - Optional path of the script to test (default:
#                                create-cluster.sh next to this file).  Useful
#                                to check that the tests catch a broken copy.
# Exit codes:   0 - all checks passed
#               1 - at least one check failed (the guard output is printed)
#               2 - a requirement or a function under test is missing
#
# Adding a case: set the mock state (set_pods, touch/rm a state file), then
# wait_for the guard to react and check the result.  Test code only needs to
# change when the log messages in create-cluster.sh change.
################################################################################

# The variables set below are only used by the functions extracted with eval
# shellcheck disable=SC2034
set -euo pipefail

SRC="${CREATE_CLUSTER:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/create-cluster.sh}"
if [[ ! -f "${SRC}" ]]; then
	echo "ERROR: ${SRC} not found" >&2
	exit 2
fi

#==============================================================================
# Requirements
#==============================================================================
for program in jq pkill sed seq date mktemp; do
	if ! command -v "${program}" >/dev/null 2>&1; then
		echo "ERROR: ${program} is required" >&2
		exit 2
	fi
done

#==============================================================================
# Test state and the fake oc
#==============================================================================
TMP="$(mktemp -d)"
GUARD_PID=""

# Stop a guard that is still running (for example after an early failure),
# then remove the temporary directory
function cleanup() {
	if [[ -n "${GUARD_PID}" ]]; then
		stop_router_spread_guard || true
	fi
	rm -rf "${TMP}"
}
trap cleanup EXIT

mkdir -p "${TMP}/bin" "${TMP}/cluster/auth"

# State files read by the fake oc:
#   api_down          - every oc call fails
#   forbid_label      - "oc label" fails
#   operator_degraded - the ingress ClusterOperator is Degraded
#   w2_gone           - worker w2 was replaced by w4
#   zone_<node>       - zone label of a node (default "orig")
#   pods.json         - the router pods (see set_pods)
# Files written by the fake oc:
#   unexpected        - one line per oc call the fake does not know
cat > "${TMP}/bin/oc" <<'EOF'
#!/bin/bash
S="${GUARD_TEST_DIR}"
a="$*"
[[ -f "${S}/api_down" ]] && { echo "connection refused" >&2; exit 1; }
zone() { cat "${S}/zone_$1" 2>/dev/null || echo orig; }
node() { printf '{"metadata":{"name":"%s","labels":{"topology.kubernetes.io/zone":"%s"}}}' "$1" "$(zone "$1")"; }
if [[ -f "${S}/w2_gone" ]]; then names=(w1 w3 w4); else names=(w1 w2 w3); fi
case "${a}" in
	*"-o jsonpath={.items[*].metadata.name}"*)
		echo "${names[*]}" ;;
	*"get nodes -l node-role.kubernetes.io/worker -o json"*)
		items=""
		for n in "${names[@]}"; do items+="${items:+,}$(node "${n}")"; done
		echo "{\"items\":[${items}]}" ;;
	*"get nodes -l node-role.kubernetes.io/worker -L"*)
		echo "NAME ZONE" ;;
	*"get nodes -o yaml"*)
		echo "items: []" ;;
	*"label node"*)
		[[ -f "${S}/forbid_label" ]] && { echo "forbidden" >&2; exit 1; }
		n=$(sed -E 's/.*label node ([^ ]+) .*/\1/' <<<"${a}")
		echo s1022-1 > "${S}/zone_${n}" ;;
	*"get pods"*"-o json"*)
		cat "${S}/pods.json" ;;
	*"get pods"*"-o wide"*)
		echo "NAME READY STATUS" ;;
	*"get deployment router-default"*)
		echo 2 ;;
	*"get clusteroperator ingress"*)
		if [[ -f "${S}/operator_degraded" ]]; then
			echo '{"status":{"conditions":[{"type":"Available","status":"True"},{"type":"Degraded","status":"True","message":"router unavailable"}]}}'
		else
			echo '{"status":{"conditions":[{"type":"Available","status":"True"},{"type":"Degraded","status":"False"}]}}'
		fi ;;
	*)
		echo "${a}" >> "${S}/unexpected"
		exit 1 ;;
esac
EOF
chmod +x "${TMP}/bin/oc"
export GUARD_TEST_DIR="${TMP}"
export PATH="${TMP}/bin:${PATH}"

#==============================================================================
# Code under test
#==============================================================================
log_info() { echo "INFO $*"; }
log_success() { echo "OK $*"; }
log_warning() { echo "WARN $*"; }

CLUSTER_DIR="${TMP}/cluster"
ROUTER_GUARD_INTERVAL=1
ROUTER_GUARD_ZONE=s1022-1
ROUTER_VERIFY_ATTEMPTS=2
ROUTER_VERIFY_INTERVAL=1

# Take the router constants from the script so they cannot drift
eval "$(grep -E '^readonly ROUTER_GUARD_(NAMESPACE|SELECTOR|DEPLOYMENT)=' "${SRC}")"

FUNCTIONS=(
	command_exists
	router_guard_oc
	router_guard_set_zone
	router_guard_diagnostics
	router_guard_run
	stop_router_spread_guard
	verify_router_placement
)
for function_name in "${FUNCTIONS[@]}"; do
	if ! grep -q "^function ${function_name}()" "${SRC}"; then
		echo "ERROR: function ${function_name} not found in ${SRC}" >&2
		exit 2
	fi
	eval "$(sed -n "/^function ${function_name}()/,/^}/p" "${SRC}")"
done

#==============================================================================
# Test helpers
#==============================================================================
FAILURES=0
OUT="${TMP}/out"
: > "${OUT}"

# Long enough for the guard to run a few more cycles, so a message that should
# be logged only once has had the chance to be logged again
SETTLE=$((ROUTER_GUARD_INTERVAL * 2 + 1))

function pass() {
	echo "PASS: $1"
}

function fail() {
	echo "FAIL: $1"
	FAILURES=$((FAILURES + 1))
}

# check <description> <expected count> <grep pattern>
# Count the guard log lines that match the pattern
function check() {
	local desc="$1" want="$2" pattern="$3" got
	got=$(grep -c -- "${pattern}" "${OUT}" || true)
	if [[ "${got}" -eq "${want}" ]]; then
		pass "${desc}"
	else
		fail "${desc} (expected ${want}, got ${got} for '${pattern}')"
	fi
}

# wait_for <grep pattern>: wait up to 15 seconds for the guard to log it.
# Never fails; the check that follows reports a message that did not arrive.
function wait_for() {
	local i
	for i in $(seq 1 30); do
		grep -q -- "$1" "${OUT}" && return 0
		sleep 0.5
	done
	echo "(timed out waiting for the guard to log '$1')"
}

# set_pods "<name> <phase> <node>"...: replace the router pods
function set_pods() {
	local items="" spec name phase node
	for spec in "$@"; do
		read -r name phase node <<<"${spec}"
		items+="${items:+,}"
		items+="{\"metadata\":{\"name\":\"${name}\"},\"status\":{\"phase\":\"${phase}\","
		items+="\"conditions\":[{\"type\":\"Ready\",\"status\":\"True\"}]},\"spec\":{\"nodeName\":\"${node}\"}}"
	done
	echo "{\"items\":[${items}]}" > "${TMP}/pods.json"
}

# check_verify <description> <expected return code> <expected output pattern>
# Run verify_router_placement once
function check_verify() {
	local desc="$1" want_rc="$2" pattern="$3" rc=0 out
	out=$(verify_router_placement 2>&1) || rc=$?
	if [[ "${rc}" -eq "${want_rc}" ]] && grep -q -- "${pattern}" <<<"${out}"; then
		pass "${desc}"
	else
		fail "${desc} (rc ${rc}, expected ${want_rc}; pattern '${pattern}')"
		echo "${out}"
	fi
}

#==============================================================================
# router_guard_run
#==============================================================================
# A router pod that Failed before the guard relabels anything
set_pods "old Failed w1"
touch "${TMP}/forbid_label"

router_guard_run >> "${OUT}" 2>&1 &
GUARD_PID=$!

# At least three attempts at one-second intervals
sleep $((ROUTER_GUARD_INTERVAL * 3 + 1))
check "failed relabel is logged once, not on every attempt" 1 "Failed to relabel w2: forbidden"

rm "${TMP}/forbid_label"
wait_for "Relabeled w2 zone labels"
sleep "${SETTLE}"
check "second worker is relabeled" 1 "Relabeled w2 zone labels"
check "pod that Failed before the relabel does not trigger diagnostics" 0 "Router problem detected"

set_pods "old Failed w1" "new Failed w1"
wait_for "Router problem detected"
sleep "${SETTLE}"
check "new Failed router pod triggers diagnostics once" 1 "Router problem detected"
if [[ -f "${CLUSTER_DIR}/nodes-managedfields.yaml" ]]; then
	pass "managedFields file is saved"
else
	fail "nodes-managedfields.yaml was not created"
fi

set_pods "r1 Running w1" "r2 Running w2"
wait_for "router(s) running on separate workers"
sleep "${SETTLE}"
check "placement is logged once" 1 "2 router(s) running on separate workers"

echo other > "${TMP}/zone_w2"
wait_for "w2 zone label is 'other'"
sleep "${ROUTER_GUARD_INTERVAL}"
check "label reset is reapplied after placement" 1 "w2 zone label is 'other'"

touch "${TMP}/w2_gone"
wait_for "Relabeled w3 zone labels"
check "replaced worker is detected" 1 "w2 no longer exists"
check "new second worker is relabeled" 1 "Relabeled w3 zone labels"

start=$(date +%s%N)
stop_router_spread_guard
elapsed_ms=$(( ($(date +%s%N) - start) / 1000000 ))
if [[ "${elapsed_ms}" -lt 2000 ]]; then
	pass "guard stops quickly (${elapsed_ms} ms)"
else
	fail "guard took ${elapsed_ms} ms to stop"
fi

#==============================================================================
# verify_router_placement
#==============================================================================
touch "${CLUSTER_DIR}/auth/kubeconfig"
rm -f "${TMP}/zone_w2" "${TMP}/w2_gone"

set_pods "r1 Running w1" "r2 Running w2"
check_verify "routers on separate workers are healthy" 0 "Ingress routers are healthy: 2 of 2"

set_pods "r1 Running w1" "r2 Running w1"
check_verify "routers on the same worker are reported" 1 "1 of 2 router(s) are Running and Ready"

set_pods "r1 Running w1" "r2 Running w2"
touch "${TMP}/operator_degraded"
check_verify "a degraded ingress operator is reported" 1 "Degraded=True router unavailable"
rm "${TMP}/operator_degraded"

touch "${TMP}/api_down"
check_verify "an unreachable API is reported" 1 "cannot list the router pods"
rm "${TMP}/api_down"

set_pods "r1 Running w1" "r2 Running w2" "old Failed w1"
check_verify "an earlier Failed router pod is only noted" 0 "1 earlier Failed router pod"

# The second router only moves to another worker after about 1.5 seconds
set_pods "r1 Running w1" "r2 Running w1"
( sleep 1.5; set_pods "r1 Running w1" "r2 Running w2" ) &
settle_pid=$!
ROUTER_VERIFY_ATTEMPTS=4
check_verify "routers that settle during the retries are not reported" 0 "Ingress routers are healthy"
ROUTER_VERIFY_ATTEMPTS=2
wait "${settle_pid}"

# Skip cases: no oc installed, no kubeconfig
original_command_exists="$(declare -f command_exists)"
command_exists() { [[ "$1" != "oc" ]]; }
check_verify "verification is skipped without oc" 0 "oc not found; skipping"
eval "${original_command_exists}"

rm "${CLUSTER_DIR}/auth/kubeconfig"
check_verify "verification is skipped without a kubeconfig" 0 "kubeconfig not found; skipping"

#==============================================================================
# Result
#==============================================================================
# The fake oc records every call it does not know, so a changed command in
# create-cluster.sh is not silently answered with nothing
if [[ -s "${TMP}/unexpected" ]]; then
	fail "the fake oc received unexpected calls:"
	sed 's/^/    /' "${TMP}/unexpected"
else
	pass "no unexpected oc calls"
fi

if [[ "${FAILURES}" -ne 0 ]]; then
	echo "${FAILURES} check(s) failed; guard output:"
	cat "${OUT}"
	exit 1
fi
echo "All checks passed"

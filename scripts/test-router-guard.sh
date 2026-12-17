#!/bin/bash
#
# Test the router spread guard and the post-install router verification in
# create-cluster.sh against a fake "oc".
#
# The functions are extracted from create-cluster.sh and run in the
# background against a mock cluster whose state lives in files under a
# temporary directory.  Takes about 30 seconds.
#
# Usage: ./test-router-guard.sh
#

# The variables below are only used by the functions extracted with eval
# shellcheck disable=SC2034
set -euo pipefail

SRC="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/create-cluster.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
mkdir -p "${TMP}/bin" "${TMP}/cluster/auth"

# State files (the fake oc reads them):
#   forbid_label  - "oc label" fails
#   w2_gone       - worker w2 was replaced by w4
#   zone_<node>   - zone label of a node (default "orig")
#   pods.json     - router pods
cat > "${TMP}/bin/oc" <<'EOF'
#!/bin/bash
S="${GUARD_TEST_DIR}"
a="$*"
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
	*"get nodes -o yaml"*)
		echo "items: []" ;;
	*"label node"*)
		[[ -f "${S}/forbid_label" ]] && { echo "forbidden" >&2; exit 1; }
		n=$(sed -E 's/.*label node ([^ ]+) .*/\1/' <<<"${a}")
		echo s1022-1 > "${S}/zone_${n}"
		echo "${n}" >> "${S}/labeled" ;;
	*"get pods"*"-o json"*)
		cat "${S}/pods.json" ;;
	*"get deployment router-default"*)
		echo 2 ;;
	*"get clusteroperator ingress"*)
		if [[ -f "${S}/operator_degraded" ]]; then
			echo '{"status":{"conditions":[{"type":"Available","status":"True"},{"type":"Degraded","status":"True","message":"router unavailable"}]}}'
		else
			echo '{"status":{"conditions":[{"type":"Available","status":"True"},{"type":"Degraded","status":"False"}]}}'
		fi ;;
esac
EOF
chmod +x "${TMP}/bin/oc"
export GUARD_TEST_DIR="${TMP}"
export PATH="${TMP}/bin:${PATH}"

log_info() { echo "INFO $*"; }
log_success() { echo "OK $*"; }
log_warning() { echo "WARN $*"; }

CLUSTER_DIR="${TMP}/cluster"
ROUTER_GUARD_INTERVAL=1
ROUTER_GUARD_ZONE=s1022-1
ROUTER_GUARD_NAMESPACE="openshift-ingress"
ROUTER_GUARD_SELECTOR="ingresscontroller.operator.openshift.io/deployment-ingresscontroller=default"
ROUTER_GUARD_DEPLOYMENT="router-default"
GUARD_PID=""

eval "$(sed -n '
/^function command_exists()/,/^}/p
/^function router_guard_oc()/,/^}/p
/^function router_guard_set_zone()/,/^}/p
/^function router_guard_diagnostics()/,/^}/p
/^function router_guard_run()/,/^}/p
/^function stop_router_spread_guard()/,/^}/p
/^function verify_router_placement()/,/^}/p' "${SRC}")"

FAILURES=0
OUT="${TMP}/out"
: > "${OUT}"

# check <description> <expected count> <grep pattern>
function check() {
	local desc="$1" want="$2" pattern="$3" got
	got=$(grep -c -- "${pattern}" "${OUT}" || true)
	if [[ "${got}" -eq "${want}" ]]; then
		echo "PASS: ${desc}"
	else
		echo "FAIL: ${desc} (expected ${want}, got ${got} for '${pattern}')"
		FAILURES=$((FAILURES + 1))
	fi
}

# wait_for <grep pattern>: wait up to 15 seconds for the guard to log it
function wait_for() {
	local i
	for i in $(seq 1 30); do
		grep -q -- "$1" "${OUT}" && return 0
		sleep 0.5
	done
	return 0
}

pod() { printf '{"metadata":{"name":"%s"},"status":{"phase":"%s","conditions":[{"type":"Ready","status":"True"}]},"spec":{"nodeName":"%s"}}' "$1" "$2" "$3"; }

# A router pod that Failed before the guard relabels anything
echo "{\"items\":[$(pod old Failed w1)]}" > "${TMP}/pods.json"
touch "${TMP}/forbid_label"

router_guard_run >> "${OUT}" 2>&1 &
GUARD_PID=$!

sleep 3.5
check "failed relabel is logged once, not on every attempt" 1 "Failed to relabel w2: forbidden"

rm "${TMP}/forbid_label"
wait_for "Relabeled w2 zone labels"
sleep 2
check "second worker is relabeled" 1 "Relabeled w2 zone labels"
check "pod that Failed before the relabel does not trigger diagnostics" 0 "Router problem detected"

echo "{\"items\":[$(pod old Failed w1),$(pod new Failed w1)]}" > "${TMP}/pods.json"
wait_for "Router problem detected"
sleep 2
check "new Failed router pod triggers diagnostics once" 1 "Router problem detected"
[[ -f "${CLUSTER_DIR}/nodes-managedfields.yaml" ]] || { echo "FAIL: nodes-managedfields.yaml not created"; FAILURES=$((FAILURES + 1)); }

echo "{\"items\":[$(pod r1 Running w1),$(pod r2 Running w2)]}" > "${TMP}/pods.json"
wait_for "router(s) running on separate workers"
sleep 2
check "placement is logged once" 1 "2 router(s) running on separate workers"

echo other > "${TMP}/zone_w2"
wait_for "w2 zone label is 'other'"
sleep 1
check "label reset is reapplied after placement" 1 "w2 zone label is 'other'"

touch "${TMP}/w2_gone"
wait_for "Relabeled w3 zone labels"
check "replaced worker is detected" 1 "w2 no longer exists"
check "new second worker is relabeled" 1 "Relabeled w3 zone labels"

start=$(date +%s%N)
stop_router_spread_guard
elapsed_ms=$(( ($(date +%s%N) - start) / 1000000 ))
if [[ "${elapsed_ms}" -lt 2000 ]]; then
	echo "PASS: guard stops quickly (${elapsed_ms} ms)"
else
	echo "FAIL: guard took ${elapsed_ms} ms to stop"
	FAILURES=$((FAILURES + 1))
fi

# Post-install verification
ROUTER_VERIFY_ATTEMPTS=2
ROUTER_VERIFY_INTERVAL=1
touch "${CLUSTER_DIR}/auth/kubeconfig"
rm -f "${TMP}/zone_w2" "${TMP}/w2_gone"

# verify <description> <expected return code> <expected output pattern>
function verify() {
	local desc="$1" want_rc="$2" pattern="$3" rc=0 out
	out=$(verify_router_placement 2>&1) || rc=$?
	if [[ "${rc}" -eq "${want_rc}" ]] && grep -q -- "${pattern}" <<<"${out}"; then
		echo "PASS: ${desc}"
	else
		echo "FAIL: ${desc} (rc ${rc}, expected ${want_rc}; pattern '${pattern}')"
		echo "${out}"
		FAILURES=$((FAILURES + 1))
	fi
}

echo "{\"items\":[$(pod r1 Running w1),$(pod r2 Running w2)]}" > "${TMP}/pods.json"
verify "routers on separate workers are healthy" 0 "Ingress routers are healthy: 2 of 2"

echo "{\"items\":[$(pod r1 Running w1),$(pod r2 Running w1)]}" > "${TMP}/pods.json"
verify "routers on the same worker are reported" 1 "1 of 2 router(s) are Running and Ready"

echo "{\"items\":[$(pod r1 Running w1),$(pod r2 Running w2)]}" > "${TMP}/pods.json"
touch "${TMP}/operator_degraded"
verify "a degraded ingress operator is reported" 1 "Degraded=True router unavailable"
rm "${TMP}/operator_degraded"

echo "{\"items\":[$(pod r1 Running w1),$(pod r2 Running w2),$(pod old Failed w1)]}" > "${TMP}/pods.json"
verify "an earlier Failed router pod is only noted" 0 "1 earlier Failed router pod"

if [[ "${FAILURES}" -ne 0 ]]; then
	echo "${FAILURES} check(s) failed; guard output:"
	cat "${OUT}"
	exit 1
fi
echo "All checks passed"

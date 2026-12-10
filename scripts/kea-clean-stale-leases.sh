#!/usr/bin/env bash

# Copyright 2025 IBM Corp
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#	http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

#==============================================================================
# Script: kea-clean-stale-leases.sh
# Description: Run on the cluster controller.  Removes stale DHCPv4 leases from
#              Kea's persistent lease files.
#
#              ocp-ipi-powervc configures Kea with "persist": true and a long
#              valid-lifetime, so the lease for a deleted VM survives for days.
#              When a new VM is given a host reservation for the same IP
#              address, Kea refuses to hand it out ("conflicting reservation
#              for address X with existing lease") and the new VM never gets
#              DHCP.
#
#              Kea has no address pools here, so a lease can only ever exist
#              for an address that has a host reservation.  A lease is stale
#              when no reservation in the Kea config matches both its address
#              and its MAC address.  That covers the leases of deleted VMs, and
#              it removes them before a later cluster is given the same IP.
#              Leases that match their own reservation are kept.
#
#              That rule is only safe when every reservation can be matched by
#              address and MAC.  The script refuses to sweep (use
#              --conflicts-only) when the config defines address pools, has a
#              reservation without both "ip-address" and "hw-address" (for
#              example one keyed by client-id, duid or flex-id), or keeps
#              reservations outside the config file (hosts-database, or the
#              host_cmds or flex_id hooks).
#
#              Kea loads the lease file and also the files that its lease file
#              cleanup (LFC) leaves next to it (<file>.1 and <file>.2), so all
#              of them are cleaned.  Cleaning only the main file leaves the
#              stale leases in memory after Kea restarts.
#
#              By default the script only reports what it would remove.  With
#              --apply it stops Kea, backs up each lease file, rewrites it
#              without the stale leases and starts Kea again, then checks that
#              Kea is active.  Kea is always started again, even if the rewrite
#              fails.  The run is refused while a lease file cleanup is running
#              or another copy of this script is running.  Only the newest
#              --keep backups of each file are kept.
#
# Usage: sudo ./kea-clean-stale-leases.sh [OPTIONS]
#
# Options:
#   -a, --apply          Remove the stale leases (default: report only)
#       --check          Change nothing, print one line, and exit 2 if there are
#                        stale leases (for use from other scripts)
#       --conflicts-only Only remove leases whose address is reserved for a
#                        different MAC, i.e. the ones blocking a reservation now
#                        (default: remove every lease without a matching
#                        reservation)
#       --keep <n>       Backups to keep per lease file (default: 5)
#   -c, --config <file>  Kea config file (default: /etc/kea/kea-dhcp4.conf)
#   -l, --leases <file>  Kea lease file (default: /var/lib/kea/kea-leases4.csv)
#   -s, --service <name> systemd unit (default: kea-dhcp4)
#   -h, --help           Show this help
#
# Exit Codes:
#   0  Success (nothing to remove, report printed, or leases removed)
#   1  Error
#   2  --check found stale leases
#
# Dependencies: jq, awk, systemctl and flock (--apply only)
#==============================================================================

set -euo pipefail

CONF="/etc/kea/kea-dhcp4.conf"
LEASES="/var/lib/kea/kea-leases4.csv"
SERVICE="kea-dhcp4"
APPLY=false
CHECK=false
SWEEP=1
KEEP=5

TMP_DIR=""
KEA_STOPPED=false

usage() {
	sed -n '/^# Usage:/,/^# Exit Codes:/p' "${0}" | sed -e '$d' -e 's/^# \{0,1\}//'
}

error() {
	echo "Error: ${*}" 1>&2
}

# start_kea
# Starts Kea and waits a few seconds for it to be active.
start_kea() {
	echo "Starting ${SERVICE}..."
	# One attempt only; the exit trap must not repeat it.
	KEA_STOPPED=false
	if ! systemctl start "${SERVICE}"; then
		error "could not start ${SERVICE}; start it by hand"
		return 1
	fi

	local i
	for i in 1 2 3 4 5; do
		if systemctl is-active --quiet "${SERVICE}"; then
			echo "${SERVICE} is active"
			return 0
		fi
		sleep 1
	done
	error "${SERVICE} is not active after start; check: journalctl -u ${SERVICE}"
	return 1
}

# Always leave Kea running and remove the temporary files.
cleanup() {
	local rc=$?

	if ${KEA_STOPPED}; then
		if ! start_kea; then
			rc=1
		fi
	fi
	if [ -n "${TMP_DIR}" ]; then
		rm -rf "${TMP_DIR}"
	fi
	exit "${rc}"
}
trap cleanup EXIT

# lfc_running
# True while Kea's lease file cleanup process is running.
lfc_running() {
	local pid_file="${LEASES}.pid" pid

	[ -r "${pid_file}" ] || return 1
	pid=$(tr -dc '0-9' < "${pid_file}")
	[ -n "${pid}" ] && kill -0 "${pid}" 2> /dev/null
}

# prune_backups <lease file>
# Removes all but the newest ${KEEP} backups of the file.  The timestamp in the
# name sorts in time order.
prune_backups() {
	local -a backups
	local i

	mapfile -t backups < <(compgen -G "${1}.bak.*" | sort -r)
	for (( i = KEEP; i < ${#backups[@]}; i++ )); do
		rm -f -- "${backups[${i}]}"
		echo "Pruned old backup ${backups[${i}]}"
	done
}

while [ $# -gt 0 ]; do
	case "${1}" in
		-a|--apply)
			APPLY=true
			shift
			;;
		--check)
			CHECK=true
			shift
			;;
		--conflicts-only)
			SWEEP=0
			shift
			;;
		--keep|-c|--config|-l|--leases|-s|--service)
			if [ $# -lt 2 ] || [ -z "${2}" ]; then
				error "${1} requires a value"
				exit 1
			fi
			case "${1}" in
				--keep)       KEEP="${2}" ;;
				-c|--config)  CONF="${2}" ;;
				-l|--leases)  LEASES="${2}" ;;
				-s|--service) SERVICE="${2}" ;;
			esac
			shift 2
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			error "unknown option: ${1}"
			usage 1>&2
			exit 1
			;;
	esac
done

if ${APPLY} && ${CHECK}; then
	error "--apply and --check cannot be used together"
	exit 1
fi
case "${KEEP}" in
	''|*[!0-9]*|0)
		error "--keep must be a whole number of at least 1"
		exit 1
		;;
esac

for PROGRAM in jq awk; do
	if ! command -v "${PROGRAM}" > /dev/null; then
		error "${PROGRAM} is required"
		exit 1
	fi
done
if ${APPLY}; then
	if [ "$(id -u)" -ne 0 ]; then
		error "--apply must be run as root (use sudo)"
		exit 1
	fi
	for PROGRAM in systemctl flock; do
		if ! command -v "${PROGRAM}" > /dev/null; then
			error "${PROGRAM} is required with --apply"
			exit 1
		fi
	done
fi
for FILE in "${CONF}" "${LEASES}"; do
	if [ ! -r "${FILE}" ]; then
		error "cannot read ${FILE} (run with sudo?)"
		exit 1
	fi
done

# Kea accepts comments in its config; jq does not.
if ! jq -e . "${CONF}" > /dev/null 2>&1; then
	error "${CONF} is not plain JSON (does it contain # or // comments?)"
	exit 1
fi

TMP_DIR=$(mktemp -d)
RESERVED="${TMP_DIR}/reserved"
STALE="${TMP_DIR}/stale"

# jq helpers: every subnet (also inside shared networks) and every host
# reservation (global ones and the ones inside the subnets).
JQ_DEFS='
	def subnets: (.Dhcp4.subnet4[]?, .Dhcp4["shared-networks"][]?.subnet4[]?);
	def reservations: (.Dhcp4.reservations[]?, (subnets | .reservations[]?));
'

# One "ip,mac" line per host reservation.
jq -r "${JQ_DEFS}"'
	reservations
	| select(."ip-address" != null and ."hw-address" != null)
	| "\(."ip-address"),\(."hw-address" | ascii_downcase)"
' "${CONF}" > "${RESERVED}"

if [ ! -s "${RESERVED}" ]; then
	error "no host reservations found in ${CONF}; refusing to continue"
	exit 1
fi

# The sweep treats every lease without a matching reservation as dead.  That is
# only true when each reservation can be matched by address and MAC.
if [ "${SWEEP}" -eq 1 ]; then
	POOLS=$(jq "${JQ_DEFS}"'[ subnets | .pools[]? ] | length' "${CONF}")
	if [ "${POOLS}" -ne 0 ]; then
		error "${CONF} defines address pools, so leases without a reservation are valid; use --conflicts-only"
		exit 1
	fi

	UNMATCHABLE=$(jq "${JQ_DEFS}"'
		[ reservations | select(."ip-address" == null or ."hw-address" == null) ] | length
	' "${CONF}")
	if [ "${UNMATCHABLE}" -ne 0 ]; then
		error "${UNMATCHABLE} reservation(s) in ${CONF} have no ip-address or no hw-address, so their leases cannot be matched; use --conflicts-only"
		exit 1
	fi

	EXTERNAL=$(jq '
		[ ((.Dhcp4["hosts-database"], .Dhcp4["hosts-databases"]) | select(. != null)),
		  (.Dhcp4["hooks-libraries"][]?.library
			| select(. != null and (contains("host_cmds") or contains("flex_id")))) ]
		| length
	' "${CONF}")
	if [ "${EXTERNAL}" -ne 0 ]; then
		error "${CONF} keeps reservations outside the config file (hosts-database, host_cmds or flex_id), so they cannot all be seen; use --conflicts-only"
		exit 1
	fi
fi

# The lease file plus the files Kea's lease file cleanup keeps next to it.
FILES=()
for FILE in "${LEASES}" "${LEASES}.1" "${LEASES}.2"; do
	if [ -f "${FILE}" ]; then
		FILES+=("${FILE}")
	fi
done

# filter_leases <lease file> <kept output> <stale output>
# Field 1 is the address, 2 the MAC, 5 the expiry (epoch), 9 the hostname.
# Pass 1 reads the reservations, pass 2 splits the lease file.  The header line
# is always kept.  Stale leases are appended to the stale output.
filter_leases() {
	awk -F, -v sweep="${SWEEP}" -v kept="${2}" -v stale="${3}" '
		NR == FNR { owner[$1] = $2; next }
		FNR == 1  { print > kept; next }
		{
			mac = tolower($2)
			if (sweep) { drop = !($1 in owner) || owner[$1] != mac }
			else       { drop = ($1 in owner) && owner[$1] != mac }
			if (drop) print >> stale; else print > kept
		}
	' "${RESERVED}" "${1}"
}

: > "${STALE}"
for FILE in "${FILES[@]}"; do
	filter_leases "${FILE}" /dev/null "${STALE}"
done

# The same lease is normally in more than one file; report it once.
REPORT="${TMP_DIR}/report"
sort -t, -k1,1 -k2,2 -u "${STALE}" > "${REPORT}"

COUNT=$(wc -l < "${REPORT}")
if [ "${COUNT}" -eq 0 ]; then
	echo "No stale leases in: ${FILES[*]}"
	exit 0
fi

if ${CHECK}; then
	echo "${COUNT} stale lease(s) in: ${FILES[*]}"
	exit 2
fi

if [ "${SWEEP}" -eq 1 ]; then
	echo "Stale leases (no reservation for this address and MAC): ${COUNT}"
else
	echo "Stale leases (address reserved for a different MAC): ${COUNT}"
fi
echo "Lease files: ${FILES[*]}"
printf '%-16s %-18s %-20s %s\n' ADDRESS MAC EXPIRES HOSTNAME
while IFS=, read -r ADDRESS MAC _ _ EXPIRE _ _ _ HOSTNAME _; do
	printf '%-16s %-18s %-20s %s\n' "${ADDRESS}" "${MAC}" \
		"$(date -d "@${EXPIRE}" '+%Y-%m-%d %H:%M:%S' 2> /dev/null || echo "${EXPIRE}")" \
		"${HOSTNAME}"
done < "${REPORT}"

if ! ${APPLY}; then
	echo
	echo "Report only.  Re-run with --apply to remove them."
	exit 0
fi

# Only one copy may stop and start Kea at a time.
LOCK_FILE="${LEASES}.clean.lock"
exec 9> "${LOCK_FILE}"
if ! flock -n 9; then
	error "another copy of this script is running (lock: ${LOCK_FILE})"
	exit 1
fi

# A running lease file cleanup would write its own copy of the leases over ours.
if lfc_running; then
	error "Kea's lease file cleanup is running; try again in a minute"
	exit 1
fi

STAMP=$(date +%Y%m%d-%H%M%S)

echo
echo "Stopping ${SERVICE}..."
# Set first: if the stop fails part way, the exit trap still starts Kea.
KEA_STOPPED=true
systemctl stop "${SERVICE}"

# Kea starts the cleanup as a separate process, so it can outlive Kea.
for _ in $(seq 1 30); do
	lfc_running || break
	sleep 1
done
if lfc_running; then
	error "Kea's lease file cleanup is still running; nothing was changed"
	exit 1
fi

# Kea can change the files until it has stopped, so filter them again now.
for FILE in "${FILES[@]}"; do
	KEPT="${TMP_DIR}/kept"
	: > "${KEPT}"
	filter_leases "${FILE}" "${KEPT}" /dev/null

	cp -p "${FILE}" "${FILE}.bak.${STAMP}"
	# Write in place so the file keeps its owner, mode and SELinux label.
	cat "${KEPT}" > "${FILE}"
	echo "${FILE}: removed $(( $(wc -l < "${FILE}.bak.${STAMP}") - $(wc -l < "${FILE}") )) lease(s); backup ${FILE}.bak.${STAMP}"
	prune_backups "${FILE}"
done

start_kea

for FILE in "${FILES[@]}"; do
	echo "${FILE}: $(( $(wc -l < "${FILE}") - 1 )) lease(s) left"
done

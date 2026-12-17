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

################################################################################
# Script: create-cluster.sh
# Description: Automated OpenShift cluster creation on PowerVC/OpenStack
#
# This script orchestrates the complete process of creating an OpenShift cluster
# on PowerVC infrastructure, including:
#   - Environment validation and prerequisite checks
#   - Pull secret validation with podman (when PULLSECRET_FILE is set)
#   - Bastion host creation with HAProxy load balancer
#   - DNS propagation verification
#   - OpenShift installation configuration generation
#   - Cluster deployment via openshift-install
#   - Failure diagnostics via watch-create
#
# The script provides interactive prompts for required parameters or accepts
# them via environment variables for automation.
#
# Environment Variables:
#   CLOUD               - OpenStack cloud name from clouds.yaml
#   BASEDOMAIN          - Base DNS domain for the cluster (e.g., example.com)
#   BASTION_IMAGE_NAME  - OpenStack image for bastion host
#   CLUSTER_DIR         - Installation directory (default: test)
#   CLUSTER_NAME        - Name of the OpenShift cluster
#   FLAVOR_NAME         - OpenStack flavor for cluster nodes (defaultMachinePlatform)
#   CONTROL_FLAVOR_NAME - Optional OpenStack flavor for control plane nodes
#                         (default: FLAVOR_NAME)
#   COMPUTE_FLAVOR_NAME - Optional OpenStack flavor for compute nodes
#                         (default: FLAVOR_NAME)
#   BASTION_FLAVOR_NAME - Optional OpenStack flavor for the bastion host
#                         (default: FLAVOR_NAME)
#   MACHINE_TYPE        - OpenStack availability zone used for the bastion and as
#                         the default for the control and compute planes
#   CONTROL_MACHINE_TYPE - Optional availability zone for control plane nodes
#                         (default: MACHINE_TYPE)
#   COMPUTE_MACHINE_TYPE - Optional availability zone for compute nodes
#                         (default: MACHINE_TYPE)
#   CONTROL_REPLICAS    - Optional number of control plane nodes (default: 3)
#   COMPUTE_REPLICAS    - Optional number of compute nodes (default: 3)
#   NETWORK_NAME        - OpenStack network for cluster
#   PULL_SECRET         - Pull secret content used in install-config
#   PULLSECRET_FILE     - Path to pull secret file used for validation/loading
#   INSTALLER_SSHKEY    - Path to SSH public key for cluster nodes
#   CONTROLLER_IP       - IP address of PowerVC controller
#   SSHKEY_NAME         - OpenStack keypair name for bastion
#   PROJECT             - Optional prefix prepended to the RHCOS image name
#   BASTION_RSA         - Path to SSH private key for bastion (failure diagnostics)
#   USE_ROUTER_SPREAD_GUARD - Optional, "true" or "false" (default: false)
#                         The ingress router deployment only has a zone-spread
#                         preference (ScheduleAnyway).  When every worker is in
#                         the same zone the scheduler can keep choosing one
#                         worker; the kubelet rejects each extra router for
#                         unavailable host ports (NodePorts), the Deployment
#                         creates replacements forever, and the install stalls
#                         with the ingress operator not stable.  When "true",
#                         a background guard runs while "create cluster" runs.
#                         Once at least two workers have registered it
#                         overwrites the zone labels of the second worker with
#                         ROUTER_GUARD_ZONE so the routers spread across
#                         workers.  If router pods still Fail, it prints the
#                         worker zone labels, the router pods and who last set
#                         the zone label, and saves
#                         ${CLUSTER_DIR}/nodes-managedfields.yaml.  Requires
#                         oc.
#   ROUTER_GUARD_ZONE   - Optional zone label value applied by the router
#                         spread guard (default: s1022-1)
#
# Required Files:
#   ~/.config/openstack/clouds.yaml - OpenStack authentication configuration
#   ${INSTALLER_SSHKEY}             - SSH public key file
#   ${PULLSECRET_FILE}              - Pull secret file (when used)
#
# Dependencies:
#   - ocp-ipi-powervc-linux-{arch}: PowerVC automation tool
#   - openshift-install: OpenShift installer binary
#   - openstack: OpenStack CLI client
#   - jq: JSON processor
#   - oc: OpenShift client (required when USE_ROUTER_SPREAD_GUARD=true;
#     otherwise the post-install router verification is skipped without it)
#   - getent: DNS resolution utility
#   - podman: Pull secret validation
#   - ssh-keygen: SSH public key validation
#   - ping: Controller connectivity check
#
# Generated Files:
#   ${CLUSTER_DIR}/install-config.yaml    - OpenShift installation configuration
#   ${CLUSTER_DIR}/metadata.json          - Cluster metadata
#   ${CLUSTER_DIR}/auth/kubeconfig        - Cluster admin credentials
#   ${CLUSTER_DIR}/auth/kubeadmin-password - Admin password
#   ${CLUSTER_DIR}/nodes-managedfields.yaml - Nodes with managedFields (only
#                                         when router pods failed with the
#                                         router spread guard enabled)
#   ${TEMP_BASTION_IP}                    - Temporary bastion IP storage
#
# Exit Codes:
#   0 - Cluster created successfully
#   1 - Validation failure, missing dependencies, or cluster creation failure
#
# Usage Examples:
#   # Interactive mode (prompts for missing inputs)
#   ./create-cluster.sh
#
#   # With environment variables
#   export CLOUD=mycloud
#   export BASEDOMAIN=example.com
#   export CLUSTER_NAME=mycluster
#   export CLUSTER_DIR=test-cluster
#   export FLAVOR_NAME=medium
#   export MACHINE_TYPE=zone1
#   export NETWORK_NAME=private-net
#   export BASTION_IMAGE_NAME=rhel-8
#   export SSHKEY_NAME=my-keypair
#   export INSTALLER_SSHKEY=~/.ssh/id_rsa.pub
#   export PULLSECRET_FILE=~/pull-secret.txt
#   export CONTROLLER_IP=192.168.1.100
#   ./create-cluster.sh
#
#   # With inline pull secret content
#   export PULL_SECRET='{"auths":{"cloud.openshift.com":{"auth":"..."}}}'
#   ./create-cluster.sh
#
# Process Flow:
#   1. Initialize the architecture-specific PowerVC tool and check dependencies
#   2. Collect inputs, verify OpenStack connectivity, and validate variables
#   3. Retrieve network and RHCOS image information
#   4. Verify pull secret (when PULLSECRET_FILE is set), controller health, and OpenStack resources
#   5. Create bastion host and determine API/ingress VIPs
#   6. Wait for DNS propagation and verify API DNS matches the VIP
#   7. Generate install-config.yaml
#   8. Create ignition configs and send metadata to the controller
#   9. Create manifests
#   10. Deploy OpenShift cluster (30-45 minutes), with the router spread guard
#       relabeling a worker's zone when USE_ROUTER_SPREAD_GUARD=true
#   11. Verify the ingress routers are healthy and on different workers
#   12. On failure, run diagnostic monitoring with watch-create
#
# Error Handling:
#   - Temporary file cleanup on exit
#   - Explicit metadata cleanup on manifest/cluster creation failures
#   - Detailed error messages with context
#   - Cluster monitoring on installation failure
#
# Security Considerations:
#   - Pull secrets are masked in displayed install-config output
#   - SSH keys are masked in displayed install-config output
#   - Symlink attack prevention for temporary files
#   - Secure password input for prompted secrets
#
# Notes:
#   - Cluster creation typically takes 30-45 minutes
#   - DNS propagation may take several minutes
#   - Bastion host acts as load balancer for cluster API and ingress
#   - PowerVC clusters created by this script use ppc64le RHCOS images
#   - Script uses colored output for better readability
#   - Supports x86_64, amd64, ppc64le, and aarch64 host architectures
################################################################################

set -euo pipefail

#==============================================================================
# Global Variables
# Defines script-wide constants and configuration values
#==============================================================================
SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly SCRIPT_NAME

# Temporary file for storing bastion IP address
TEMP_BASTION_IP="$(mktemp -t bastionIp.XXXXXX)"
readonly TEMP_BASTION_IP

# Temporary HACK to use SR-IOV network adaptors rather than SEA adaptors
readonly USE_SRIOV=false

# Optional: Enable multipath on master nodes
readonly USE_MULTIPATH=false

# Optional: Keep the ingress routers on different workers during install.
# Taken from the environment; "true" or "false" (validated in
# check_required_programs).
USE_ROUTER_SPREAD_GUARD="${USE_ROUTER_SPREAD_GUARD:-false}"
readonly USE_ROUTER_SPREAD_GUARD

# Seconds between router spread guard checks
readonly ROUTER_GUARD_INTERVAL=15

# Zone label value the router spread guard applies to the second worker
ROUTER_GUARD_ZONE="${ROUTER_GUARD_ZONE:-s1022-1}"
readonly ROUTER_GUARD_ZONE

# Ingress router pods and deployment watched by the router spread guard
readonly ROUTER_GUARD_NAMESPACE="openshift-ingress"
readonly ROUTER_GUARD_SELECTOR="ingresscontroller.operator.openshift.io/deployment-ingresscontroller=default"
readonly ROUTER_GUARD_DEPLOYMENT="router-default"

# Post-install router verification: number of checks and seconds between them
readonly ROUTER_VERIFY_ATTEMPTS=6
readonly ROUTER_VERIFY_INTERVAL=10

# PID of the background router spread guard (empty when not running)
GUARD_PID=""

# Security: Prevent symlink attacks on temporary file
if [[ -L "${TEMP_BASTION_IP}" ]]; then
	echo "Security error: ${TEMP_BASTION_IP} is a symlink" >&2
	exit 1
fi

################################################################################
# Security helper: Safe write to temp file (prevents symlink attacks)
################################################################################
function safe_write_temp_file() {
	local content="$1"
	local target="${TEMP_BASTION_IP}"

	# Remove any existing file/symlink
	rm -f "${target}" 2>/dev/null || true

	# Create with restrictive permissions, fail if path is a symlink
	(
		set -o noclobber
		umask 077
		# Re-check for symlink inside subshell to minimize race window
		if [[ -L "${target}" ]]; then
			echo "Security error: ${target} is a symlink" >&2
			exit 1
		fi
		echo "${content}" > "${target}"
	)
}

# ANSI color codes for enhanced terminal output
readonly COLOR_RED='\033[0;31m'      # Error messages
readonly COLOR_GREEN='\033[0;32m'    # Success messages
readonly COLOR_YELLOW='\033[1;33m'   # Warning messages
readonly COLOR_BLUE='\033[0;34m'     # Info messages
readonly COLOR_RESET='\033[0m'       # Reset to default

#==============================================================================
# Utility Functions
# Reusable helper functions for logging, validation, and common operations
#==============================================================================

################################################################################
# Logging Functions
# Provide colored, categorized output for better user experience
################################################################################

################################################################################
# log_info: Display informational messages in blue
# Usage: log_info "message text"
################################################################################
function log_info() {
	echo -e "${COLOR_BLUE}[INFO]${COLOR_RESET} $*"
}

################################################################################
# log_success: Display success messages in green
# Usage: log_success "operation completed"
################################################################################
function log_success() {
	echo -e "${COLOR_GREEN}[SUCCESS]${COLOR_RESET} $*"
}

################################################################################
# log_warning: Display warning messages in yellow
# Usage: log_warning "potential issue detected"
################################################################################
function log_warning() {
	echo -e "${COLOR_YELLOW}[WARNING]${COLOR_RESET} $*"
}

################################################################################
# log_error: Display error messages in red to stderr
# Usage: log_error "operation failed"
################################################################################
function log_error() {
	echo -e "${COLOR_RED}[ERROR]${COLOR_RESET} $*" >&2
}

################################################################################
# die: Exit script with error message
# Logs error and terminates with exit code 1
# Usage: die "fatal error occurred"
################################################################################
function die() {
	log_error "$*"
	exit 1
}

################################################################################
# command_exists: Check if a command is available in PATH
# Returns: 0 if command exists, 1 otherwise
# Usage: if command_exists "jq"; then ...; fi
################################################################################
function command_exists() {
	command -v "$1" >/dev/null 2>&1
}

################################################################################
# is_var_set: Check if an environment variable is set and not empty
# Parameters:
#   $1 - Variable name to check
# Returns: 0 (true) if variable is set and non-empty, 1 (false) otherwise
# Usage: if is_var_set "CLUSTER_NAME"; then ...; fi
################################################################################
function is_var_set() {
	local var_name="$1"
	local var_value="${!var_name:-}"

	[[ -n "${var_value}" ]]
}

################################################################################
# validate_non_empty: Ensure environment variable is set and non-empty
# Parameters:
#   $1 - Variable name to validate
# Exits: With error if variable is empty or unset
# Usage: validate_non_empty "CLUSTER_NAME"
################################################################################
function validate_non_empty() {
	local var_name="$1"

	if ! is_var_set "${var_name}"; then
		die "${var_name} must be set and non-empty"
	fi
}

################################################################################
# prompt_input: Interactive prompt with validation and default values
# Parameters:
#   $1 - Prompt text to display
#   $2 - Variable name to store result
#   $3 - Default value (optional)
#   $4 - Allow empty input (default: false)
#   $5 - Hide input for secrets (default: false)
# Sets: Named variable with user input and exports it
# Usage: prompt_input "Enter name" "CLUSTER_NAME" "default" false false
################################################################################
function prompt_input() {
	local prompt_text="$1"
	local var_name="$2"
	local default_value="${3:-}"
	local allow_empty="${4:-false}"
	local is_secret="${5:-false}"

	local input_value

	if [[ "${is_secret}" == "true" ]]; then
		read -rsp "${prompt_text}: " input_value
		echo  # Add newline after hidden input
	else
		if [[ -n "${default_value}" ]]; then
			read -rp "${prompt_text} [${default_value}]: " input_value
			input_value="${input_value:-${default_value}}"
		else
			read -rp "${prompt_text} []: " input_value
		fi
	fi

	if [[ -z "${input_value}" ]] && [[ "${allow_empty}" != "true" ]]; then
		die "You must enter a value for ${var_name}"
	fi

	printf -v "${var_name}" '%s' "${input_value}"
	export "${var_name?}"
}

################################################################################
# verify_openstack_resource: Verify OpenStack resource exists
# Parameters:
#   $1 - Resource type (image, flavor, network, keypair, etc.)
#   $2 - Resource name or ID
#   $3 - Cloud name (optional, defaults to $CLOUD)
# Exits: With error if resource not found
# Usage: verify_openstack_resource "image" "rhel-8" "mycloud"
################################################################################
function verify_openstack_resource() {
	local resource_type="$1"
	local resource_name="$2"
	local cloud="${3:-${CLOUD}}"

	log_info "Verifying ${resource_type}: ${resource_name}"

	if ! openstack --os-cloud="${cloud}" "${resource_type}" show "${resource_name}" >/dev/null 2>&1; then
		die "Cannot find ${resource_type} '${resource_name}'. Please verify OpenStack configuration."
	fi

	log_success "Found ${resource_type}: ${resource_name}"
}

################################################################################
# wait_for_dns: Wait for DNS hostname to resolve with retry logic
# Parameters:
#   $1 - Hostname to resolve
#   $2 - Maximum attempts (default: 10)
#   $3 - Sleep interval in seconds (default: 5)
# Returns: 0 if resolved, 1 if timeout
# Usage: wait_for_dns "api.cluster.example.com" 20 10
################################################################################
function wait_for_dns() {
	local hostname="$1"
	local max_attempts="${2:-10}"
	local sleep_interval="${3:-5}"

	log_info "Waiting for DNS resolution: ${hostname}"

	for ((attempt = 1; attempt <= max_attempts; attempt++)); do
		if getent ahostsv4 "${hostname}" >/dev/null 2>&1; then
			log_success "DNS resolved: ${hostname}"
			return 0
		fi

		if [[ ${attempt} -lt ${max_attempts} ]]; then
			log_info "Attempt ${attempt}/${max_attempts} failed, retrying in ${sleep_interval}s..."
			sleep "${sleep_interval}"
		fi
	done

	return 1
}

################################################################################
# execute_with_check: Execute command with automatic error handling
# Parameters:
#   $1 - Description of operation (for logging)
#   $@ - Command and arguments to execute
# Exits: With error if command fails
# Usage: execute_with_check "Install packages" yum install -y package
################################################################################
function execute_with_check() {
	local description="$1"
	shift

	log_info "Executing: ${description}"

	local rc=0
	"$@" || rc=$?
	if [[ ${rc} -ne 0 ]]; then
		die "${description} failed with exit code ${rc}"
	fi

	log_success "${description} completed successfully"
}

#==============================================================================
# Main Functions
# Core business logic for cluster creation workflow
#==============================================================================

# Global flag to track metadata cleanup status
METADATA_CLEANED=false

################################################################################
# cleanup_metadata: Remove cluster metadata from controller on failure
# Deletes metadata.json from PowerVC controller to prevent orphaned resources
# Uses global METADATA_CLEANED flag to prevent duplicate cleanup attempts
# Safe to call multiple times (idempotent)
################################################################################
function cleanup_metadata() {
	if [[ "${METADATA_CLEANED}" == "true" ]]; then
		return 0
	fi

	# Guard against early failures where variables aren't set
	if [[ ! -v POWERVC_TOOL ]] || [[ ! -v CONTROLLER_IP ]]; then
		log_info "Cleanup skipped: required variables not initialized"
		return 0
	fi

	if [[ ! -v CLUSTER_DIR ]] || [[ -z "${CLUSTER_DIR}" ]]; then
		log_info "Cleanup skipped: CLUSTER_DIR not set"
		return 0
	fi

	# Guard against the file not existing
	if [[ ! -f "${CLUSTER_DIR}/metadata.json" ]]; then
		log_info "No metadata.json to clean up"
		return 0
	fi

	log_warning "Cleaning up metadata.json"

	if ! "${POWERVC_TOOL}" \
		send-metadata \
		--deleteMetadata "${CLUSTER_DIR}/metadata.json" \
		--serverIP "${CONTROLLER_IP}" \
		--shouldDebug true; then
		log_error "Failed to delete metadata, but continuing..."
	fi

	METADATA_CLEANED=true
}

################################################################################
# cleanup_on_exit: Trap handler for script exit
# Registered via: trap cleanup_on_exit EXIT
# Cleans up:
#   - Temporary bastion IP file
# Logs a failure message when the script exits non-zero
################################################################################
function cleanup_on_exit() {
	local exit_code=$?

	# Stop the router spread guard, if it is running
	stop_router_spread_guard

	# Always clean up temporary files
	[[ -f "${TEMP_BASTION_IP}" ]] && /bin/rm -f "${TEMP_BASTION_IP}"

	if [[ ${exit_code} -ne 0 ]]; then
		log_error "Script failed with exit code ${exit_code}"
	fi
}

trap cleanup_on_exit EXIT

################################################################################
# initialize_powervc_tool: Determine architecture-specific tool binary
# Detects system architecture and sets POWERVC_TOOL to appropriate binary name
# Supported architectures: x86_64, amd64, ppc64le, aarch64
# Sets: POWERVC_TOOL global variable
# Exits: If architecture is unsupported
################################################################################
function initialize_powervc_tool() {
	local arch
	arch="$(uname -m)"

	case "${arch}" in
		x86_64|amd64|ppc64le|aarch64)
			# Keep as-is
			;;
		*)
			die "Unsupported architecture: ${arch}"
			;;
	esac

	POWERVC_TOOL="ocp-ipi-powervc-linux-${arch}"
	readonly POWERVC_TOOL

	log_info "Using PowerVC tool: ${POWERVC_TOOL}"
}

################################################################################
# check_required_programs: Verify required dependencies are installed
# Checks for required command-line tools in PATH
# Required programs:
#   - ocp-ipi-powervc-linux-{arch}: PowerVC automation tool
#   - openshift-install: OpenShift installer
#   - openstack: OpenStack CLI client
#   - jq: JSON processor
#   - getent: DNS resolution utility
#   - podman: Pull secret validation
#   - ssh-keygen: SSH public key validation
# Exits: If any required program is missing
################################################################################
function check_required_programs() {
	local -a required_programs=("${POWERVC_TOOL}" "openshift-install" "openstack" "jq" "getent" "podman" "ssh-keygen" )
	local missing_programs=()

	case "${USE_ROUTER_SPREAD_GUARD}" in
		true)
			required_programs+=("oc")
			# Must be a valid Kubernetes label value
			if [[ ! "${ROUTER_GUARD_ZONE}" =~ ^[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?$ ]]; then
				die "ROUTER_GUARD_ZONE is not a valid label value: ${ROUTER_GUARD_ZONE}"
			fi
			;;
		false)
			;;
		*)
			die "USE_ROUTER_SPREAD_GUARD must be \"true\" or \"false\", got: ${USE_ROUTER_SPREAD_GUARD}"
			;;
	esac

	log_info "Checking required programs..."

	for program in "${required_programs[@]}"; do
		if ! command_exists "${program}"; then
			missing_programs+=("${program}")
			log_error "Missing required program: ${program}"
		fi
	done

	if [[ ${#missing_programs[@]} -gt 0 ]]; then
		die "Missing required programs: ${missing_programs[*]}"
	fi

	log_success "All required programs are available"
}

################################################################################
# verify_openstack_connectivity: Test OpenStack API connectivity
# Performs a simple API call to verify authentication and connectivity
# Uses: $CLOUD environment variable for cloud selection
# Exits: If OpenStack is unreachable or authentication fails
################################################################################
function verify_openstack_connectivity() {
	log_info "Verifying OpenStack connectivity..."

	if ! openstack --os-cloud="${CLOUD}" image list >/dev/null 2>&1; then
		die "Cannot connect to OpenStack. Please verify clouds.yaml configuration."
	fi

	log_success "OpenStack connectivity verified"
}

################################################################################
# get_network_info: Retrieve network configuration from OpenStack
# Queries OpenStack for subnet ID and CIDR information
# Sets global variables:
#   - SUBNET_ID: OpenStack subnet UUID
#   - MACHINE_NETWORK: Network CIDR (e.g., 192.168.1.0/24)
# Uses: $CLOUD, $NETWORK_NAME
# Exits: If network information cannot be retrieved
################################################################################
function get_network_info() {
	log_info "Retrieving network information for: ${NETWORK_NAME}"

	# Get subnet ID from network
	local subnet_output
	subnet_output=$(openstack --os-cloud="${CLOUD}" network show "${NETWORK_NAME}" --format shell 2>/dev/null | grep '^subnets=')

	if [[ -z "${subnet_output}" ]]; then
		die "Failed to retrieve subnet information for network: ${NETWORK_NAME}"
	fi

	SUBNET_ID=$(echo "${subnet_output}" | sed -e "s,^[^']*',," -e "s,'.*$,,")

	if [[ -z "${SUBNET_ID}" ]]; then
		die "SUBNET_ID is empty after parsing"
	fi

	log_info "Subnet ID: ${SUBNET_ID}"

	# Get machine network CIDR from subnet
	local cidr_output
	cidr_output=$(openstack --os-cloud="${CLOUD}" subnet show "${SUBNET_ID}" --format shell 2>/dev/null | grep '^cidr=')

	if [[ -z "${cidr_output}" ]]; then
		die "Failed to retrieve CIDR for subnet: ${SUBNET_ID}"
	fi

	MACHINE_NETWORK=$(echo "${cidr_output}" | sed -re 's,^[^"]*"(.*)",\1,')

	if [[ -z "${MACHINE_NETWORK}" ]]; then
		die "MACHINE_NETWORK is empty after parsing"
	fi

	log_success "Machine network CIDR: ${MACHINE_NETWORK}"
}

################################################################################
# get_rhcos_info: Retrieve RHCOS image information from installer
# Queries openshift-install for the appropriate RHCOS image for ppc64le
# Sets global variables:
#   - RHCOS_URL: Download URL for RHCOS image
#   - RHCOS_FILENAME: Image name without .qcow2.gz extension
# Exits: If RHCOS information cannot be retrieved
################################################################################
function get_rhcos_info() {
	log_info "Retrieving RHCOS image information..."

	# Determine target architecture for RHCOS
	# Note: This is the cluster architecture, which may differ from host
	local target_arch="ppc64le"  # PowerVC clusters are always ppc64le

	local rhcos_json
	rhcos_json=$(openshift-install coreos print-stream-json 2>/dev/null)

	if [[ -z "${rhcos_json}" ]]; then
		die "Failed to retrieve RHCOS stream JSON"
	fi

	RHCOS_URL=$(echo "${rhcos_json}" | jq -r ".architectures.${target_arch}.artifacts.openstack.formats.\"qcow2.gz\".disk.location")

	if [[ -z "${RHCOS_URL}" ]] || [[ "${RHCOS_URL}" == "null" ]]; then
		die "Failed to extract RHCOS URL from stream JSON"
	fi

	RHCOS_FILENAME="${RHCOS_URL##*/}"
	RHCOS_FILENAME="${RHCOS_FILENAME//.qcow2.gz/}"

	if [[ -z "${RHCOS_FILENAME}" ]]; then
		die "RHCOS_FILENAME is empty after parsing"
	fi

	if is_var_set PROJECT; then
		log_info "Prepending project (${PROJECT}) to RHCOS filename"
		RHCOS_FILENAME="${PROJECT}${RHCOS_FILENAME}"
	fi

	log_success "RHCOS image: ${RHCOS_FILENAME}"
}

################################################################################
# verify_controller: Verify PowerVC controller connectivity and health
# Tests network connectivity via ping and performs health check
# Uses: $CONTROLLER_IP, $POWERVC_TOOL
# Exits: If controller is unreachable or health check fails
################################################################################
function verify_controller() {
	log_info "Verifying controller connectivity: ${CONTROLLER_IP}"

	if ! ping -c1 -W5 "${CONTROLLER_IP}" >/dev/null 2>&1; then
		die "Cannot ping controller at ${CONTROLLER_IP}"
	fi

	log_success "Controller is reachable"

	if ! "${POWERVC_TOOL}" \
		check-alive \
		--serverIP "${CONTROLLER_IP}" \
		--shouldDebug true; then
		die "Controller health check failed"
	fi

	log_success "Controller health check passed"
}

################################################################################
# collect_environment_variables: Gather all required configuration
# Prompts user for any missing environment variables
# Handles both interactive and automated (pre-set variables) modes
# Supports pull secret from file or direct input
# Loads PULL_SECRET from PULLSECRET_FILE when provided
# Validates installer SSH public key format and existence
# Sets and exports variables needed by later phases
################################################################################
function collect_environment_variables() {
	log_info "Collecting environment variables..."

	# Cloud name from clouds.yaml
	if [[ ! -v CLOUD ]]; then
		prompt_input "What is the cloud name in ~/.config/openstack/clouds.yaml" "CLOUD"
	fi

	# Base domain for cluster DNS
	if [[ ! -v BASEDOMAIN ]]; then
		prompt_input "What is the base domain" "BASEDOMAIN"
	fi

	# Bastion host image
	if [[ ! -v BASTION_IMAGE_NAME ]]; then
		prompt_input "What is the image name to use for the bastion" "BASTION_IMAGE_NAME"
	fi

	# Cluster installation directory
	if [[ ! -v CLUSTER_DIR ]]; then
		prompt_input "What directory should be used for the installation" "CLUSTER_DIR" "test"

		validate_cluster_dir_not_exists
	fi

	# Cluster name
	if [[ ! -v CLUSTER_NAME ]]; then
		prompt_input "What is the name of the cluster" "CLUSTER_NAME"
	fi

	# OpenStack flavor for nodes
	if [[ ! -v FLAVOR_NAME ]]; then
		prompt_input "What is the OpenStack flavor" "FLAVOR_NAME"
	fi

	# Bastion and per-plane flavors default to FLAVOR_NAME
	BASTION_FLAVOR_NAME="${BASTION_FLAVOR_NAME:-${FLAVOR_NAME}}"
	CONTROL_FLAVOR_NAME="${CONTROL_FLAVOR_NAME:-${FLAVOR_NAME}}"
	COMPUTE_FLAVOR_NAME="${COMPUTE_FLAVOR_NAME:-${FLAVOR_NAME}}"

	# Availability zone (machine type)
	if [[ ! -v MACHINE_TYPE ]]; then
		prompt_input "What is the OpenStack machine type" "MACHINE_TYPE"
	fi

	# Per-plane machine types default to MACHINE_TYPE
	CONTROL_MACHINE_TYPE="${CONTROL_MACHINE_TYPE:-${MACHINE_TYPE}}"
	COMPUTE_MACHINE_TYPE="${COMPUTE_MACHINE_TYPE:-${MACHINE_TYPE}}"

	# Node counts
	CONTROL_REPLICAS="${CONTROL_REPLICAS:-3}"
	COMPUTE_REPLICAS="${COMPUTE_REPLICAS:-3}"

	# OpenStack network
	if [[ ! -v NETWORK_NAME ]]; then
		prompt_input "What is the OpenStack network" "NETWORK_NAME"
	fi

	# Pull secret (from file or direct input)
	if [[ -v PULLSECRET_FILE ]]; then
		if [[ ! -f "${PULLSECRET_FILE}" ]]; then
			log_warning "PULLSECRET_FILE (${PULLSECRET_FILE}) does not exist"
			prompt_input "What is your pull secret" "PULL_SECRET" "" false true
		else
			if ! PULL_SECRET=$(cat "${PULLSECRET_FILE}"); then
				die "Failed to read pull secret from: ${PULLSECRET_FILE}"
			fi
			if [[ -z "${PULL_SECRET}" ]]; then
				die "Pull secret file is empty: ${PULLSECRET_FILE}"
			fi
			export PULL_SECRET
			log_success "Loaded pull secret from file"
		fi
	else
		if [[ ! -v PULL_SECRET ]]; then
			prompt_input "What is your pull secret" "PULL_SECRET" "" false true
		fi
	fi

	# SSH public key for cluster nodes
	if [[ ! -v INSTALLER_SSHKEY ]]; then
		prompt_input "What ssh key is used by the installer" "INSTALLER_SSHKEY"
	fi

	if [[ ! -f "${INSTALLER_SSHKEY}" ]]; then
		die "SSH key file does not exist: ${INSTALLER_SSHKEY}"
	fi

	# Strip carriage returns before validation
	SSH_KEY=$(cat "${INSTALLER_SSHKEY}" | tr -d '\r')
	if [[ -z "${SSH_KEY}" ]]; then
		die "SSH key file is empty: ${INSTALLER_SSHKEY}"
	fi

	# Verify that INSTALLER_SSHKEY is a valid public SSH key
	# Public SSH keys should start with ssh-rsa, ssh-ed25519, ecdsa-sha2-nistp256, etc.
	# Format: ssh-<type> <base64-key-data> [optional-comment]
	if ! echo "${SSH_KEY}" | grep -qE '^(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp(256|384|521)|ssh-dss) [A-Za-z0-9+/]+=*( .*)?$'; then
		die "Invalid SSH public key format in ${INSTALLER_SSHKEY}. Expected format: 'ssh-<type> <key-data> [optional-comment]'"
	fi

	# Additional validation: use ssh-keygen to verify the key format
	if ! ssh-keygen -l -f "${INSTALLER_SSHKEY}" &> /dev/null; then
		die "SSH key validation failed: ${INSTALLER_SSHKEY} is not a valid public SSH key"
	fi
	log_success "Verified SSH public key format"

	readonly SSH_KEY

	# PowerVC controller IP
	if [[ ! -v CONTROLLER_IP ]]; then
		prompt_input "What is the ${POWERVC_TOOL} master controller IP" "CONTROLLER_IP"
	fi

	# OpenStack keypair for bastion
	if [[ ! -v SSHKEY_NAME ]]; then
		prompt_input "What is the OpenStack keypair to use for the bastion" "SSHKEY_NAME"
	fi

	log_success "All environment variables collected"
}

################################################################################
# validate_cluster_dir_not_exists: Ensure the cluster directory does not already exist
# Exits if ${CLUSTER_DIR} is an existing directory
################################################################################
function validate_cluster_dir_not_exists() {
	if [[ -d "${CLUSTER_DIR}" ]]; then
		die "Directory ${CLUSTER_DIR} already exists. Please delete it or choose a different name."
	fi
}

################################################################################
# validate_environment_variables: Ensure all required variables are set
# Validates that critical environment variables are non-empty
# Should be called after collect_environment_variables
# Exits: If any required variable is missing or empty
################################################################################
function validate_environment_variables() {
	log_info "Validating environment variables..."

	local -a required_vars=(
		"BASEDOMAIN"
		"BASTION_IMAGE_NAME"
		"CLOUD"
		"CLUSTER_DIR"
		"CLUSTER_NAME"
		"CONTROLLER_IP"
		"FLAVOR_NAME"
		"BASTION_FLAVOR_NAME"
		"CONTROL_FLAVOR_NAME"
		"COMPUTE_FLAVOR_NAME"
		"MACHINE_TYPE"
		"CONTROL_MACHINE_TYPE"
		"COMPUTE_MACHINE_TYPE"
		"CONTROL_REPLICAS"
		"COMPUTE_REPLICAS"
		"NETWORK_NAME"
		"SSHKEY_NAME"
	)

	for var in "${required_vars[@]}"; do
		validate_non_empty "${var}"
	done

	if [[ ! "${CONTROL_REPLICAS}" =~ ^[1-9][0-9]*$ ]]; then
		die "CONTROL_REPLICAS must be a positive integer, got: ${CONTROL_REPLICAS}"
	fi
	if [[ ! "${COMPUTE_REPLICAS}" =~ ^[0-9]+$ ]]; then
		die "COMPUTE_REPLICAS must be a non-negative integer, got: ${COMPUTE_REPLICAS}"
	fi

	log_success "All environment variables validated"
}

################################################################################
# verify_all_openstack_resources: Verify all OpenStack resources exist
# Checks that all required OpenStack resources are available before proceeding
# Verifies:
#   - Bastion image
#   - Node, bastion, control plane and compute flavors
#   - Network
#   - SSH keypair
#   - Availability zone
#   - RHCOS image
# Exits: If any resource is not found
################################################################################
function verify_all_openstack_resources() {
	log_info "Verifying OpenStack resources..."

	verify_openstack_resource "image" "${BASTION_IMAGE_NAME}"
	local flavor
	local -A seen_flavors=()
	for flavor in "${FLAVOR_NAME}" "${BASTION_FLAVOR_NAME}" "${CONTROL_FLAVOR_NAME}" "${COMPUTE_FLAVOR_NAME}"; do
		[[ -n "${seen_flavors[${flavor}]:-}" ]] && continue
		seen_flavors["${flavor}"]=1
		verify_openstack_resource "flavor" "${flavor}"
	done
	verify_openstack_resource "network" "${NETWORK_NAME}"
	verify_openstack_resource "keypair" "${SSHKEY_NAME}"

	# Verify availability zones (bastion, control plane, compute)
	local zone
	local -A seen_zones=()
	for zone in "${MACHINE_TYPE}" "${CONTROL_MACHINE_TYPE}" "${COMPUTE_MACHINE_TYPE}"; do
		[[ -n "${seen_zones[${zone}]:-}" ]] && continue
		seen_zones["${zone}"]=1

		log_info "Verifying availability zone: ${zone}"
		if ! openstack --os-cloud="${CLOUD}" availability zone list --format csv 2>/dev/null | grep -qF "\"${zone}\""; then
			die "Cannot find availability zone: ${zone}"
		fi
		log_success "Found availability zone: ${zone}"
	done

	# Verify RHCOS image
	verify_openstack_resource "image" "${RHCOS_FILENAME}"

	log_success "All OpenStack resources verified"
}

################################################################################
# verify_pullsecret: Validate pull secret by testing image pull
# Verifies that the pull secret file is valid and has access to the OpenShift
# release images by:
#   1. Checking the pull secret file exists and is readable
#   2. Extracting the release image URL from openshift-install version
#   3. Attempting to pull the release image with podman
#   4. Cleaning up the pulled image
#
# This validation provides early feedback before installation begins.
#
# NOTE: This function requires PULLSECRET_FILE to be set and point to a
# readable file. It will fail if only PULL_SECRET is provided directly
# (without a backing file). Callers must ensure PULLSECRET_FILE is set
# before invoking this function.
#
# Prerequisites:
#   - PULLSECRET_FILE must be set and reference a readable auth file
#   - openshift-install binary must be in PATH
#   - podman must be installed and accessible
#   - Network connectivity to the image registry
#
# Global Variables Used:
#   PULLSECRET_FILE - Path to the pull secret file (must be set)
#
# Exit Conditions:
#   - Pull secret file not found or not readable
#   - openshift-install command fails or returns empty output
#   - Cannot extract release image URL from version output
#   - Pull secret authentication fails
#   - Image pull fails (network, registry, or permission issues)
#
# Side Effects:
#   - Temporarily pulls container image (cleaned up after verification)
#   - May leave orphaned image if cleanup fails (warning issued)
#
# Usage:
#   verify_pullsecret
#
# Example Output:
#   [INFO] Verifying pull secret...
#   [INFO] Getting OpenShift installer version...
#   [INFO] Extracting release image from version output...
#   [INFO] Testing pull secret by pulling release image: quay.io/...
#   [INFO] This may take a moment...
#   [SUCCESS] Successfully pulled release image
#   [INFO] Cleaning up pulled image...
#   [SUCCESS] Cleaned up pulled image
#   [SUCCESS] Pull secret verification completed successfully
################################################################################
function verify_pullsecret() {
	local version_output
	local release_image_line
	local release_image
	local pull_output

	log_info "Verifying pull secret..."

	# Validate pull secret file exists and is readable
	if [[ ! -f "${PULLSECRET_FILE}" ]]; then
		die "Pull secret file not found: ${PULLSECRET_FILE}"
	fi
	if [[ ! -r "${PULLSECRET_FILE}" ]]; then
		die "Pull secret file is not readable: ${PULLSECRET_FILE}"
	fi

	# Get openshift-install version output
	log_info "Getting OpenShift installer version..."
	if ! version_output=$(openshift-install version 2>&1); then
		die "Failed to execute 'openshift-install version'. Ensure openshift-install is in PATH and executable."
	fi
	if [[ -z "${version_output}" ]]; then
		die "openshift-install version returned empty output"
	fi
	log_info "version_output: ${version_output}"

	# If the override env var is set, use it directly; otherwise parse from version output
	if [[ -n "${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE:-}" ]]; then
		release_image="${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}"
		log_info "Using release image override: ${release_image}"
	else
		# Extract release image line
		log_info "Extracting release image from version output..."
		if ! release_image_line=$(echo "${version_output}" | grep -i '^release image'); then
			die "Could not find 'release image' in openshift-install version output. Output was: ${version_output}"
		fi
		log_info "release_image_line: ${release_image_line}"

		# Parse release image URL (format: "release image <image-url>")
		# Use awk for more robust parsing instead of cut
		release_image=$(echo "${release_image_line}" | awk '{print $3}')
		if [[ -z "${release_image}" ]]; then
			die "Failed to extract release image URL from line: ${release_image_line}"
		fi
		log_info "release_image: ${release_image}"
	fi

	# Validate release image format (should be a registry URL)
	if [[ ! "${release_image}" =~ ^[a-zA-Z0-9._-]+\.[a-zA-Z0-9._-]+/.+ ]]; then
		log_warning "Release image URL format looks unusual: ${release_image}"
	fi

	# Attempt to pull the release image using the pull secret
	log_info "Testing pull secret by pulling release image: ${release_image}"
	log_info "This may take a moment..."

	if ! pull_output=$(podman pull --quiet --authfile="${PULLSECRET_FILE}" "${release_image}" 2>&1); then
		log_error "Failed to pull release image using the provided pull secret"
		log_error "Image: ${release_image}"
		log_error "Pull secret file: ${PULLSECRET_FILE}"
		log_error "Error output: ${pull_output}"
		die "Pull secret verification failed. Please check that your pull secret is valid and has access to the release image."
	fi

	log_success "Successfully pulled release image"

	# Clean up the pulled image using the original release_image reference
	# Note: podman pull output may contain additional text, so we use the known image reference
	log_info "Cleaning up pulled image..."
	if ! podman rmi "${release_image}" >/dev/null 2>&1; then
		log_warning "Failed to remove pulled image ${release_image}. You may need to clean it up manually with: podman rmi ${release_image}"
	else
		log_success "Cleaned up pulled image"
	fi

	log_success "Pull secret verification completed successfully"
}

################################################################################
# create_bastion_host: Create bastion host with HAProxy load balancer
# Creates a bastion VM and stores its IP in ${TEMP_BASTION_IP}
# Sets global variables:
#   - VIP_API: API VIP read from the bastion IP file
#   - VIP_INGRESS: Ingress VIP read from the bastion IP file
# Creates: ${CLUSTER_DIR} and ${TEMP_BASTION_IP}
# Exits: If bastion creation fails or the IP file is not created
################################################################################
function create_bastion_host() {
	log_info "Creating bastion host..."

	# Remove previous bastion IP file if it exists
	[[ -f "${TEMP_BASTION_IP}" ]] && rm -f "${TEMP_BASTION_IP}"

	# Create cluster directory for installation files
	mkdir "${CLUSTER_DIR}"

	execute_with_check "Bastion creation" \
		"${POWERVC_TOOL}" \
		create-bastion \
		--cloud "${CLOUD}" \
		--bastionName "${CLUSTER_NAME}" \
		--availabilityZone "${MACHINE_TYPE}" \
		--flavorName "${BASTION_FLAVOR_NAME}" \
		--imageName "${BASTION_IMAGE_NAME}" \
		--networkName "${NETWORK_NAME}" \
		--sshKeyName "${SSHKEY_NAME}" \
		--domainName "${BASEDOMAIN}" \
		--enableHAProxy true \
		--bastionRsa "${BASTION_RSA}" \
		--serverIP "${CONTROLLER_IP}" \
		--bastionIpFile "${TEMP_BASTION_IP}" \
		--shouldDebug true

	if [[ ! -f "${TEMP_BASTION_IP}" ]]; then
		die "Bastion IP file not created: ${TEMP_BASTION_IP}"
	fi

	VIP_API=$(cat "${TEMP_BASTION_IP}")
	VIP_INGRESS=$(cat "${TEMP_BASTION_IP}")

	if [[ -z "${VIP_API}" ]] || [[ -z "${VIP_INGRESS}" ]]; then
		die "VIP_API and VIP_INGRESS must be defined"
	fi

	log_success "Bastion created with VIP: ${VIP_API}"
}

################################################################################
# wait_for_all_dns_entries: Wait for DNS propagation of all cluster entries
# Polls until all required entries are resolvable:
#   - Wildcard DNS is tested via a0..a60.apps.<cluster>.<domain>
#   - API endpoint: api.<cluster>.<domain>
#   - Internal API: api-int.<cluster>.<domain>
# Retry strategy:
#   - Outer loop: Up to 20 attempts
#   - Wildcard probes: 61 names with 5s intervals
#   - API endpoints: Up to 10 attempts each with 5s intervals
#   - Between outer attempts: 15s delay
# Exits: If DNS entries don't propagate within timeout
################################################################################
function wait_for_all_dns_entries() {
	log_info "Waiting for DNS entries to propagate..."

	local max_outer_attempts=20
	local outer_attempt=0

	while ((outer_attempt < max_outer_attempts)); do
		((outer_attempt+=1))
		local all_found=true

		# Check wildcard DNS entry (*.apps.<cluster>.<domain>)
		log_info "Checking wildcard DNS entry (attempt ${outer_attempt}/${max_outer_attempts})..."
		local wildcard_found=false

		for ((tries = 0; tries <= 60; tries++)); do
			local dns_name="a${tries}.apps.${CLUSTER_NAME}.${BASEDOMAIN}"

			if getent ahostsv4 "${dns_name}" >/dev/null 2>&1; then
				log_success "Wildcard DNS resolved: ${dns_name}"
				wildcard_found=true
				break
			fi

			sleep 5
		done

		if [[ "${wildcard_found}" != "true" ]]; then
			all_found=false
			log_warning "Wildcard DNS not yet available, retrying..."
			sleep 15
			continue
		fi

		# Check api and api-int DNS entries
		for prefix in api api-int; do
			local dns_name="${prefix}.${CLUSTER_NAME}.${BASEDOMAIN}"

			if ! wait_for_dns "${dns_name}" 10 5; then
				log_warning "DNS entry not yet available: ${dns_name}"
				all_found=false
			fi
		done

		if [[ "${all_found}" == "true" ]]; then
			log_success "All DNS entries are resolvable"
			break
		fi

		sleep 15
	done

	if [[ "${all_found}" != "true" ]]; then
		die "DNS entries did not become available within timeout"
	fi
}

################################################################################
# verify_vip_matches_dns: Verify bastion VIP matches DNS resolution
# Ensures that the DNS entry for api.<cluster>.<domain> resolves to the
# bastion's VIP address. This confirms DNS is properly configured.
# Retry strategy: Up to 60 attempts with 15s intervals (15 minutes total)
# Exits: If VIP doesn't match DNS after all attempts
################################################################################
function verify_vip_matches_dns() {
	log_info "Verifying VIP matches DNS..."

	local max_attempts=60
	local dns_name="api.${CLUSTER_NAME}.${BASEDOMAIN}"

	for ((attempt = 1; attempt <= max_attempts; attempt++)); do
		local resolved_ip
		resolved_ip=$(getent ahostsv4 "${dns_name}" 2>/dev/null | grep STREAM | cut -f1 -d' ' | head -n1)

		log_info "Attempt ${attempt}/${max_attempts}: DNS=${resolved_ip}, VIP=${VIP_API}"

		if [[ "${resolved_ip}" == "${VIP_API}" ]]; then
			log_success "VIP matches DNS resolution"
			return 0
		fi

		if [[ ${attempt} -lt ${max_attempts} ]]; then
			log_warning "VIP mismatch, retrying in 15s..."
			sleep 15
		fi
	done

	die "VIP (${VIP_API}) does not match DNS resolution after ${max_attempts} attempts"
}

################################################################################
# create_install_config: Generate OpenShift install-config.yaml
# Creates the installation configuration file with:
#   - Cluster metadata (name, domain)
#   - Network configuration (CIDR ranges)
#   - PowerVC platform settings with user-managed load balancer
#   - Control plane and worker definitions for ppc64le
#   - Authentication (pull secret, SSH key)
# Prints a masked version of the generated file to the console
# Creates: ${CLUSTER_DIR}/install-config.yaml
################################################################################
function create_install_config() {
	log_info "Creating install-config.yaml..."

	local pull_secret
	# sed is used to properly escape single quotes in JSON string
	# shellcheck disable=SC2001
	pull_secret=$(echo "${PULL_SECRET}" | sed "s/'/'\\\\''/g")
	local ssh_key
	# sed indents every line including the first for YAML block format
	# shellcheck disable=SC2001
	ssh_key=$(echo "${SSH_KEY}" | sed 's/^/  /')

	cat > "${CLUSTER_DIR}/install-config.yaml" <<EOF
apiVersion: v1
baseDomain: ${BASEDOMAIN}
compute:
- architecture: ppc64le
  hyperthreading: Enabled
  name: worker
  platform:
    powervc:
      type: ${COMPUTE_FLAVOR_NAME}
      zones:
        - ${COMPUTE_MACHINE_TYPE}
  replicas: ${COMPUTE_REPLICAS}
controlPlane:
  architecture: ppc64le
  hyperthreading: Enabled
  name: master
  platform:
    powervc:
      type: ${CONTROL_FLAVOR_NAME}
      zones:
        - ${CONTROL_MACHINE_TYPE}
  replicas: ${CONTROL_REPLICAS}
metadata:
  creationTimestamp: null
  name: ${CLUSTER_NAME}
networking:
  clusterNetwork:
  - cidr: 10.116.0.0/14
    hostPrefix: 23
  machineNetwork:
  - cidr: ${MACHINE_NETWORK}
  networkType: OVNKubernetes
  serviceNetwork:
  - 172.30.0.0/16
platform:
  powervc:
    loadBalancer:
      type: UserManaged
    apiVIPs:
    - ${VIP_API}
    cloud: ${CLOUD}
    clusterOSImage: ${RHCOS_FILENAME}
    defaultMachinePlatform:
      type: ${FLAVOR_NAME}
    ingressVIPs:
    - ${VIP_INGRESS}
    controlPlanePort:
      fixedIPs:
        - subnet:
            id: ${SUBNET_ID}
credentialsMode: Passthrough
pullSecret: '${pull_secret}'
sshKey: |
${ssh_key}
EOF

# Example:
#featureSet: CustomNoUpgrade
#featureGates:
#   - ClusterAPIInstall=true

	log_info "Install configuration:"
	echo "8<-----8<-----8<-----8<-----8<-----8<-----8<-----8<-----8<-----8<-----"
	sed \
		-e '/^pullSecret: |/{n; d;}' \
		-e 's/^pullSecret: '\''.*$/pullSecret: /' \
		-e 's/^sshKey: '\''.*$/sshKey: /' \
		"${CLUSTER_DIR}/install-config.yaml" |
		awk '
/^sshKey:/ { print "sshKey: "; skip=1; next }
skip && /^  / { next }
skip { skip=0 }
{ print }
'
	echo "8<-----8<-----8<-----8<-----8<-----8<-----8<-----8<-----8<-----8<-----"

	log_success "install-config.yaml created"
}

################################################################################
# configure_multipath: Configure multipath on master and worker nodes
# If USE_MULTIPATH is enabled:
#   1. Creates MachineConfig manifest for master nodes (99-master-multipath.yaml)
#   2. Creates MachineConfig manifest for worker nodes (99-worker-multipath.yaml)
# Modifies: ${CLUSTER_DIR}/manifests/
################################################################################
function configure_multipath() {
	if ! ${USE_MULTIPATH}; then
		return 0
	fi

	log_info "Configuring multipath on master and worker nodes..."

	cat > "${CLUSTER_DIR}/manifests/99-master-multipath.yaml" <<EOF
apiVersion: machineconfiguration.openshift.io/v1
kind: MachineConfig
metadata:
  name: 99-master-multipath
  labels:
    machineconfiguration.openshift.io/role: master
spec:
  kernelArguments:
    - rd.multipath=default
    - root=/dev/disk/by-label/dm-mpath-root
  config:
    ignition:
      version: 3.4.0
    storage:
      files:
        - path: /etc/multipath.conf
          mode: 420
          overwrite: true
          contents:
            source: data:,defaults%20%7B%0A%20%20user_friendly_names%20yes%0A%20%20find_multipaths%20yes%0A%7D%0A
    systemd:
      units:
        - name: multipathd.service
          enabled: true
EOF

	cat > "${CLUSTER_DIR}/manifests/99-worker-multipath.yaml" <<EOF
apiVersion: machineconfiguration.openshift.io/v1
kind: MachineConfig
metadata:
  name: 99-worker-multipath
  labels:
    machineconfiguration.openshift.io/role: worker
spec:
  kernelArguments:
    - rd.multipath=default
    - root=/dev/disk/by-label/dm-mpath-root
  config:
    ignition:
      version: 3.4.0
    storage:
      files:
        - path: /etc/multipath.conf
          mode: 420
          overwrite: true
          contents:
            source: data:,defaults%20%7B%0A%20%20user_friendly_names%20yes%0A%20%20find_multipaths%20yes%0A%7D%0A
    systemd:
      units:
        - name: multipathd.service
          enabled: true
EOF

	log_success "Multipath MachineConfigs created: 99-master-multipath.yaml and 99-worker-multipath.yaml"
}

################################################################################
# configure_sriov: Configure SR-IOV direct vNIC networking
# If USE_SRIOV is enabled:
#   1. Updates bootstrap and master inframachine manifests for direct vNICs
#   2. Pre-creates OpenStack direct ports with binding profile for bootstrap/masters
#   3. Updates worker machineset manifest to use direct vNIC ports
# Arguments:
#   $1 - infra_id (cluster infrastructure ID from metadata.json)
# Modifies: Manifests in ${CLUSTER_DIR}
################################################################################
function configure_sriov() {
	local infra_id="$1"

	if ! ${USE_SRIOV}; then
		return 0
	fi

	echo "Using SR-IOV networking"

	# Modify bootstrap and master machines
	find "${CLUSTER_DIR}" -type f -iname "*10_inframachine*" \
		-exec printf 'Updating: %s\n' '{}' \; \
		-exec yq eval --inplace \
		'.spec.ports[0].vnicType = "direct"' '{}' \;
	find "${CLUSTER_DIR}" -type f -iname "*10_inframachine*" \
		-exec printf 'Result: %s\n' '{}' \; \
		-exec yq eval '.spec.ports' '{}' \;

	local name
	for name in "${infra_id}-bootstrap" "${infra_id}-master-0" "${infra_id}-master-1" "${infra_id}-master-2"
	do
		echo "Creating port: ${name}-0"
		openstack --os-cloud="${CLOUD}" port create \
			--network "${NETWORK_NAME}" \
			--vnic-type direct \
			--binding-profile '{"capacity": 0.02, "delete_with_instance": 1, "vnic_required_vfs": 2}' \
			"${name}-0"
	done

	# Modify worker machineset
	local file
	file=$(find "${CLUSTER_DIR}" -type f -name 99_openshift-cluster-api_worker-machineset-0.yaml)
	local network_id
	network_id=$(openstack --os-cloud="${CLOUD}" network show "${NETWORK_NAME}" -f value -c id)
	yq eval --inplace 'del(.spec.template.spec.providerSpec.value.networks)' "${file}"
	yq eval --inplace '.spec.template.spec.providerSpec.value.ports[0].vnicType = "direct"' "${file}"
	yq eval --inplace '.spec.template.spec.providerSpec.value.ports[0].portSecurity = false' "${file}"
	yq eval --inplace ".spec.template.spec.providerSpec.value.ports[0].networkID = \"${network_id}\"" "${file}"
	yq eval --inplace '.spec.template.spec.providerSpec.value.ports[0].nameSuffix = "nodes"' "${file}"
	yq eval --inplace ".spec.template.spec.providerSpec.value.ports[0].fixedIPs[0].subnetID = \"${SUBNET_ID}\"" "${file}"
	yq eval --inplace '.spec.template.spec.providerSpec.value.ports[0].profile.capacity = "0.02"' "${file}"
	yq eval --inplace '.spec.template.spec.providerSpec.value.ports[0].profile.delete_with_instance = "1"' "${file}"
	yq eval --inplace '.spec.template.spec.providerSpec.value.ports[0].profile.vnic_required_vfs = "2"' "${file}"
	echo "8<--------8<--------8<--------8<--------8<--------8<--------8<--------"
	yq eval '.spec.template.spec.providerSpec.value' "${file}"
	echo "8<--------8<--------8<--------8<--------8<--------8<--------8<--------"
}

################################################################################
# router_guard_oc: Run oc against the new cluster with a request timeout
# Arguments:
#   $@ - oc arguments
################################################################################
function router_guard_oc() {
	oc --kubeconfig="${CLUSTER_DIR}/auth/kubeconfig" --request-timeout=20s "$@"
}

################################################################################
# router_guard_set_zone: Overwrite the zone labels of a node
# Arguments:
#   $1 - node name
# Uses: ROUTER_GUARD_ZONE
################################################################################
function router_guard_set_zone() {
	router_guard_oc label node "$1" \
		"topology.kubernetes.io/zone=${ROUTER_GUARD_ZONE}" \
		"failure-domain.beta.kubernetes.io/zone=${ROUTER_GUARD_ZONE}" \
		--overwrite
}

################################################################################
# router_guard_diagnostics: Record zone labels and router placement
# Only called when router pods have Failed or the post-install verification
# finds a problem.  Prints the worker zone labels, the
# router pods, who last set the zone label (and when), and saves the nodes with
# their managedFields to ${CLUSTER_DIR}/nodes-managedfields.yaml.
################################################################################
function router_guard_diagnostics() {
	log_warning "[router-guard] Router problem detected; recording worker zone labels and router placement"

	echo "--- router-guard: worker zone labels ---"
	router_guard_oc get nodes -l node-role.kubernetes.io/worker \
		-L topology.kubernetes.io/zone -L failure-domain.beta.kubernetes.io/zone || true

	echo "--- router-guard: router pods ---"
	router_guard_oc -n "${ROUTER_GUARD_NAMESPACE}" get pods -l "${ROUTER_GUARD_SELECTOR}" -o wide || true

	echo "--- router-guard: last writer of the zone label (node manager operation time) ---"
	router_guard_oc get nodes -l node-role.kubernetes.io/worker \
		-o json --show-managed-fields 2>/dev/null |
		jq -r '.items[] | .metadata.name as $n | .metadata.managedFields[]?
			| select(.fieldsV1["f:metadata"]?["f:labels"]?["f:topology.kubernetes.io/zone"]? != null)
			| "\($n) \(.manager) \(.operation) \(.time)"' || true

	router_guard_oc get nodes -o yaml --show-managed-fields \
		> "${CLUSTER_DIR}/nodes-managedfields.yaml" 2>/dev/null || true
}

################################################################################
# router_guard_run: Keep the ingress routers on different workers
# The router deployment only has a zone-spread preference.  With every node in
# one zone the scheduler can keep choosing the same worker, and the kubelet
# rejects each extra router for unavailable host ports.  The Deployment then
# creates replacements forever and the ingress operator never becomes stable.
# Every ROUTER_GUARD_INTERVAL seconds this:
#   1. Until it succeeds: when at least two workers have registered, overwrites
#      the zone labels of the second worker with ROUTER_GUARD_ZONE so the
#      zone-spread preference puts the routers on different workers
#   2. Once relabeled: if the relabeled worker is gone, starts again with the
#      new second worker; if something changed its zone label, reapplies it;
#      and records diagnostics (once) if router pods that failed after the
#      relabel are found
# Once as many workers run a router as the deployment has replicas, it logs
# that once and only keeps checking the zone label (step 2, first two actions).
# Repeated failures and label resets are only logged on the first occurrence
# and then every 10th.
# Runs as a background process until SIGTERM/SIGINT.
################################################################################
function router_guard_run() {
	set +e
	local sleep_pid=""
	trap 'kill "${sleep_pid}" 2>/dev/null; exit 0' TERM INT

	local target=""
	local baseline="[]"
	local diagnosed=false
	local placed=false
	local relabel_attempts=0
	local reapply_count=0
	local noisy workers candidate nodes current pods replicas n_running failed out
	local -a worker_arr

	while true; do
		sleep "${ROUTER_GUARD_INTERVAL}" &
		sleep_pid=$!
		wait "${sleep_pid}"
		sleep_pid=""

		if [[ -z "${target}" ]]; then
			workers=$(router_guard_oc get nodes -l node-role.kubernetes.io/worker \
				-o jsonpath='{.items[*].metadata.name}' 2>/dev/null) || continue
			read -r -a worker_arr <<<"${workers}"
			[[ ${#worker_arr[@]} -ge 2 ]] || continue
			candidate="${worker_arr[1]}"

			# Router pods that already Failed are not caused by the new labels
			baseline=$(router_guard_oc -n "${ROUTER_GUARD_NAMESPACE}" get pods -l "${ROUTER_GUARD_SELECTOR}" -o json 2>/dev/null |
				jq -c '[.items[] | select(.status.phase == "Failed") | .metadata.name]' 2>/dev/null)
			baseline="${baseline:-[]}"

			relabel_attempts=$((relabel_attempts + 1))
			noisy=false
			if (( relabel_attempts == 1 || relabel_attempts % 10 == 0 )); then
				noisy=true
				log_info "[router-guard] Found workers: ${worker_arr[*]}. Relabeling ${candidate} (attempt ${relabel_attempts})..."
			fi
			if out=$(router_guard_set_zone "${candidate}" 2>&1); then
				log_success "[router-guard] Relabeled ${candidate} zone labels to ${ROUTER_GUARD_ZONE}"
				target="${candidate}"
				relabel_attempts=0
				reapply_count=0
			elif [[ "${noisy}" == "true" ]]; then
				log_warning "[router-guard] Failed to relabel ${candidate}: ${out}"
			fi
			continue
		fi

		# The relabeled worker may have been replaced, or something (for
		# example the cloud provider) may have reset its label
		if nodes=$(router_guard_oc get nodes -l node-role.kubernetes.io/worker -o json 2>/dev/null); then
			current=$(jq -r --arg t "${target}" '
				[.items[] | select(.metadata.name == $t)]
				| if length == 0 then "<gone>"
				  else (.[0].metadata.labels["topology.kubernetes.io/zone"] // "") end' <<<"${nodes}") || continue
			if [[ "${current}" == "<gone>" ]]; then
				log_warning "[router-guard] ${target} no longer exists; relabeling the new second worker"
				target=""
				placed=false
				continue
			fi
			if [[ "${current}" != "${ROUTER_GUARD_ZONE}" ]]; then
				reapply_count=$((reapply_count + 1))
				noisy=false
				if (( reapply_count == 1 || reapply_count % 10 == 0 )); then
					noisy=true
					log_warning "[router-guard] ${target} zone label is '${current}' (reset #${reapply_count}); reapplying ${ROUTER_GUARD_ZONE}"
				fi
				if ! out=$(router_guard_set_zone "${target}" 2>&1) && [[ "${noisy}" == "true" ]]; then
					log_warning "[router-guard] Failed to reapply the label on ${target}: ${out}"
				fi
			fi
		fi

		if [[ "${placed}" == "true" ]]; then
			continue
		fi

		pods=$(router_guard_oc -n "${ROUTER_GUARD_NAMESPACE}" get pods -l "${ROUTER_GUARD_SELECTOR}" -o json 2>/dev/null) || continue
		replicas=$(router_guard_oc -n "${ROUTER_GUARD_NAMESPACE}" get deployment "${ROUTER_GUARD_DEPLOYMENT}" -o jsonpath='{.spec.replicas}' 2>/dev/null) || continue
		[[ "${replicas}" =~ ^[0-9]+$ ]] || continue

		n_running=$(jq '[.items[] | select(.status.phase == "Running") | .spec.nodeName] | unique | length' <<<"${pods}")
		failed=$(jq --argjson baseline "${baseline}" '
			[.items[]
			 | select(.status.phase == "Failed")
			 | select(.metadata.name as $n | $baseline | index($n) | not)] | length' <<<"${pods}")

		if [[ "${replicas}" -gt 0 && "${n_running}" -ge "${replicas}" ]]; then
			log_success "[router-guard] ${n_running} router(s) running on separate workers"
			placed=true
			continue
		fi

		if [[ "${failed}" -gt 0 && "${diagnosed}" != "true" ]]; then
			router_guard_diagnostics
			diagnosed=true
		fi
	done
}

################################################################################
# start_router_spread_guard: Start router_guard_run in the background
# If USE_ROUTER_SPREAD_GUARD is "true".  Sets: GUARD_PID
################################################################################
function start_router_spread_guard() {
	if [[ "${USE_ROUTER_SPREAD_GUARD}" != "true" ]]; then
		return 0
	fi

	log_info "Starting the ingress router spread guard..."
	router_guard_run &
	GUARD_PID=$!
}

################################################################################
# stop_router_spread_guard: Stop the background guard, if running
# A trap in the guard only runs once its current oc call finishes, so the
# guard's child processes are terminated too; it then exits right away.
# Safe to call multiple times.
################################################################################
function stop_router_spread_guard() {
	if [[ -z "${GUARD_PID}" ]]; then
		return 0
	fi

	kill "${GUARD_PID}" 2>/dev/null || true
	pkill -TERM -P "${GUARD_PID}" 2>/dev/null || true
	wait "${GUARD_PID}" 2>/dev/null || true
	GUARD_PID=""
}

################################################################################
# verify_router_placement: Check the ingress routers after a successful install
# Passes when every router replica is Running and Ready, they are on different
# workers, and the ingress cluster operator is Available and not Degraded.
# Re-checks a few times (ROUTER_VERIFY_ATTEMPTS, ROUTER_VERIFY_INTERVAL) so a
# router that is still settling is not reported.  Failed router pods left over
# from earlier rejections are only noted.  On a problem, logs it and records
# the router diagnostics.  Works whether or not the router spread guard was
# enabled; skipped when oc is not installed.
# Returns: 0 when healthy or skipped, 1 when a problem was found
################################################################################
function verify_router_placement() {
	if ! command_exists oc; then
		log_warning "oc not found; skipping the ingress router verification"
		return 0
	fi
	if [[ ! -f "${CLUSTER_DIR}/auth/kubeconfig" ]]; then
		log_warning "${CLUSTER_DIR}/auth/kubeconfig not found; skipping the ingress router verification"
		return 0
	fi

	log_info "Verifying the ingress routers..."

	local attempt pods replicas placements n_ready failed operator problem
	local -a problems

	for (( attempt = 1; attempt <= ROUTER_VERIFY_ATTEMPTS; attempt++ )); do
		problems=()
		placements=""
		n_ready=0
		failed=0

		if ! pods=$(router_guard_oc -n "${ROUTER_GUARD_NAMESPACE}" get pods -l "${ROUTER_GUARD_SELECTOR}" -o json 2>/dev/null); then
			problems+=("cannot list the router pods")
		elif ! replicas=$(router_guard_oc -n "${ROUTER_GUARD_NAMESPACE}" get deployment "${ROUTER_GUARD_DEPLOYMENT}" -o jsonpath='{.spec.replicas}' 2>/dev/null) ||
			[[ ! "${replicas}" =~ ^[0-9]+$ ]]; then
			problems+=("cannot read the router replica count")
		else
			placements=$(jq -r '
				.items[]
				| select(.status.phase == "Running")
				| select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))
				| "\(.metadata.name) \(.spec.nodeName)"' <<<"${pods}")
			n_ready=$(jq '
				[.items[]
				 | select(.status.phase == "Running")
				 | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))
				 | .spec.nodeName] | unique | length' <<<"${pods}")
			failed=$(jq '[.items[] | select(.status.phase == "Failed")] | length' <<<"${pods}")
			if [[ "${replicas}" -eq 0 || "${n_ready}" -lt "${replicas}" ]]; then
				problems+=("${n_ready} of ${replicas} router(s) are Running and Ready on separate workers")
			fi
		fi

		if operator=$(router_guard_oc get clusteroperator ingress -o json 2>/dev/null); then
			while IFS= read -r problem; do
				problems+=("ingress operator ${problem}")
			done < <(jq -r '
				.status.conditions[]?
				| select((.type == "Available" and .status != "True") or (.type == "Degraded" and .status == "True"))
				| "\(.type)=\(.status) \(.message // "")"' <<<"${operator}")
		else
			problems+=("cannot read the ingress cluster operator")
		fi

		if [[ ${#problems[@]} -eq 0 ]]; then
			break
		fi
		if [[ "${attempt}" -lt "${ROUTER_VERIFY_ATTEMPTS}" ]]; then
			sleep "${ROUTER_VERIFY_INTERVAL}"
		fi
	done

	if [[ ${#problems[@]} -eq 0 ]]; then
		log_success "Ingress routers are healthy: ${n_ready} of ${replicas} router(s) on separate workers"
		sed 's/^/    /' <<<"${placements}"
		if [[ "${failed}" -gt 0 ]]; then
			log_info "Note: ${failed} earlier Failed router pod(s) remain; they do not affect the running routers"
		fi
		return 0
	fi

	for problem in "${problems[@]}"; do
		log_warning "Ingress router problem: ${problem}"
	done
	router_guard_diagnostics
	return 1
}

################################################################################
# run_openshift_install: Execute OpenShift installation workflow
# Orchestrates the complete OpenShift installation process:
#   1. Display installer version
#   2. Generate ignition configs
#   3. Read infraID from metadata.json
#   4. Send metadata to PowerVC controller
#   5. Create manifests
#   6. Verify controller health
#   7. Configure SR-IOV networking (if enabled)
#   8. Configure multipath on master and worker nodes (if enabled)
#   9. Deploy cluster (30-45 minutes), with the router spread guard (if enabled)
#  10. Verify the ingress routers are healthy and on different workers
# Handles manifest and cluster creation failures explicitly
# Creates: Multiple files in ${CLUSTER_DIR} including auth/kubeconfig
################################################################################
function run_openshift_install() {
	log_info "Running openshift-install commands..."

	# Show installer version for troubleshooting
	execute_with_check "OpenShift installer version check" \
		openshift-install version

	# Create ignition configs from install-config.yaml
	execute_with_check "Create ignition configs" \
		openshift-install create ignition-configs --dir="${CLUSTER_DIR}"

	# Extract and display infrastructure ID
	if [[ ! -f "${CLUSTER_DIR}/metadata.json" ]]; then
		die "Expected metadata.json not found: ${CLUSTER_DIR}/metadata.json"
	fi

	local infra_id
	infra_id=$(jq -r .infraID "${CLUSTER_DIR}/metadata.json")
	log_info "Infrastructure ID: ${infra_id}"

	# Send metadata to PowerVC controller for tracking
	execute_with_check "Send metadata to controller" \
		"${POWERVC_TOOL}" \
		send-metadata \
		--createMetadata "${CLUSTER_DIR}/metadata.json" \
		--serverIP "${CONTROLLER_IP}" \
		--shouldDebug true

	# Create Kubernetes manifests
	log_info "Creating manifests..."
	if ! openshift-install create manifests --dir="${CLUSTER_DIR}"; then
		log_error "Failed to create manifests"
		cleanup_metadata
		exit 1
	fi
	log_success "Manifests created"

	# Verify controller is still responsive before long-running operation
	execute_with_check "Controller health check" \
		"${POWERVC_TOOL}" \
		check-alive \
		--serverIP "${CONTROLLER_IP}" \
		--shouldDebug true

	# Testing: Use SR-IOV networking
	configure_sriov "${infra_id}"

	# Optional: Enable multipath on master nodes
	configure_multipath

	# Optional: keep the ingress routers on different workers while installing
	start_router_spread_guard

	# Deploy the OpenShift cluster (this is the longest operation)
	log_info "Creating OpenShift cluster (this may take 30-45 minutes)..."
	if ! openshift-install create cluster --dir="${CLUSTER_DIR}" --log-level=debug; then
		stop_router_spread_guard
		log_error "Cluster creation failed"
		handle_cluster_creation_failure
		exit 1
	fi
	stop_router_spread_guard

	log_success "Cluster created successfully!"

	# Report whether the ingress routers are healthy and on different workers
	verify_router_placement ||
		log_warning "The ingress router verification found problems; see above"
}

################################################################################
# handle_cluster_creation_failure: Recovery workflow for failed installations
# Collects bastion access details if needed and starts watch-create to help
# diagnose the failed installation.
# Steps:
#   1. Prompt for bastion private key path if BASTION_RSA is not set
#   2. Validate that the private key file exists
#   3. Run watch-create, using kubeconfig when available
################################################################################
function handle_cluster_creation_failure() {
	log_warning "Handling cluster creation failure..."

	# Get bastion credentials if not already set
	if [[ ! -v BASTION_RSA ]]; then
		prompt_input "Where is the ssh private key for the bastion" "BASTION_RSA"

		if [[ ! -f "${BASTION_RSA}" ]]; then
			die "SSH key file does not exist: ${BASTION_RSA}"
		fi
	fi

	# Run watch-create to monitor and diagnose the cluster state
	log_info "Starting cluster monitoring..."

	if [[ -f "${CLUSTER_DIR}/auth/kubeconfig" ]]; then
		"${POWERVC_TOOL}" \
			watch-create \
			--cloud "${CLOUD}" \
			--metadata "${CLUSTER_DIR}/metadata.json" \
			--kubeconfig "${CLUSTER_DIR}/auth/kubeconfig" \
			--bastionRsa "${BASTION_RSA}" \
			--baseDomain "${BASEDOMAIN}" \
			--shouldDebug false
	else
		"${POWERVC_TOOL}" \
			watch-create \
			--cloud "${CLOUD}" \
			--metadata "${CLUSTER_DIR}/metadata.json" \
			--bastionRsa "${BASTION_RSA}" \
			--baseDomain "${BASEDOMAIN}" \
			--shouldDebug false
	fi
}

#==============================================================================
# Main Execution
# Orchestrates the complete cluster creation workflow
#==============================================================================

################################################################################
# main: Primary entry point for cluster creation
# Executes the complete workflow in logical phases:
#   Phase 1: Initialization and dependency checks
#   Phase 2: Input collection, connectivity checks, and validation
#   Phase 3: Network and RHCOS discovery
#   Phase 4: Pull secret (when PULLSECRET_FILE is set), controller, and
#            resource verification
#   Phase 5: Bastion creation and DNS verification
#   Phase 6: install-config generation and cluster deployment
# Each phase must complete successfully before proceeding to the next
################################################################################
function main() {
	log_info "Starting OpenShift cluster creation script"
	log_info "Script: ${SCRIPT_NAME}"
	log_info "Working directory: $(pwd)"

	# Phase 1: Initialize and validate prerequisites
	initialize_powervc_tool
	check_required_programs

	# Phase 2: Collect and validate inputs
	collect_environment_variables
	verify_openstack_connectivity
	validate_environment_variables
	validate_cluster_dir_not_exists

	# Phase 3: Get additional information from OpenStack
	get_network_info
	get_rhcos_info

	# Phase 4: Verify resources exist and are accessible
	if [[ -v PULLSECRET_FILE ]]; then
		verify_pullsecret
	fi
	verify_controller
	verify_all_openstack_resources

	# Phase 5: Create infrastructure and deploy cluster
	create_bastion_host
	wait_for_all_dns_entries
	verify_vip_matches_dns

	# Phase 6: Generate configuration and install OpenShift
	create_install_config
	run_openshift_install

	# Success! Display cluster information
	log_success "Cluster creation completed successfully!"
	log_info "Cluster name: ${CLUSTER_NAME}"
	log_info "Base domain: ${BASEDOMAIN}"
	log_info "API VIP: ${VIP_API}"
	log_info "Ingress VIP: ${VIP_INGRESS}"
	log_info "Cluster directory: ${CLUSTER_DIR}"
}

# Run main function
main "$@"

# Made with Bob

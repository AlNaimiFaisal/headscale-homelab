#!/usr/bin/env bash
# Retry launching an OCI Always Free Ampere A1 instance until the region has capacity.
# Stops on success, on an existing instance with the same name, or on any error that is
# not "out of capacity", rate limiting or a network blip.
#
# Required environment (from your own tenancy):
#   OCI_TENANCY   compartment/tenancy OCID      OCI_AD      availability domain name
#   OCI_SUBNET    public subnet OCID            OCI_IMAGE   Oracle Linux aarch64 image OCID
# Optional: NAME (default headscale), OCPUS (1), MEMORY_GB (6), BOOT_GB (100),
#           SSH_KEY_FILE (~/.ssh/id_ed25519.pub)
# Usage: bash launch-retry.sh [interval-seconds] [max-tries]     (macOS: run under caffeinate -i)
set -u
export SUPPRESS_LABEL_WARNING=True PYTHONWARNINGS=ignore
INTERVAL=${1:-300}
MAX=${2:-288}                      # 288 x 5 min = 24 h
: "${OCI_TENANCY:?set OCI_TENANCY}" "${OCI_AD:?set OCI_AD}" "${OCI_SUBNET:?set OCI_SUBNET}" "${OCI_IMAGE:?set OCI_IMAGE}"
NAME=${NAME:-headscale} OCPUS=${OCPUS:-1} MEMORY_GB=${MEMORY_GB:-6} BOOT_GB=${BOOT_GB:-100}
SSH_KEY_FILE=${SSH_KEY_FILE:-$HOME/.ssh/id_ed25519.pub}

for i in $(seq 1 "$MAX"); do
  # never create a second instance
  existing=$(oci compute instance list -c "$OCI_TENANCY" --display-name "$NAME" \
    --query 'data[?"lifecycle-state"!=`TERMINATED`].id | [0]' --raw-output 2>/dev/null)
  if [ -n "$existing" ] && [ "$existing" != "None" ] && [ "$existing" != "null" ]; then
    echo "$(date '+%F %T') instance already exists: $existing"; ID=$existing; break
  fi

  out=$(oci compute instance launch -c "$OCI_TENANCY" --availability-domain "$OCI_AD" \
    --display-name "$NAME" --shape VM.Standard.A1.Flex \
    --shape-config "{\"ocpus\":$OCPUS,\"memoryInGBs\":$MEMORY_GB}" \
    --image-id "$OCI_IMAGE" --boot-volume-size-in-gbs "$BOOT_GB" \
    --subnet-id "$OCI_SUBNET" --assign-public-ip true \
    --ssh-authorized-keys-file "$SSH_KEY_FILE" \
    --query 'data.id' --raw-output 2>&1)
  rc=$?
  if [ $rc -eq 0 ] && [[ "$out" == ocid1.instance.* ]]; then
    ID=$out; echo "$(date '+%F %T') try $i: LAUNCHED $ID"; break
  fi
  if grep -qiE 'out of (host )?capacity|TooManyRequests|InternalError|ServiceUnavailable|[Cc]onnection|[Tt]imed? ?out|NameResolution|Max retries|RequestException|SSLError|nodename nor servname' <<<"$out"; then
    echo "$(date '+%F %T') try $i/$MAX: no capacity or network error, retrying in ${INTERVAL}s"
    sleep "$INTERVAL"; continue
  fi
  echo "$(date '+%F %T') try $i: unexpected error, stopping:"; echo "$out"; exit 1
done

[ -z "${ID:-}" ] && { echo "gave up after $MAX tries"; exit 2; }
IP=$(oci compute instance list-vnics --instance-id "$ID" --query 'data[0]."public-ip"' --raw-output 2>/dev/null)
echo "launched id=$ID public_ip=$IP"

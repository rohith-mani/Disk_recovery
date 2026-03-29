#!/usr/bin/env bash
# Export SIG image versions to wasdgames blob, then delete gallery versions.
set -euo pipefail

SUB="b8c8cc7d-a7ad-4620-9dcc-2a6373903689"
RG="dev"
STG="wasdgames"
CONTAINER="sig-vhd-exports"
GALLERY="WASD_Cloud"
IMAGE="1080p_sunshine_test_mannual"
LOCATION="centralindia"

log() { echo "[$(date -Iseconds)] $*"; }

log "Fetching storage account key for $STG (used for blob API; key auth avoids Blob Data RBAC) ..."
STG_KEY=$(az storage account keys list -g "$RG" -n "$STG" --subscription "$SUB" --query '[0].value' -o tsv)

az storage container create \
  --name "$CONTAINER" \
  --account-name "$STG" \
  --auth-mode key \
  --account-key "$STG_KEY" \
  --subscription "$SUB" 2>/dev/null || log "Container already exists or create returned non-zero; continuing"

EXPIRY=$(date -u -v+7d '+%Y-%m-%dT%H:%M:%SZ')
CONTAINER_SAS=$(az storage container generate-sas \
  --name "$CONTAINER" \
  --account-name "$STG" \
  --account-key "$STG_KEY" \
  --permissions racwdl \
  --expiry "$EXPIRY" \
  --https-only \
  --auth-mode key \
  --subscription "$SUB" \
  -o tsv)

AZCOPY="$(command -v azcopy)"
if [ -z "$AZCOPY" ]; then
  log "azcopy not found; install with: brew install azcopy"
  exit 1
fi

export_one() {
  local v="$1"
  local GALLERY_REF="/subscriptions/${SUB}/resourceGroups/${RG}/providers/Microsoft.Compute/galleries/${GALLERY}/images/${IMAGE}/versions/${v}"
  local DISK="sigexport-$(echo "$v" | tr . -)"
  local BLOB="1080p_sunshine_test_mannual-${v}.vhd"

  log "Creating managed disk from gallery version $v ..."
  az disk create -g "$RG" -n "$DISK" \
    --gallery-image-reference "$GALLERY_REF" \
    --location "$LOCATION" \
    --sku Standard_LRS \
    --security-type TrustedLaunch \
    --hyper-v-generation V2 \
    --subscription "$SUB"

  log "Granting read SAS on $DISK (7d) ..."
  SAS=$(az disk grant-access -g "$RG" -n "$DISK" \
    --access-level Read \
    --duration-in-seconds 604800 \
    --subscription "$SUB" \
    --query accessSAS -o tsv)

  DEST="https://${STG}.blob.core.windows.net/${CONTAINER}/${BLOB}?${CONTAINER_SAS}"
  log "AzCopy managed disk -> page blob $BLOB (127 GiB; may take 20–60+ min) ..."
  if ! "$AZCOPY" copy "$SAS" "$DEST" --blob-type=PageBlob --overwrite=true --check-length=false; then
    log "AzCopy failed for $BLOB"
    exit 1
  fi

  log "Revoke SAS and delete temp disk $DISK"
  az disk revoke-access -g "$RG" -n "$DISK" --subscription "$SUB" 2>/dev/null || true
  az disk delete -g "$RG" -n "$DISK" --subscription "$SUB" --yes --no-wait false
}

for v in 0.0.1 0.0.2 0.0.3 0.0.4; do
  export_one "$v"
done

log "All exports finished. Listing blobs:"
az storage blob list --account-name "$STG" --container-name "$CONTAINER" \
  --auth-mode key --account-key "$STG_KEY" --subscription "$SUB" -o table

for v in 0.0.1 0.0.2 0.0.3 0.0.4; do
  log "Deleting gallery image version $v ..."
  az sig image-version delete -g "$RG" -r "$GALLERY" -i "$IMAGE" -e "$v" \
    --subscription "$SUB" --no-wait false
done

log "Done. VHDs are in https://${STG}.blob.core.windows.net/${CONTAINER}/"

# Azure: SIG / gallery image → VHD in blob → managed disk → VM (Trusted Launch)

This document matches what we ran for subscription **Microsoft Azure Sponsorship**, gallery **`WASD_Cloud`** / image **`1080p_sunshine_test_mannual`**, storage account **`wasdgames`**, container **`sig-vhd-exports`**.

Replace placeholders: `{SUB}`, `{RG}`, `{LOC}`, `{STG}`, `{CONTAINER}`, `{GALLERY}`, `{IMAGE}`, `{VERSION}`, `{DISK}`, `{BLOB}`.

---

## Prerequisites

- Azure CLI logged in (`az login`), correct subscription (`az account set --subscription {SUB}`).
- Permissions: create disks/VMs/RGs, read storage keys (or Storage Blob Data roles if you use OAuth instead of keys).
- **AzCopy v10** for reliable managed-disk → blob copies (`brew install azcopy` on macOS).

---

## Specialized + Trusted Launch + Gen2 (keep these aligned)

This flow assumed a **Windows specialized** disk (not generalized with sysprep). To get **equivalent behavior** after blob → disk → VM (or when you **republish** to a new Shared Image Gallery image), keep the same three pillars:

| Piece | What to use |
|--------|-------------|
| **Specialized** | Treat the disk as a **specialized** OS image: same machine-identity caveats as before (clone VMs from one golden disk). When creating a **new** SIG image version from a snapshot/disk, use the **specialized** publishing path if that matches your workflow. |
| **Trusted Launch** | **`TrustedLaunch`** on **managed disk** (`--security-type TrustedLaunch`), **VM** (`--security-type TrustedLaunch`, secure boot / vTPM as needed), and when **defining/publishing** a gallery image. |
| **Gen 2** | **`--hyper-v-generation V2`** on disk import from blob; **Hyper-V generation V2** on the **image definition** / version when you recreate a SIG image. |

If one of these **doesn’t match** the original (e.g. Gen1 vs Gen2, or Standard vs Trusted Launch), **boot or deployment can differ** from how the old gallery image behaved.

---

## 1) Export each gallery version to a page blob (VHD)

### Why this shape

- Gallery versions bill like **managed snapshot** storage; exporting gives you a **portable VHD** in your storage account.
- **Trusted Launch / Gen2** images require **`--security-type TrustedLaunch`** and **`--hyper-v-generation V2`** when creating a temporary disk from the gallery.
- Disk SAS field from `az disk grant-access` is **`accessSAS`** (capital `SAS`). `--query accessSas` often returns **empty** and breaks copies.

### Storage authentication

- **`az storage blob copy start`** with `--auth-mode login` failed here without **Storage Blob Data** RBAC.
- Using **`--auth-mode key`** + account key worked.

### Copy managed disk → blob

**AzCopy** is used because `az storage blob copy start` with a disk SAS failed with *“source request body … exceeds 4MB”* (platform limitation for that path). AzCopy service-to-service copy worked.

**Destination** must be a **page blob** (`.vhd` OS disks).

### Example: one version end-to-end (CLI)

```bash
SUB="{SUB}"
RG="dev"
STG="wasdgames"
CONTAINER="sig-vhd-exports"
LOC="centralindia"
GALLERY="WASD_Cloud"
IMAGE="1080p_sunshine_test_mannual"
VERSION="0.0.4"
DISK="sigexport-$(echo "$VERSION" | tr . -)"
BLOB="${IMAGE}-${VERSION}.vhd"

STG_KEY=$(az storage account keys list -g "$RG" -n "$STG" --subscription "$SUB" --query '[0].value' -o tsv)

az storage container create \
  --name "$CONTAINER" --account-name "$STG" \
  --auth-mode key --account-key "$STG_KEY" --subscription "$SUB" || true

EXPIRY=$(date -u -v+7d '+%Y-%m-%dT%H:%M:%SZ')   # macOS; on Linux use `date -d '+7 days' -u +%Y-%m-%dT%H:%M:%SZ`
CONTAINER_SAS=$(az storage container generate-sas \
  --name "$CONTAINER" --account-name "$STG" --account-key "$STG_KEY" \
  --permissions racwdl --expiry "$EXPIRY" --https-only --auth-mode key \
  --subscription "$SUB" -o tsv)

GALLERY_REF="/subscriptions/${SUB}/resourceGroups/${RG}/providers/Microsoft.Compute/galleries/${GALLERY}/images/${IMAGE}/versions/${VERSION}"

az disk create -g "$RG" -n "$DISK" \
  --gallery-image-reference "$GALLERY_REF" \
  --location "$LOC" --sku Standard_LRS \
  --security-type TrustedLaunch --hyper-v-generation V2 \
  --subscription "$SUB"

DISK_SAS=$(az disk grant-access -g "$RG" -n "$DISK" \
  --access-level Read --duration-in-seconds 604800 \
  --subscription "$SUB" --query accessSAS -o tsv)

DEST="https://${STG}.blob.core.windows.net/${CONTAINER}/${BLOB}?${CONTAINER_SAS}"
azcopy copy "$DISK_SAS" "$DEST" --blob-type=PageBlob --overwrite=true --check-length=false

az disk revoke-access -g "$RG" -n "$DISK" --subscription "$SUB" || true
az disk delete -g "$RG" -n "$DISK" --subscription "$SUB" --yes
```

### REST (equivalent ideas)

- **Disk from gallery**: `PUT` managed disk with `creationData.createOption` = `FromImage` and `galleryImageReference.id` pointing at the image version; set `securityProfile.securityType` = `TrustedLaunch`, `hyperVGeneration` = `V2`.  
  API: [Disks - Create Or Update](https://learn.microsoft.com/rest/api/compute/disks/create-or-update).
- **Read SAS on disk**: `POST`  
  `https://management.azure.com/subscriptions/{sub}/resourceGroups/{rg}/providers/Microsoft.Compute/disks/{diskName}/beginGetAccess?api-version=2024-03-02`  
  Body: `{ "access": "Read", "durationInSeconds": 604800 }`  
  Response includes **`accessSAS`** (use that string as the copy source URL for AzCopy).
- **Revoke**: `POST` `.../disks/{name}/revokeAccess`.

---

## 2) Create a managed disk **from** the VHD in blob (recover / import)

### Critical rule

**Do not** put a **SAS** on `sourceUri` for import. Azure returns:

`A disk or snapshot cannot be imported from a SAS URI for a blob.`

Use:

- **Plain** blob HTTPS URL (no query string), and  
- **`--source-storage-account-id`** = resource ID of the storage account that holds the blob.

Your subscription identity must be allowed to perform the import (same sub + typical Owner/Contributor paths work).

### CLI

```bash
SUB="{SUB}"
RG_NEW="rg-my-recovery"
LOC="centralindia"
STG="wasdgames"
STG_RG="dev"
CONTAINER="sig-vhd-exports"
BLOB="1080p_sunshine_test_mannual-0.0.4.vhd"

az group create -n "$RG_NEW" -l "$LOC" --subscription "$SUB"

STG_ID=$(az storage account show -g "$STG_RG" -n "$STG" --subscription "$SUB" --query id -o tsv)
SOURCE="https://${STG}.blob.core.windows.net/${CONTAINER}/${BLOB}"

az disk create \
  -g "$RG_NEW" -n "disk-recovered-from-vhd" \
  --source "$SOURCE" \
  --source-storage-account-id "$STG_ID" \
  --location "$LOC" \
  --sku Standard_LRS \
  --os-type Windows \
  --hyper-v-generation V2 \
  --security-type TrustedLaunch \
  --subscription "$SUB"
```

`provisioningState` should become **Succeeded**; `creationData.createOption` will show **`Import`**.

### REST

`PUT`  
`https://management.azure.com/subscriptions/{sub}/resourceGroups/{rg}/providers/Microsoft.Compute/disks/{diskName}?api-version=2024-03-02`

Body (minimal shape):

```json
{
  "location": "centralindia",
  "properties": {
    "creationData": {
      "createOption": "Import",
      "sourceUri": "https://{stg}.blob.core.windows.net/{container}/{blob}.vhd",
      "storageAccountId": "/subscriptions/{sub}/resourceGroups/{stgRg}/providers/Microsoft.Storage/storageAccounts/{stg}"
    },
    "osType": "Windows",
    "hyperVGeneration": "V2",
    "securityProfile": { "securityType": "TrustedLaunch" }
  },
  "sku": { "name": "Standard_LRS" }
}
```

---

## 3) Boot a Windows VM from that disk (specialized image)

The **Windows user/password** are whatever was already on the disk; `az vm create` does not mint a new local admin for an attached OS disk.

### CLI (example: GPU NCasT4_v3 + RDP)

```bash
SUB="{SUB}"
RG_NEW="rg-my-recovery"
VM="vm-from-vhd"

az vm create \
  -g "$RG_NEW" -n "$VM" \
  --attach-os-disk disk-recovered-from-vhd \
  --os-type windows \
  --location centralindia \
  --size Standard_NC4as_T4_v3 \
  --security-type TrustedLaunch \
  --enable-secure-boot true \
  --enable-vtpm true \
  --public-ip-sku Standard \
  --nsg-rule RDP \
  --subscription "$SUB"
```

Then RDP to the shown **public IP** with your **existing** Windows credentials.

### Delete VM but keep disk

Default attach often uses **detach** on VM delete so the disk remains; confirm `storageProfile.osDisk.deleteOption` if you rely on this.

---

## 4) Cleanup we used

```bash
az vm delete -g "{RG}" -n "{VM}" --subscription "{SUB}" --yes
# Wait until VM is gone, then remove NIC, public IP, NSG, VNet (subnet name may be *Subnet, not default).

az group delete -n "{RG}" --subscription "{SUB}" --yes
```

---

## 5) Laptop download / upload (offline copy)

### Download the VHD to your laptop

Use **AzCopy** (or Storage Explorer) with a **read** SAS on the blob, or Azure AD if configured.

```bash
# Example: blob read SAS appended to SOURCE_URL, local folder ./vhds
azcopy copy "https://{stg}.blob.core.windows.net/{container}/{blob}.vhd?{READ_SAS}" "./vhds/{blob}.vhd"
```

You get a local **`.vhd`** file (~127 GiB provisioned size; sparse copies may be smaller on disk depending on tooling and filesystem).

### Upload from laptop back to Azure (important)

OS VHDs for Azure must be stored as **page blobs**, not block blobs.

| Tool | What to select |
|------|----------------|
| **AzCopy** (recommended) | `azcopy copy "./vhds/foo.vhd" "https://{account}.blob.core.windows.net/{container}/foo.vhd?{WRITE_SAS}" --blob-type=PageBlob` |
| **Azure Storage Explorer** | Upload → advanced / blob type → **Page blob** (wording varies by version; avoid default if it creates a **block** blob). |
| **Azure portal “Upload”** | Often defaults to **block blob** — **not suitable** for classic OS VHD import. Prefer AzCopy or Storage Explorer with **page blob**. |
| **`az storage blob upload`** | Use `--blob-type page` (and suitable auth). |

**Permissions on destination SAS**: at least **create + write** for the blob (and **read** if you verify). Container-level SAS with `racwdl` is typical for AzCopy uploads.

**Region / account**: Put the VHD in the same region you plan to create the disk/VM if possible (faster import, simpler compliance).

After upload, repeat **section 2** import using the **HTTPS blob URL without SAS** + **`storageAccountId`**.

---

## 6) Scripted export (local copy in this folder)

`export-sig-vhds.sh` automates export for versions `0.0.1`–`0.0.4` and deletes gallery versions after export. Adjust variables at the top before reusing. **`az sig image-version delete`** in current CLI does **not** take `--yes`; the script uses `--no-wait false` only.

---

## Quick troubleshooting

| Symptom | Likely cause |
|--------|----------------|
| Empty disk SAS in scripts | Use `--query accessSAS`, not `accessSas`. |
| Blob copy / RBAC errors with `login` auth | Use storage **account key** or assign **Storage Blob Data Contributor** and keep `--auth-mode login`. |
| `CannotVerifyCopySource` / 4MB body (CLI blob copy) | Use **AzCopy** for disk SAS → page blob. |
| `cannot be imported from a SAS URI` | Import `sourceUri` must have **no** `?sig=`; pass **`storageAccountId`**. |
| `SecurityType as TrustedLaunch` on disk from gallery | Add `--security-type TrustedLaunch --hyper-v-generation V2` when creating disk from gallery. |

---

## References (Microsoft)

- [Export managed disks to VHD / storage](https://learn.microsoft.com/azure/virtual-machines/disks-export-vhds)  
- [Create managed disk from VHD (import)](https://learn.microsoft.com/azure/virtual-machines/scripts/virtual-machines-windows-cli-sample-create-managed-disk-from-vhd)  
- [AzCopy copy](https://learn.microsoft.com/azure/storage/common/storage-use-azcopy-blobs-copy)  
- [Trusted Launch](https://learn.microsoft.com/azure/virtual-machines/trusted-launch)

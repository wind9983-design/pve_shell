#!/usr/bin/env bash
set -euo pipefail

SCRIPT_NAME="$(basename "$0")"

VMID=""
VM_NAME=""
DISK_STORAGE=""
ISO_STORAGE="local"
TPM_STORAGE=""
WINDOWS_ISO=""
VIRTIO_ISO=""
DISK_SIZE="64G"
MEMORY_MB="8192"
CORES="4"
SOCKETS="1"
CPU_TYPE="host"
BRIDGE="vmbr0"
ADMIN_USER="admin"
ADMIN_PASSWORD=""
FULL_NAME="PVE User"
ORGANIZATION="PVE"
COMPUTER_NAME=""
TIME_ZONE="UTC"
INPUT_LOCALE="en-US"
SYSTEM_LOCALE="en-US"
UI_LANGUAGE="en-US"
USER_LOCALE="en-US"
IMAGE_INDEX=""
IMAGE_NAME=""
PRODUCT_KEY=""
ISO_NAME=""
START_VM="1"
FORCE="0"
GENERATED_PASSWORD="0"
NET_MODEL="virtio"

usage() {
  cat <<'EOF'
Usage:
  pve9-auto-install-windows.sh [options]

Required:
  --vmid <id>                    Proxmox VMID
  --disk-storage <storage>       Storage for VM disks, EFI disk and TPM state
  --windows-iso <volid>          Windows ISO volume ID, e.g. local:iso/Win11.iso
  --image-index <n>              Windows image index inside install.wim/esd
    or
  --image-name <name>            Windows image name inside install.wim/esd

Optional:
  --name <name>                  VM name, default: win-<vmid>
  --iso-storage <storage>        File-based storage for generated answer ISO, default: local
  --virtio-iso <volid>           VirtIO ISO volume ID, used for post-install driver/tools setup
  --disk-size <size>             System disk size, default: 64G
  --memory <mb>                  Memory in MB, default: 8192
  --cores <n>                    CPU cores, default: 4
  --sockets <n>                  CPU sockets, default: 1
  --cpu <type>                   qm CPU type, default: host
  --bridge <name>                Bridge for net0, default: vmbr0
  --admin-user <name>            Local admin account, default: admin
  --admin-password <password>    Local admin password, default: random
  --computer-name <name>         Windows computer name, default: WIN-<vmid>
  --full-name <name>             Windows registered owner, default: PVE User
  --organization <name>          Windows registered organization, default: PVE
  --time-zone <name>             Windows time zone, default: UTC
  --ui-language <name>           UI language, default: en-US
  --input-locale <name>          Input locale, default: en-US
  --system-locale <name>         System locale, default: en-US
  --user-locale <name>           User locale, default: en-US
  --product-key <key>            Optional Windows product key
  --iso-name <filename>          Generated answer ISO filename
  --no-start                     Create VM but do not start it
  --force                        Overwrite generated answer ISO if it already exists
  --help                         Show this help

Examples:
  ./pve9-auto-install-windows.sh \
    --vmid 200 \
    --name win11-lab \
    --disk-storage local-lvm \
    --iso-storage local \
    --windows-iso local:iso/Win11_24H2_Chinese_Simplified_x64.iso \
    --virtio-iso local:iso/virtio-win.iso \
    --image-index 6 \
    --bridge vmbr0 \
    --time-zone "Taipei Standard Time"
EOF
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

random_password() {
  od -An -tx1 -N12 /dev/urandom | tr -d ' \n'
}

xml_escape() {
  local value="$1"
  value="${value//&/&amp;}"
  value="${value//</&lt;}"
  value="${value//>/&gt;}"
  value="${value//\"/&quot;}"
  value="${value//\'/&apos;}"
  printf '%s' "$value"
}

sanitize_filename() {
  local value="$1"
  value="${value//[^A-Za-z0-9._-]/-}"
  printf '%s' "$value"
}

sanitize_computer_name() {
  local value="$1"
  value="${value//[^A-Za-z0-9-]/-}"
  value="${value#-}"
  value="${value%-}"
  if [[ -z "$value" ]]; then
    value="WINHOST"
  fi
  printf '%.15s' "$value"
}

check_account_name() {
  local value="$1"
  [[ "$value" =~ [/\[\]:\|\<\>\+=;,?\*%@\\] ]] && \
    die "Invalid admin user name: $value"
}

find_iso_builder() {
  if command -v genisoimage >/dev/null 2>&1; then
    ISO_BUILDER=(genisoimage)
    return
  fi
  if command -v mkisofs >/dev/null 2>&1; then
    ISO_BUILDER=(mkisofs)
    return
  fi
  if command -v xorriso >/dev/null 2>&1; then
    ISO_BUILDER=(xorriso -as mkisofs)
    return
  fi
  die "Need one of: genisoimage, mkisofs, xorriso"
}

storage_block() {
  local storage="$1"
  awk -v storage="$storage" '
    /^[[:space:]]*#/ { next }
    /^[^[:space:]]/ { in_block = ($2 == storage) }
    in_block { print }
  ' /etc/pve/storage.cfg
}

resolve_iso_output_dir() {
  local storage="$1"
  local block
  local path
  local content
  local content_dirs
  local iso_rel="template/iso"

  block="$(storage_block "$storage")"
  [[ -n "$block" ]] || die "Storage '$storage' was not found in /etc/pve/storage.cfg"

  path="$(awk '/^[[:space:]]+path[[:space:]]+/ { print $2; exit }' <<<"$block")"
  [[ -n "$path" ]] || die "Storage '$storage' is not file-based or has no path property"

  content="$(awk '/^[[:space:]]+content[[:space:]]+/ { print $2; exit }' <<<"$block")"
  [[ ",$content," == *",iso,"* ]] || die "Storage '$storage' does not allow iso content"

  content_dirs="$(awk '
    /^[[:space:]]+content-dirs[[:space:]]+/ {
      sub(/^[[:space:]]+content-dirs[[:space:]]+/, "", $0)
      print
      exit
    }
  ' <<<"$block")"

  if [[ -n "$content_dirs" ]]; then
    local mapping
    IFS=',' read -r -a mappings <<<"$content_dirs"
    for mapping in "${mappings[@]}"; do
      mapping="$(trim "$mapping")"
      if [[ "$mapping" == iso=* ]]; then
        iso_rel="${mapping#iso=}"
        break
      fi
    done
  fi

  printf '%s/%s\n' "${path%/}" "${iso_rel#/}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --vmid)
      VMID="${2:-}"
      shift 2
      ;;
    --name)
      VM_NAME="${2:-}"
      shift 2
      ;;
    --disk-storage)
      DISK_STORAGE="${2:-}"
      shift 2
      ;;
    --iso-storage)
      ISO_STORAGE="${2:-}"
      shift 2
      ;;
    --virtio-iso)
      VIRTIO_ISO="${2:-}"
      shift 2
      ;;
    --windows-iso)
      WINDOWS_ISO="${2:-}"
      shift 2
      ;;
    --disk-size)
      DISK_SIZE="${2:-}"
      shift 2
      ;;
    --memory)
      MEMORY_MB="${2:-}"
      shift 2
      ;;
    --cores)
      CORES="${2:-}"
      shift 2
      ;;
    --sockets)
      SOCKETS="${2:-}"
      shift 2
      ;;
    --cpu)
      CPU_TYPE="${2:-}"
      shift 2
      ;;
    --bridge)
      BRIDGE="${2:-}"
      shift 2
      ;;
    --admin-user)
      ADMIN_USER="${2:-}"
      shift 2
      ;;
    --admin-password)
      ADMIN_PASSWORD="${2:-}"
      shift 2
      ;;
    --computer-name)
      COMPUTER_NAME="${2:-}"
      shift 2
      ;;
    --full-name)
      FULL_NAME="${2:-}"
      shift 2
      ;;
    --organization)
      ORGANIZATION="${2:-}"
      shift 2
      ;;
    --time-zone)
      TIME_ZONE="${2:-}"
      shift 2
      ;;
    --ui-language)
      UI_LANGUAGE="${2:-}"
      shift 2
      ;;
    --input-locale)
      INPUT_LOCALE="${2:-}"
      shift 2
      ;;
    --system-locale)
      SYSTEM_LOCALE="${2:-}"
      shift 2
      ;;
    --user-locale)
      USER_LOCALE="${2:-}"
      shift 2
      ;;
    --image-index)
      IMAGE_INDEX="${2:-}"
      shift 2
      ;;
    --image-name)
      IMAGE_NAME="${2:-}"
      shift 2
      ;;
    --product-key)
      PRODUCT_KEY="${2:-}"
      shift 2
      ;;
    --iso-name)
      ISO_NAME="${2:-}"
      shift 2
      ;;
    --no-start)
      START_VM="0"
      shift
      ;;
    --force)
      FORCE="1"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1"
      ;;
  esac
done

[[ -n "$VMID" ]] || die "--vmid is required"
[[ -n "$DISK_STORAGE" ]] || die "--disk-storage is required"
[[ -n "$WINDOWS_ISO" ]] || die "--windows-iso is required"
[[ -n "$IMAGE_INDEX" || -n "$IMAGE_NAME" ]] || die "--image-index or --image-name is required"
[[ -z "$IMAGE_INDEX" || -z "$IMAGE_NAME" ]] || die "Use either --image-index or --image-name, not both"

check_account_name "$ADMIN_USER"

if [[ -z "$ADMIN_PASSWORD" ]]; then
  ADMIN_PASSWORD="$(random_password)"
  GENERATED_PASSWORD="1"
fi

if [[ -z "$VM_NAME" ]]; then
  VM_NAME="win-${VMID}"
fi

if [[ -z "$COMPUTER_NAME" ]]; then
  COMPUTER_NAME="WIN-${VMID}"
fi

COMPUTER_NAME="$(sanitize_computer_name "$COMPUTER_NAME")"
TPM_STORAGE="${TPM_STORAGE:-$DISK_STORAGE}"

if [[ -z "$ISO_NAME" ]]; then
  ISO_NAME="$(sanitize_filename "vm-${VMID}-autounattend.iso")"
fi

need_cmd qm
need_cmd pvesm
find_iso_builder

WINDOWS_ISO_PATH="$(pvesm path "$WINDOWS_ISO" 2>/dev/null || true)"
[[ -f "$WINDOWS_ISO_PATH" ]] || die "Windows ISO volume not found: $WINDOWS_ISO"

if [[ -n "$VIRTIO_ISO" ]]; then
  VIRTIO_ISO_PATH="$(pvesm path "$VIRTIO_ISO" 2>/dev/null || true)"
  [[ -f "$VIRTIO_ISO_PATH" ]] || die "VirtIO ISO volume not found: $VIRTIO_ISO"
else
  NET_MODEL="e1000"
fi

ISO_OUTPUT_DIR="$(resolve_iso_output_dir "$ISO_STORAGE")"
mkdir -p "$ISO_OUTPUT_DIR"

ANSWER_ISO_PATH="${ISO_OUTPUT_DIR%/}/${ISO_NAME}"
ANSWER_ISO_VOLID="${ISO_STORAGE}:iso/${ISO_NAME}"

if [[ -f "$ANSWER_ISO_PATH" && "$FORCE" != "1" ]]; then
  die "Answer ISO already exists: $ANSWER_ISO_PATH (use --force to overwrite)"
fi

if qm status "$VMID" >/dev/null 2>&1; then
  die "VMID $VMID already exists"
fi

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

mkdir -p "$TMP_DIR/iso"

IMAGE_METADATA=""
if [[ -n "$IMAGE_INDEX" ]]; then
  IMAGE_METADATA="$(cat <<EOF
            <InstallFrom>
                <MetaData wcm:action="add">
                    <Key>/IMAGE/INDEX</Key>
                    <Value>$(xml_escape "$IMAGE_INDEX")</Value>
                </MetaData>
            </InstallFrom>
EOF
)"
else
  IMAGE_METADATA="$(cat <<EOF
            <InstallFrom>
                <MetaData wcm:action="add">
                    <Key>/IMAGE/NAME</Key>
                    <Value>$(xml_escape "$IMAGE_NAME")</Value>
                </MetaData>
            </InstallFrom>
EOF
)"
fi

PRODUCT_KEY_BLOCK=""
if [[ -n "$PRODUCT_KEY" ]]; then
  PRODUCT_KEY_BLOCK="$(cat <<EOF
            <ProductKey>
                <Key>$(xml_escape "$PRODUCT_KEY")</Key>
                <WillShowUI>Never</WillShowUI>
            </ProductKey>
EOF
)"
fi

cat >"$TMP_DIR/iso/Autounattend.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
    <settings pass="windowsPE">
        <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <SetupUILanguage>
                <UILanguage>$(xml_escape "$UI_LANGUAGE")</UILanguage>
            </SetupUILanguage>
            <InputLocale>$(xml_escape "$INPUT_LOCALE")</InputLocale>
            <SystemLocale>$(xml_escape "$SYSTEM_LOCALE")</SystemLocale>
            <UILanguage>$(xml_escape "$UI_LANGUAGE")</UILanguage>
            <UserLocale>$(xml_escape "$USER_LOCALE")</UserLocale>
        </component>
        <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <DiskConfiguration>
                <Disk wcm:action="add">
                    <DiskID>0</DiskID>
                    <WillWipeDisk>true</WillWipeDisk>
                    <CreatePartitions>
                        <CreatePartition wcm:action="add">
                            <Order>1</Order>
                            <Type>EFI</Type>
                            <Size>100</Size>
                        </CreatePartition>
                        <CreatePartition wcm:action="add">
                            <Order>2</Order>
                            <Type>MSR</Type>
                            <Size>16</Size>
                        </CreatePartition>
                        <CreatePartition wcm:action="add">
                            <Order>3</Order>
                            <Type>Primary</Type>
                            <Extend>true</Extend>
                        </CreatePartition>
                    </CreatePartitions>
                    <ModifyPartitions>
                        <ModifyPartition wcm:action="add">
                            <Order>1</Order>
                            <PartitionID>1</PartitionID>
                            <Label>System</Label>
                            <Format>FAT32</Format>
                        </ModifyPartition>
                        <ModifyPartition wcm:action="add">
                            <Order>2</Order>
                            <PartitionID>3</PartitionID>
                            <Label>Windows</Label>
                            <Letter>C</Letter>
                            <Format>NTFS</Format>
                        </ModifyPartition>
                    </ModifyPartitions>
                </Disk>
                <WillShowUI>OnError</WillShowUI>
            </DiskConfiguration>
            <ImageInstall>
                <OSImage>
$IMAGE_METADATA
                    <InstallTo>
                        <DiskID>0</DiskID>
                        <PartitionID>3</PartitionID>
                    </InstallTo>
                    <WillShowUI>OnError</WillShowUI>
                </OSImage>
            </ImageInstall>
            <UserData>
                <AcceptEula>true</AcceptEula>
                <FullName>$(xml_escape "$FULL_NAME")</FullName>
                <Organization>$(xml_escape "$ORGANIZATION")</Organization>
$PRODUCT_KEY_BLOCK
            </UserData>
        </component>
    </settings>

    <settings pass="specialize">
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <ComputerName>$(xml_escape "$COMPUTER_NAME")</ComputerName>
            <RegisteredOwner>$(xml_escape "$FULL_NAME")</RegisteredOwner>
            <RegisteredOrganization>$(xml_escape "$ORGANIZATION")</RegisteredOrganization>
            <TimeZone>$(xml_escape "$TIME_ZONE")</TimeZone>
        </component>
    </settings>

    <settings pass="oobeSystem">
        <component name="Microsoft-Windows-International-Core" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <InputLocale>$(xml_escape "$INPUT_LOCALE")</InputLocale>
            <SystemLocale>$(xml_escape "$SYSTEM_LOCALE")</SystemLocale>
            <UILanguage>$(xml_escape "$UI_LANGUAGE")</UILanguage>
            <UserLocale>$(xml_escape "$USER_LOCALE")</UserLocale>
        </component>
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <AutoLogon>
                <Enabled>true</Enabled>
                <LogonCount>1</LogonCount>
                <Username>$(xml_escape "$ADMIN_USER")</Username>
                <Password>
                    <Value>$(xml_escape "$ADMIN_PASSWORD")</Value>
                    <PlainText>true</PlainText>
                </Password>
            </AutoLogon>
            <OOBE>
                <HideEULAPage>true</HideEULAPage>
                <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
                <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
                <ProtectYourPC>3</ProtectYourPC>
            </OOBE>
            <UserAccounts>
                <LocalAccounts>
                    <LocalAccount wcm:action="add">
                        <Name>$(xml_escape "$ADMIN_USER")</Name>
                        <DisplayName>$(xml_escape "$ADMIN_USER")</DisplayName>
                        <Group>Administrators</Group>
                        <Password>
                            <Value>$(xml_escape "$ADMIN_PASSWORD")</Value>
                            <PlainText>true</PlainText>
                        </Password>
                    </LocalAccount>
                </LocalAccounts>
            </UserAccounts>
            <FirstLogonCommands>
                <SynchronousCommand wcm:action="add">
                    <Order>1</Order>
                    <Description>PVE post-install</Description>
                    <CommandLine>cmd /c for %i in (D E F G H I J K L M N O P Q R S T U V W X Y Z) do @if exist %i:\postinstall.cmd call %i:\postinstall.cmd</CommandLine>
                </SynchronousCommand>
            </FirstLogonCommands>
        </component>
    </settings>
</unattend>
EOF

cat >"$TMP_DIR/iso/postinstall.cmd" <<'EOF'
@echo off
setlocal EnableExtensions EnableDelayedExpansion

set "LOG=C:\Windows\Temp\pve-autoinstall-postinstall.log"
set "REBOOT_REQUIRED=0"
echo [%date% %time%] postinstall start > "%LOG%"

set "VIRTIO_TOOLS="
for %%D in (D E F G H I J K L M N O P Q R S T U V W X Y Z) do (
  if exist "%%D:\virtio-win-gt-x64.msi" (
    set "VIRTIO_TOOLS=%%D:\virtio-win-gt-x64.msi"
  )
)

if defined VIRTIO_TOOLS (
  echo Installing VirtIO guest tools from !VIRTIO_TOOLS!>> "%LOG%"
  msiexec /i "!VIRTIO_TOOLS!" /qn /norestart >> "%LOG%" 2>&1
  set "REBOOT_REQUIRED=1"
) else (
  echo VirtIO guest tools ISO not found, skipping>> "%LOG%"
)

echo [%date% %time%] postinstall finished>> "%LOG%"
if "!REBOOT_REQUIRED!"=="1" (
  shutdown /r /t 5 /f
)
exit /b 0
EOF

rm -f "$ANSWER_ISO_PATH"
"${ISO_BUILDER[@]}" -quiet -J -R -V "PVEAUTO${VMID}" -o "$ANSWER_ISO_PATH" "$TMP_DIR/iso"

qm create "$VMID" \
  --name "$VM_NAME" \
  --ostype win11 \
  --machine q35 \
  --bios ovmf \
  --cpu "$CPU_TYPE" \
  --memory "$MEMORY_MB" \
  --cores "$CORES" \
  --sockets "$SOCKETS" \
  --agent enabled=1 \
  --scsihw virtio-scsi-single \
  --net0 "${NET_MODEL},bridge=${BRIDGE}" \
  --serial0 socket \
  --vga std

qm set "$VMID" --sata0 "${DISK_STORAGE}:${DISK_SIZE},cache=writeback,discard=on"
qm set "$VMID" --efidisk0 "${DISK_STORAGE}:1,efitype=4m,pre-enrolled-keys=1"
qm set "$VMID" --tpmstate0 "${TPM_STORAGE}:1,version=v2.0"
qm set "$VMID" --ide2 "${WINDOWS_ISO},media=cdrom"
qm set "$VMID" --ide3 "${ANSWER_ISO_VOLID},media=cdrom"

BOOT_ORDER="order=sata0;ide2;ide3"
if [[ -n "$VIRTIO_ISO" ]]; then
  qm set "$VMID" --sata1 "${VIRTIO_ISO},media=cdrom"
  BOOT_ORDER="order=sata0;ide2;ide3;sata1"
fi

qm set "$VMID" --boot "$BOOT_ORDER"

if [[ "$START_VM" == "1" ]]; then
  qm start "$VMID"
fi

cat <<EOF
VM created successfully.

VMID:              $VMID
VM name:           $VM_NAME
Windows ISO:       $WINDOWS_ISO
VirtIO ISO:        ${VIRTIO_ISO:-<not attached>}
Answer ISO:        $ANSWER_ISO_VOLID
NIC model:         $NET_MODEL
Local admin user:  $ADMIN_USER
Local admin pass:  $ADMIN_PASSWORD
Started now:       $( [[ "$START_VM" == "1" ]] && printf yes || printf no )
EOF

if [[ "$GENERATED_PASSWORD" == "1" ]]; then
  echo
  echo "The admin password above was generated automatically. Save it now."
fi

#!/sbin/sh
# shellcheck disable=SC2034
### AnyKernel3 Ramdisk Mod Script
## osm0sis @ xda-developers

### AnyKernel setup
# global properties
# shellcheck disable=SC2289
properties() { '
kernel.string=by KernelTopaz @ github
do.devicecheck=1
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
device.name1=topaz
device.name2=tapas
device.name3=sapphire
device.name4=sapphiren
device.name5=
device.name6=
supported.versions=13-17
supported.patchlevels=
supported.vendorpatchlevels=
'; } # end properties

### AnyKernel install
## boot shell variables
BLOCK=boot
IS_SLOT_DEVICE=auto
RAMDISK_COMPRESSION=auto
PATCH_VBMETA_FLAG=auto
NO_MAGISK_CHECK=1

# import functions/variables and setup patching
# shellcheck source=/dev/null
. tools/ak3-core.sh

########################################################################
# [1] SETTINGS
########################################################################
# Default variant when multiple options exist. If unavailable in the package,
# automatically use the first available option.
DEFAULT_KERNEL_TYPE="gki"    # gki | clo | gkica | <other type: Image.<type>.<ksu|noksu>>
DEFAULT_KSU_TYPE="ksu"       # ksu | noksu

# Display order for known kernel types (other types follow automatically)
KNOWN_KERNELS="gki clo gkica"

INPUT_WAIT="${CRYO_WAIT:-30}"
DEBOUNCE="${CRYO_DEBOUNCE:-0.4}"

# Validate INPUT_WAIT: must be an integer > 0
case "$INPUT_WAIT" in ''|*[!0-9]*) INPUT_WAIT=30 ;; esac
[ "$INPUT_WAIT" -gt 0 ] 2>/dev/null || INPUT_WAIT=30

# Validate DEBOUNCE: a simple decimal number (e.g. 0.4)
case "$DEBOUNCE" in ''|.|.*|*.|*[!0-9.]*|*.*.*) DEBOUNCE=0.4 ;; esac

# Fallback if timeout does not support fractional seconds
if command -v timeout >/dev/null 2>&1 && ! timeout 0.1 true 2>/dev/null; then
  DEBOUNCE=1
fi

########################################################################
# [2] DISPLAY
########################################################################
BOX_LINE="-----------------------------------------------------"
BOX_WIDTH=$(( ${#BOX_LINE} - 2 ))
BOX_BORDER="+${BOX_LINE}+"

box_line() { ui_print "$BOX_BORDER"; }
box_row()  { ui_print "$(printf '| %-*.*s |' "$BOX_WIDTH" "$BOX_WIDTH" "$1")"; }

# Wrap long lines at word boundaries to avoid clipping in the box.
# $1 = prefix (e.g. "Available : "), $2 = text; continuation lines are indented.
box_wrap() {
  local bw_pre bw_len bw_ind bw_cur bw_w bw_i
  bw_pre="$1"; bw_len=${#bw_pre}
  bw_ind=""; bw_i=0
  while [ "$bw_i" -lt "$bw_len" ]; do
    bw_ind="$bw_ind "
    bw_i=$((bw_i + 1))
  done
  bw_cur="$bw_pre"
  for bw_w in $2; do
    if [ "${#bw_cur}" -le "$bw_len" ]; then
      bw_cur="${bw_cur}${bw_w}"
    elif [ $(( ${#bw_cur} + 1 + ${#bw_w} )) -gt "$BOX_WIDTH" ]; then
      box_row "$bw_cur"; bw_cur="${bw_ind}${bw_w}"
    else
      bw_cur="${bw_cur} ${bw_w}"
    fi
  done
  box_row "$bw_cur"
}

label_of() {
  case "$1" in
    gki) echo "GKI" ;; clo) echo "CLO" ;; gkica) echo "GKICA" ;;
    ksu) echo "With KSU" ;; noksu) echo "Vanilla" ;;
    *) printf '%s\n' "$1" | tr '[:lower:]' '[:upper:]' ;;
  esac
}

lower() { printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]'; }

########################################################################
# [3] ENVIRONMENT DETECTION & AUTO SELECTION
########################################################################
detect_env() {
  local de_props de_ps de_p

  if [ "${BOOTMODE:-}" = "true" ]; then
    env_name="Android"
    return 0
  fi

  # Running from an app (zip/AKHOME in app data directory) indicates Android
  for de_p in "${ZIPFILE:-}" "${AKHOME:-}" "${PWD:-}"; do
    case "$de_p" in
      /data/user/*|/data/user_de/*|/data/data/*) env_name="Android"; return 0 ;;
    esac
  done

  # getprop: try PATH first, then the absolute path
  de_props=$(getprop 2>/dev/null)
  [ -n "$de_props" ] || de_props=$(/system/bin/getprop 2>/dev/null)
  case "$de_props" in
    *"[sys.boot_completed]: [1]"*|*"[init.svc.zygote]: [running]"*|*"[init.svc.zygote_secondary]: [running]"*)
      env_name="Android"; return 0 ;;
  esac

  # Check processes via pidof and /proc (without relying on ps)
  if [ -n "$(pidof zygote64 zygote system_server 2>/dev/null)" ] \
    || grep -qsa -e zygote -e system_server /proc/[0-9]*/cmdline 2>/dev/null; then
    env_name="Android"; return 0
  fi

  de_ps=$(ps -A 2>/dev/null) || de_ps=$(ps 2>/dev/null)
  case "$de_ps" in
    *zygote*|*system_server*) env_name="Android"; return 0 ;;
  esac

  # Recovery (TWRP, OrangeFox, PBRP, AOSP/Lineage Recovery)
  if [ -d /twres ] || [ -d /fox ] \
    || [ -f /sbin/recovery ] || [ -f /system/bin/recovery ] \
    || [ -f /init.recovery.rc ] || [ -f /tmp/recovery.log ]; then
    env_name="Recovery"
    return 0
  fi
  case "$de_props" in
    *"[ro.boot.bootmode]: [recovery]"*|*"[ro.bootmode]: [recovery]"*|*"[init.svc.recovery]: [running]"*)
      env_name="Recovery"; return 0 ;;
  esac
  case "$de_ps" in
    *recovery*) env_name="Recovery"; return 0 ;;
  esac

  env_name="Unknown"
}

can_use_keys() {
  command -v getevent >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1
}

# Read cryo.conf once for both dimensions (kernel & ksu).
CR=$(printf '\r')
load_conf() {
  local lc_f lc_l lc_k lc_v
  CONF_KERNEL=""
  CONF_KSU=""
  for lc_f in "$AKHOME/cryo.conf" /data/local/tmp/cryo.conf /sdcard/cryo.conf /data/media/0/cryo.conf; do
    [ -f "$lc_f" ] || continue
    while IFS= read -r lc_l || [ -n "$lc_l" ]; do
      lc_l="${lc_l%%#*}"; lc_l="${lc_l%"$CR"}"
      IFS="=	 " read -r lc_k lc_v _ <<EOF_CONF
$lc_l
EOF_CONF
      if [ -z "$lc_k" ] || [ -z "$lc_v" ]; then continue; fi
      case "$lc_k" in
        kernel) [ -n "$CONF_KERNEL" ] || CONF_KERNEL=$(lower "$lc_v") ;;
        ksu)    [ -n "$CONF_KSU" ]    || CONF_KSU=$(lower "$lc_v") ;;
      esac
    done < "$lc_f"
  done
}

# Enumerate available images: "<type>.<ksu|noksu>" separated by spaces.
# Known types follow $KNOWN_KERNELS; other types (Image.<type>.<ksu|noksu>) are included automatically.
AVAIL=""
add_image() {
  local ai_s
  for ai_s in ksu noksu; do
    if [ -s "$AKHOME/Image.$1.$ai_s" ]; then AVAIL="$AVAIL $1.$ai_s"; fi
  done
}
for k in $KNOWN_KERNELS; do add_image "$k"; done
for ai_f in "$AKHOME"/Image.*.ksu "$AKHOME"/Image.*.noksu; do
  [ -e "$ai_f" ] || continue
  ai_n="${ai_f##*/}"; ai_n="${ai_n#Image.}"; ai_k="${ai_n%.*}"
  case "$ai_k" in ''|*[!a-z0-9_-]*) continue ;; esac
  case " $KNOWN_KERNELS " in *" $ai_k "*) continue ;; esac
  case " $AVAIL " in *" $ai_k."*) continue ;; esac
  add_image "$ai_k"
done
AVAIL="${AVAIL# }"
[ -n "$AVAIL" ] || abort "No kernel image found in this package."

# List unique values for one dimension; result in $av_out.
# $1 = kernel|ksu, $2 = kernel type filter (optional for ksu).
avail_values() {
  local av_img av_k av_s av_v
  av_out=""
  for av_img in $AVAIL; do
    av_k="${av_img%%.*}"; av_s="${av_img#*.}"
    if [ "$1" = "kernel" ]; then
      av_v="$av_k"
    else
      [ -n "$2" ] && [ "$av_k" != "$2" ] && continue
      av_v="$av_s"
    fi
    case " $av_out " in *" $av_v "*) ;; *) av_out="$av_out $av_v" ;; esac
  done
  av_out="${av_out# }"
}

# Preset resolution: env > ZIP name > cryo.conf; result in $rp_result.
resolve_preset() {
  local rp_env rp_dim rp_v rp_t
  rp_env="$1"; rp_dim="$2"
  rp_v=$(lower "$rp_env")
  if [ -z "$rp_v" ]; then
    case "$rp_dim" in
      kernel)
        avail_values kernel
        for rp_t in $av_out; do
          case "$zipname" in *[-_.]"$rp_t"|*[-_.]"$rp_t"[-_.]*) rp_v="$rp_t"; break ;; esac
        done ;;
      ksu)
        case "$zipname" in
          *[-_.]noksu|*[-_.]noksu[-_.]*|*[-_.]vanilla|*[-_.]vanilla[-_.]*) rp_v=noksu ;;
          *[-_.]ksu|*[-_.]ksu[-_.]*) rp_v=ksu ;;
        esac ;;
    esac
  fi
  if [ -z "$rp_v" ]; then
    case "$rp_dim" in
      kernel) rp_v="$CONF_KERNEL" ;;
      ksu)    rp_v="$CONF_KSU" ;;
    esac
  fi
  rp_result="$rp_v"
}

zipname=$(lower "${ZIPFILE##*/}")
load_conf
resolve_preset "${CRYO_KERNEL:-}" kernel
pre_kernel="$rp_result"
resolve_preset "${CRYO_KSU:-}" ksu
pre_ksu="$rp_result"
# Sanitize input
case "$pre_kernel" in ''|*[!a-z0-9_-]*) pre_kernel="" ;; esac
case "$pre_ksu" in ksu|noksu) ;; *) pre_ksu="" ;; esac

########################################################################
# [4] BUTTON INPUT
########################################################################
clear_input() {
  local ci ev
  ci=0
  while [ "$ci" -lt 8 ]; do
    ev=$(timeout "$DEBOUNCE" getevent -qlc 1 2>/dev/null)
    [ -z "$ev" ] && return 0
    ci=$((ci + 1))
  done
  sleep 0.3 2>/dev/null || sleep 1
}

read_key() {
  local input
  input=$(timeout "$INPUT_WAIT" getevent -l 2>/dev/null \
    | grep -m 1 -E "KEY_(VOLUMEUP|VOLUMEDOWN|POWER)[[:space:]]+DOWN")
  case "$input" in
    *KEY_VOLUMEUP*)   return 1 ;;
    *KEY_VOLUMEDOWN*) return 2 ;;
    *KEY_POWER*)      return 4 ;;
  esac
  return 3
}

# Generic menu for N options. Results in $sel_result / $sel_how.
#   2 options: [Vol +] = first option, [Vol -] = second option
#   >2 options: [Vol +] = next, [Vol -] = select
select_option() {
  local s_title s_def s_pre s_vals s_n s_first s_v s_up_val s_dn_val mark_up mark_dn
  local s_cur s_how s_mark s_dtag s_nxt s_hit rc
  s_title="$1"; s_def="$2"; s_pre="$3"; s_vals="$4"
  s_n=0; s_first=""
  for s_v in $s_vals; do
    s_n=$((s_n + 1))
    [ -n "$s_first" ] || s_first="$s_v"
  done
  # If the default is unavailable, use the first option
  case " $s_vals " in *" $s_def "*) ;; *) s_def="$s_first" ;; esac

  if [ -n "$s_pre" ]; then
    sel_result="$s_pre"; sel_how="preset"; return 0
  fi

  if ! can_use_keys; then
    sel_result="$s_def"; sel_how="default (no input)"
    ui_print "  ! Keys unavailable, using default: $(label_of "$s_def")"
    return 0
  fi

  # Clear input once before the first menu
  [ -z "${input_cleared:-}" ] && { clear_input; input_cleared=1; }

  if [ "$s_n" -eq 2 ]; then
    set -- $s_vals
    s_up_val="$1"; s_dn_val="$2"
    mark_up="" mark_dn=""
    [ "$s_def" = "$s_up_val" ] && mark_up="  (default)"
    [ "$s_def" = "$s_dn_val" ] && mark_dn="  (default)"

    ui_print " "
    box_line
    box_row "$s_title"
    box_line
    box_row "[Vol +]  $(label_of "$s_up_val")${mark_up}"
    box_row "[Vol -]  $(label_of "$s_dn_val")${mark_dn}"
    box_row "[Power]  Cancel / Exit"
    box_row ""
    box_row "No input for ${INPUT_WAIT}s = select default"
    box_line
    read_key; rc=$?
    clear_input

    case $rc in
      1) sel_result="$s_up_val"; sel_how="button" ;;
      2) sel_result="$s_dn_val"; sel_how="button" ;;
      4) abort "Canceled by user (Power button)." ;;
      *) sel_result="$s_def";    sel_how="default (timeout)" ;;
    esac
  else
    s_cur="$s_def"; s_how="default (timeout)"
    while :; do
      ui_print " "
      box_line
      box_row "$s_title"
      box_line
      for s_v in $s_vals; do
        s_mark="   "; [ "$s_v" = "$s_cur" ] && s_mark=">> "
        s_dtag=""; [ "$s_v" = "$s_def" ] && s_dtag="  (default)"
        box_row "${s_mark}$(label_of "$s_v")${s_dtag}"
      done
      box_row ""
      box_row "[Vol +]  Next"
      box_row "[Vol -]  Select"
      box_row "[Power]  Cancel / Exit"
      box_row ""
      box_row "No input for ${INPUT_WAIT}s = select marked >>"
      box_line
      read_key; rc=$?
      clear_input

      case $rc in
        1)
          s_nxt=""; s_hit=0
          for s_v in $s_vals; do
            if [ "$s_hit" -eq 1 ]; then s_nxt="$s_v"; break; fi
            [ "$s_v" = "$s_cur" ] && s_hit=1
          done
          s_cur="${s_nxt:-$s_first}"
          ;;
        2) s_how="button"; break ;;
        4) abort "Canceled by user (Power button)." ;;
        *) break ;;
      esac
    done
    sel_result="$s_cur"; sel_how="$s_how"
  fi
  ui_print "  > Selected : $(label_of "$sel_result")"
}

# Auto-pick when only one option exists. Presets are validated in choose().
auto_pick() {
  local ap_n ap_last ap_x
  ap_n=0; ap_last=""
  for ap_x in $1; do ap_n=$((ap_n + 1)); ap_last="$ap_x"; done
  [ "$ap_n" -eq 1 ] && { sel_result="$ap_last"; sel_how="automatic (only available)"; return 0; }
  return 1
}

# Kernel + KSU selection (unified helper)
choose() {
  local ch_dim ch_pre ch_def ch_vals ch_title
  ch_dim="$1"; ch_pre="$2"; ch_def="$3"
  shift 3
  avail_values "$@"
  ch_vals="$av_out"
  [ -n "$ch_vals" ] || abort "No valid option for '$ch_dim'."

  case "$ch_dim" in
    kernel) ch_title="Choose Topaz Variant" ;;
    ksu)    ch_title="KSU Support?" ;;
    *)      abort "Unknown dimension: '$ch_dim'." ;;
  esac

  # Validate presets once; ignore presets unavailable in the package.
  if [ -n "$ch_pre" ]; then
    case " $ch_vals " in
      *" $ch_pre "*) ;;
      *) ui_print "  ! Preset '$ch_pre' unavailable, ignored"; ch_pre="" ;;
    esac
  fi

  if auto_pick "$ch_vals"; then
    ui_print " "
    box_line
    box_row "$ch_title"
    box_line
    case "$ch_dim:$sel_result" in
      kernel:gkica)
        box_row ">>> Using GKICA Kernel, selection disabled" ;;
      kernel:*)
        box_row ">>> Only $(label_of "$sel_result") Kernel" ;;
      *)
        box_row ">>> SKIPPED"
        box_row ""
        box_row "Only one option" ;;
    esac
    box_row ""
    box_row ">> $(label_of "$sel_result")"
    box_line
    return 0
  fi

  select_option "$ch_title" "$ch_def" "$ch_pre" "$ch_vals"
}

# Confirm flashing when only one image exists. No keys or timeout = proceed.
confirm_flash() {
  local cf_rc
  if ! can_use_keys; then
    ui_print "  ! Keys unavailable, flashing automatically"
    return 0
  fi

  [ -z "${input_cleared:-}" ] && { clear_input; input_cleared=1; }

  ui_print " "
  box_line
  box_row "Flash this kernel?"
  box_line
  box_row "[Vol +]  Flash  (default)"
  box_row "[Vol -]  Cancel"
  box_row ""
  box_row "No input for ${INPUT_WAIT}s = Flash"
  box_line
  read_key; cf_rc=$?
  clear_input

  case $cf_rc in
    1) ui_print "  > Confirmed : Flash" ;;
    2|4) abort "Canceled by user." ;;
    *) ui_print "  > No input : Flash (default)" ;;
  esac
}

########################################################################
# [5] IMAGE VERIFICATION
########################################################################
# Packager: create checksums from the ZIP root with
#   sha256sum Image.* > SHA256SUMS

# Calculate file SHA-256; result in $sha_result.
sha256_of() {
  local sha_out
  if command -v sha256sum >/dev/null 2>&1; then
    sha_out=$(sha256sum "$1" 2>/dev/null) || return 1
  elif [ -x "$BIN/busybox" ]; then
    sha_out=$("$BIN/busybox" sha256sum "$1" 2>/dev/null) || return 1
  elif command -v toybox >/dev/null 2>&1; then
    sha_out=$(toybox sha256sum "$1" 2>/dev/null) || return 1
  else
    return 1
  fi
  sha_result="${sha_out%% *}"
  sha_result="${sha_result#\\}"
  [ -n "$sha_result" ] || return 1
}

# Find image checksum in $AKHOME/SHA256SUMS; result in $sha_expected.
checksum_for() {
  local cs_img cs_file cs_line cs_sum cs_name
  cs_img="$1"
  sha_expected=""
  cs_file="$AKHOME/SHA256SUMS"
  [ -f "$cs_file" ] || return 1
  while IFS= read -r cs_line || [ -n "$cs_line" ]; do
    cs_line="${cs_line%"$CR"}"
    case "$cs_line" in ''|'#'*) continue ;; esac
    IFS=' ' read -r cs_sum cs_name _ <<EOF_SUM
$cs_line
EOF_SUM
    [ -n "$cs_sum" ] && [ -n "$cs_name" ] || continue
    cs_sum="${cs_sum#\\}"
    cs_name="${cs_name#\*}"
    [ "${cs_name##*/}" = "$cs_img" ] || continue
    sha_expected=$(lower "$cs_sum")
    return 0
  done < "$cs_file"
  return 1
}

# Verify selected image; abort if checksum is missing or mismatched.
verify_image() {
  local vi_img
  vi_img="$1"
  ui_print "Verifying SHA-256: $vi_img"
  if ! checksum_for "$vi_img"; then
    abort "! Checksum not found. Installation aborted." \
      "SHA256SUMS has no entry for $vi_img"
  fi
  if ! sha256_of "$AKHOME/$vi_img"; then
    abort "! Cannot verify image. Installation aborted." \
      "sha256sum not available"
  fi
  if [ "$sha_result" != "$sha_expected" ]; then
    abort "! Your ZIP is corrupt. Installation aborted." \
      "SHA-256 mismatch: $vi_img"
  fi
  ui_print "SHA-256 OK: $vi_img"
}

########################################################################
# [6] SELECTION PROCESS
########################################################################
ui_print " "
detect_env
ui_print "Environment mode : $env_name"
ui_print "Available images : $AVAIL"

# Single image: skip selection menu, show summary and flash confirmation.
single_image=0
case "$AVAIL" in *" "*) ;; *) single_image=1 ;; esac

if [ "$single_image" -eq 1 ]; then
  kernel_type="${AVAIL%%.*}"; kernel_how="automatic (only available)"
  ksu_type="${AVAIL#*.}";     ksu_how="automatic (only available)"
else
  choose kernel "$pre_kernel" "$DEFAULT_KERNEL_TYPE" kernel
  kernel_type="$sel_result"; kernel_how="$sel_how"

  choose ksu "$pre_ksu" "$DEFAULT_KSU_TYPE" ksu "$kernel_type"
  ksu_type="$sel_result"; ksu_how="$sel_how"
fi

# Determine and validate selected image (must exist in the package)
selected_kernel="Image.${kernel_type}.${ksu_type}"
case " $AVAIL " in
  *" ${kernel_type}.${ksu_type} "*) ;;
  *) abort "Invalid image name: $selected_kernel" ;;
esac
[ -s "$AKHOME/$selected_kernel" ] || abort "Kernel file empty or not found: $selected_kernel"

ui_print " "
[ "$single_image" -eq 1 ] && ui_print "Single kernel image found. Waiting for your confirmation..."
box_line
box_row "Summary of options"
box_line
box_row "Variant   : $(label_of "$kernel_type")  [$kernel_how]"
box_row "KernelSU  : $(label_of "$ksu_type")  [$ksu_how]"
box_row "Image     : $selected_kernel"
box_wrap "Available : " "$AVAIL"
box_line

# Confirm only when there is no preset (env/ZIP name/cryo.conf) and a single image.
if [ "$single_image" -eq 1 ] && [ -z "$pre_kernel" ] && [ -z "$pre_ksu" ]; then
  confirm_flash
fi
ui_print " "

verify_image "$selected_kernel"

if mv -f "$AKHOME/$selected_kernel" "$AKHOME/Image" 2>/dev/null && [ -s "$AKHOME/Image" ]; then
  ui_print "Flashing: $selected_kernel"
else
  abort "Failed to install kernel: $selected_kernel"
fi

########################################################################
# [7] BOOT INSTALL
########################################################################
# boot install
if [ -L "/dev/block/bootdevice/by-name/init_boot_a" ] || [ -L "/dev/block/by-name/init_boot_a" ]; then
    split_boot
    flash_boot
else
    dump_boot
    write_boot
fi
## end boot install

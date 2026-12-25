#!/data/data/com.termux/files/usr/bin/bash
# Otaku OS 1.1 builder for unrooted Termux (Arch R base image, RK3326 / R36S)
# Usage: bash otaku_os.sh              build image + installer pack
#        bash otaku_os.sh --pack-only  build only the installer pack
# Env:   FSCK_FIX=1           let fsck.vfat repair the boot partition
#        REMOVE_CLONE_DTBS=0  keep clone DTBs
set -euo pipefail

DL="${DL:-$HOME/storage/downloads}"
OUT="$DL/Otaku_OS_Panel0.img"
PACK="$DL/otaku_os_pack"
FSCK_FIX="${FSCK_FIX:-0}"
REMOVE_CLONE_DTBS="${REMOVE_CLONE_DTBS:-1}"
PACK_ONLY=0; [ "${1:-}" = "--pack-only" ] && PACK_ONLY=1

say()  { printf '\033[1;35m[Otaku]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

[ -d "$DL" ] || die "No $DL. Run termux-setup-storage first."

###############################################################################
# INSTALLER PACK
###############################################################################
make_pack() {
mkdir -p "$PACK/modules"

# ---------------------------------------------------------------- shared lib
cat > "$PACK/lib.sh" <<'LIB'
#!/bin/bash
# Shared helpers for Otaku OS tools
export TERM="${TERM:-linux}"
MODDIR=/storage/.config/modules
ODIR=/storage/.config/otaku
RA_DIR=/storage/.config/retroarch
CHOICE=""

syscfg() {
  if [ -f /storage/.config/system/configs/system.cfg ]; then
    echo /storage/.config/system/configs/system.cfg
  else
    echo /storage/.config/system.cfg
  fi
}

# Arch R runs Wayland, so tools need a terminal window. Falls back to tty1.
ui_start() {
  local self="$1" gk=""
  if [ -z "${OTAKU_UI:-}" ] && [ ! -t 0 ]; then
    export OTAKU_UI=1
    if [ -n "${WAYLAND_DISPLAY:-}" ] && command -v foot >/dev/null 2>&1; then
      exec foot --fullscreen bash "$self"
    fi
    exec bash "$self" </dev/tty1 >/dev/tty1 2>&1
  fi
  export OTAKU_UI=1
  gk=$(command -v gptokeyb || true)
  [ -z "$gk" ] && [ -x /storage/roms/ports/PortMaster/gptokeyb ] && gk=/storage/roms/ports/PortMaster/gptokeyb
  if [ -n "$gk" ] && ! pgrep -f otaku.gptk >/dev/null 2>&1; then
    "$gk" -c "$ODIR/otaku.gptk" >/dev/null 2>&1 &
    GKPID=$!
    trap 'kill "$GKPID" 2>/dev/null; printf "\033[?25h"' EXIT
  fi
}

# menu "Title" tag "label" tag "label" ...  -> sets CHOICE, returns 1 on back
menu() {
  local title="$1"; shift
  if command -v dialog >/dev/null 2>&1; then
    CHOICE=$(dialog --stdout --title "$title" --menu "A = select, B = back" 0 0 0 "$@") || return 1
    return 0
  fi
  local tags=() labels=() i=0 k rest n
  while [ $# -gt 1 ]; do tags+=("$1"); labels+=("$2"); shift 2; done
  n=${#tags[@]}
  while :; do
    clear; printf '\033[1;35m== %s ==\033[0m\n\n' "$title"
    for k in "${!tags[@]}"; do
      if [ "$k" -eq "$i" ]; then printf ' \033[7m %s \033[0m\n' "${labels[$k]}"
      else printf '  %s\n' "${labels[$k]}"; fi
    done
    IFS= read -rsn1 k || return 1
    if [ "$k" = $'\e' ]; then
      rest=""; read -rsn2 -t 0.1 rest || true
      case "$rest" in
        '[A') i=$(( (i - 1 + n) % n ));;
        '[B') i=$(( (i + 1) % n ));;
        '') return 1;;
      esac
    elif [ -z "$k" ]; then CHOICE="${tags[$i]}"; return 0
    fi
  done
}

msg() { clear; printf '%b\n\n[press A / Enter]\n' "$*"; read -r _ || true; }

backup_once() { [ -f "$1" ] && [ ! -f "$1.otaku.bak" ] && cp "$1" "$1.otaku.bak"; return 0; }

# key = "value" style (RetroArch)
ra_set() {
  local f="$1" k="$2" v="$3"
  mkdir -p "$(dirname "$f")"; touch "$f"; backup_once "$f"
  if grep -q "^$k *=" "$f"; then sed -i "s|^$k *=.*|$k = \"$v\"|" "$f"
  else printf '%s = "%s"\n' "$k" "$v" >> "$f"; fi
}
ra_all() { ra_set "$RA_DIR/retroarch.cfg" "$1" "$2"; ra_set "$RA_DIR/retroarch32.cfg" "$1" "$2"; }

# plain key=value style (system.cfg)
kv_set() {
  local f="$1" k="$2" v="$3"
  mkdir -p "$(dirname "$f")"; touch "$f"; backup_once "$f"
  grep -v "^$k=" "$f" > "$f.tmp" || true
  printf '%s=%s\n' "$k" "$v" >> "$f.tmp"; mv "$f.tmp" "$f"
}

# INI with [Section]
ini_set() {
  local f="$1" s="$2" k="$3" v="$4"
  [ -f "$f" ] || return 0
  backup_once "$f"
  awk -v s="[$s]" -v k="$k" -v v="$v" '
    { sub(/\r$/,"") }
    /^\[/ { if (ins && !done) { print k" = "v; done=1 } ins = ($0==s); if (ins) seen=1 }
    ins && index($0,k)==1 && substr($0,length(k)+1) ~ /^[ \t]*=/ { if (!done) print k" = "v; done=1; next }
    { print }
    END { if (!done) { if (!seen) print s; print k" = "v } }
  ' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}
ppsspp_inis() { find /storage/.config/ppsspp -name ppsspp.ini 2>/dev/null; }
LIB

cat > "$PACK/otaku.gptk" <<'GPTK'
up = up
down = down
left = left
right = right
left_analog_up = up
left_analog_down = down
a = enter
b = esc
x = b
y = q
start = enter
back = esc
GPTK

# ---------------------------------------------------------------- Vulkan / GPU
cat > "$PACK/modules/Vulkan_Mode.sh" <<'VK'
#!/bin/bash
. /storage/.config/otaku/lib.sh
ui_start "$0"

apply() {   # $1=libmali|panfrost  $2=glcore|vulkan
  local drv="$1" api="$2" f env="" p
  if [ "$drv" = panfrost ]; then
    env="export PAN_MESA_DEBUG=gofaster,gl3"
    [ "$api" = vulkan ] && env="$env
export PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1"
  fi
  mkdir -p /storage/.config/profile.d
  touch /storage/.profile; backup_once /storage/.profile
  sed -i '/# OTAKU-GPU-START/,/# OTAKU-GPU-END/d' /storage/.profile
  printf '# OTAKU-GPU-START\n%s\n# OTAKU-GPU-END\n' "$env" >> /storage/.profile
  printf '%s\n' "$env" > /storage/.config/profile.d/099-otaku-gpu
  kv_set "$(syscfg)" gpu.driver "$drv"
  ra_all video_driver "$api"
  while IFS= read -r p; do
    if [ "$api" = vulkan ]; then ini_set "$p" Graphics GraphicsBackend "3 (VULKAN)"
    else ini_set "$p" Graphics GraphicsBackend "0 (OPENGL)"; fi
  done < <(ppsspp_inis)
  echo "$api" > "$ODIR/api"
  sync
  menu "Saved. A reboot is needed." reboot "Reboot now" later "Later" || return 0
  [ "$CHOICE" = reboot ] && reboot
}

info() {
  clear
  if command -v vulkaninfo >/dev/null 2>&1; then vulkaninfo --summary 2>&1 | head -n 30
  else echo "vulkaninfo not installed"; fi
  echo
  if command -v glxinfo >/dev/null 2>&1; then glxinfo -B 2>&1 | head -n 20
  elif command -v es2_info >/dev/null 2>&1; then es2_info 2>&1 | head -n 8
  else echo "glxinfo / es2_info not installed"; fi
  echo; echo "[press A]"; read -r _
}

while menu "GPU Switcher" \
  mali_gl "Arm libmali + OpenGL ES (default, safest)" \
  mali_vk "Arm libmali + Vulkan (1.3 on new Arch R)" \
  pan_gl  "Panfrost + OpenGL ES" \
  pan_vk  "PanVK Vulkan 1.0 (experimental)" \
  info    "Show live GPU info"
do
  case "$CHOICE" in
    mali_gl) apply libmali glcore;;
    mali_vk)
      if command -v vulkaninfo >/dev/null 2>&1 && vulkaninfo --summary >/dev/null 2>&1; then apply libmali vulkan
      else msg "No working Vulkan on the current driver.\nUpdate Arch R, or boot libmali first and retry."; fi;;
    pan_gl) apply panfrost glcore;;
    pan_vk) apply panfrost vulkan;;
    info) info;;
  esac
done
clear
VK

# ---------------------------------------------------------------- Tuner
cat > "$PACK/modules/Otaku_Tuner.sh" <<'TUNE'
#!/bin/bash
. /storage/.config/otaku/lib.sh
ui_start "$0"

set_profile() {  # $1=target kHz $2=governor $3=wifi powersave on|off $4=name
  local target="$1" gov="$2" ps="$3" c best f
  [ "$target" -gt 1416000 ] && echo 1 > /sys/devices/system/cpu/cpufreq/boost 2>/dev/null
  [ "$target" -le 1416000 ] && echo 0 > /sys/devices/system/cpu/cpufreq/boost 2>/dev/null
  for c in /sys/devices/system/cpu/cpufreq/policy*; do
    best=0
    for f in $(cat "$c/scaling_available_frequencies" "$c/scaling_boost_frequencies" 2>/dev/null); do
      [ "$f" -le "$target" ] && [ "$f" -gt "$best" ] && best=$f
    done
    [ "$best" -gt 0 ] && echo "$best" > "$c/scaling_max_freq"
    echo "$gov" > "$c/scaling_governor" 2>/dev/null || echo ondemand > "$c/scaling_governor"
  done
  command -v iw >/dev/null 2>&1 && iw dev wlan0 set power_save "$ps" 2>/dev/null
  msg "$4 applied.\nRequested $((target/1000)) MHz, got $((best/1000)) MHz (nearest step your kernel offers, not above)."
}

while menu "Otaku Tuner" \
  save "Battery Saver (1008 MHz, Wi-Fi power save)" \
  bal  "Balanced (1296 MHz)" \
  boost "Otaku Boost (1416 MHz)" \
  max  "Max Overclock (1512 MHz, hotter)" \
  vk "Vulkan / GPU Switcher" hub "Next-Gen Hub" hud "Cyber HUD"
do
  case "$CHOICE" in
    save) set_profile 1008000 ondemand on "Battery Saver";;
    bal) set_profile 1296000 ondemand off "Balanced";;
    boost) set_profile 1416000 schedutil off "Otaku Boost";;
    max) set_profile 1512000 performance off "Max Overclock";;
    vk) bash "$MODDIR/Vulkan_Mode.sh";;
    hub) bash "$MODDIR/NextGen_Boost.sh";;
    hud) bash "$MODDIR/Cyber_SysMon.sh";;
  esac
done
clear
TUNE

# ---------------------------------------------------------------- HUD
cat > "$PACK/modules/Cyber_SysMon.sh" <<'HUD'
#!/bin/bash
. /storage/.config/otaku/lib.sh
ui_start "$0"
rd() { cat "$1" 2>/dev/null || echo 0; }

bench() {
  clear; echo "10 s stress test on 4 cores..."
  local t=/tmp/otaku_bench i d=/storage/roms/.otaku_dd
  mkdir -p "$t"; rm -f "$t"/*
  for i in 1 2 3 4; do
    timeout 10 awk -v out="$t/$i" 'BEGIN{for(n=3;;n+=2){p=1;for(j=3;j*j<=n;j+=2)if(n%j==0){p=0;break}
      if(p){c++; if(c%500==0){print c > out; close(out)}}}}' &
  done
  wait
  echo "Primes found (all cores): $(cat "$t"/* 2>/dev/null | awk '{s+=$1}END{print s+0}')"
  echo "Temp now: $(( $(rd /sys/class/thermal/thermal_zone0/temp) / 1000 )) C"
  if [ "$(df -Pm /storage/roms | awk 'NR==2{print $4}')" -gt 200 ]; then
    echo "microSD write:"; dd if=/dev/zero of="$d" bs=1M count=128 conv=fsync 2>&1 | tail -n1
    sync; echo 3 > /proc/sys/vm/drop_caches
    echo "microSD read:"; dd if="$d" of=/dev/null bs=1M 2>&1 | tail -n1
    rm -f "$d"
  else echo "Under 200 MB free, skipping dd."; fi
  echo "[press A]"; read -r _
}

clear; printf '\033[?25l'
while :; do
  cpu=$(( $(rd /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq) / 1000 ))
  gov=$(rd /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)
  g=0; for f in /sys/class/devfreq/*gpu*/cur_freq; do [ -r "$f" ] && g=$(( $(cat "$f") / 1000000 )); done
  api=$(cat "$ODIR/api" 2>/dev/null || echo glcore)
  drv=$(grep '^gpu.driver=' "$(syscfg)" 2>/dev/null | cut -d= -f2)
  temp=$(( $(rd /sys/class/thermal/thermal_zone0/temp) / 1000 ))
  bat=N/A; for f in /sys/class/power_supply/*/capacity; do [ -r "$f" ] && { bat=$(cat "$f"); break; }; done
  ram=$(awk '/MemTotal/{t=$2}/MemAvailable/{a=$2}END{printf "%d / %d MB",(t-a)/1024,t/1024}' /proc/meminfo)
  zr=$(awk '/zram/{t+=$3;u+=$4}END{printf "%d / %d MB",u/1024,t/1024}' /proc/swaps)
  printf '\033[H\033[1;35m=== OTAKU OS :: CYBER HUD ===\033[0m\033[K\n\n'
  for row in "CPU|$cpu MHz ($gov)" "GPU|Mali-G31 $g MHz" "API|$api / ${drv:-libmali}" \
             "TEMP|$temp °C" "BATT|$bat %" "RAM|$ram" "ZRAM|$zr"; do
    printf ' \033[1;36m%-5s\033[0m \033[1;32m%s\033[0m\033[K\n' "${row%%|*}" "${row#*|}"
  done
  printf '\n \033[1;33m[B / X button] benchmark   [Q / Y or B button] quit\033[0m\033[K\n'
  k=""
  if IFS= read -rsn1 -t 1 k; then
    case "$k" in b|B) bench; clear; printf '\033[?25l';; q|Q|$'\e') break;; esac
  fi
done
printf '\033[?25h'; clear
HUD

# ---------------------------------------------------------------- Hub
cat > "$PACK/modules/NextGen_Boost.sh" <<'HUB'
#!/bin/bash
. /storage/.config/otaku/lib.sh
ui_start "$0"

zram() {
  cat > "$ODIR/zram.sh" <<'Z'
#!/bin/bash
modprobe zram 2>/dev/null
swapoff /dev/zram0 2>/dev/null
[ -b /dev/zram0 ] && echo 1 > /sys/block/zram0/reset
if grep -qw zstd /sys/block/zram0/comp_algorithm; then a=zstd; else a=lz4; fi
echo $a > /sys/block/zram0/comp_algorithm
echo 1536M > /sys/block/zram0/disksize
mkswap /dev/zram0 >/dev/null && swapon -p 100 /dev/zram0
Z
  mkdir -p /storage/.config/system.d
  cat > /storage/.config/system.d/otaku-zram.service <<U
[Unit]
Description=Otaku ZRAM 1.5G
After=multi-user.target
[Service]
Type=oneshot
ExecStart=/bin/bash $ODIR/zram.sh
[Install]
WantedBy=multi-user.target
U
  if bash "$ODIR/zram.sh"; then
    systemctl enable /storage/.config/system.d/otaku-zram.service >/dev/null 2>&1 \
      && msg "1.5 GB ZRAM on, enabled at boot." || msg "ZRAM on for this session only."
  else msg "ZRAM setup failed."; fi
}

runahead() {
  ra_all run_ahead_enabled "$1"; ra_all run_ahead_frames 1
  ra_all run_ahead_secondary_instance false
  msg "Run-Ahead = $1.\nHeavy cores (PS1, N64, DC) may slow down."
}

psp() {
  local p n=0
  while IFS= read -r p; do
    ini_set "$p" Graphics AutoFrameSkip "$1"
    ini_set "$p" Graphics FrameSkip "$2"
    ini_set "$p" Graphics SkipBufferEffects "$1"
    n=$((n+1))
  done < <(ppsspp_inis)
  msg "Updated $n PPSSPP config(s). Launch a PSP game once if this says 0."
}

tether() {
  modprobe rndis_host 2>/dev/null; modprobe cdc_ether 2>/dev/null
  if [ ! -e /sys/class/net/usb0 ]; then
    msg "usb0 not found.\nUse an OTG data cable, then enable USB tethering on the phone."; return; fi
  ip link set usb0 up
  if command -v udhcpc >/dev/null 2>&1; then udhcpc -i usb0 -n -q
  elif command -v dhcpcd >/dev/null 2>&1; then dhcpcd usb0
  else networkctl renew usb0; sleep 5; fi
  msg "$(ip -4 addr show usb0)"
}

backup() {
  local out=/storage/roms/Otaku_OS_Backup.tar.gz
  clear; echo "Backing up /storage/.config ..."
  if tar -czf "$out.part" -C /storage --exclude='*cache*' .config; then
    mv "$out.part" "$out"; sync
    msg "Saved $out\nIt may contain passwords and keys. Do not share it."
  else rm -f "$out.part"; msg "Backup failed."; fi
}

while menu "Next-Gen Hub" \
  zram "1.5 GB ZSTD/LZ4 ZRAM" ra_on "Run-Ahead 1 frame ON" ra_off "Run-Ahead OFF" \
  psp_on "PSP speed hacks ON" psp_off "PSP speed hacks OFF" \
  usb "Android USB tethering (usb0)" bk "One-tap config backup"
do
  case "$CHOICE" in
    zram) zram;; ra_on) runahead true;; ra_off) runahead false;;
    psp_on) psp True 1;; psp_off) psp False 0;;
    usb) tether;; bk) backup;;
  esac
done
clear
HUB

# ---------------------------------------------------------------- AI translate
cat > "$PACK/modules/AI_Translate_Setup.sh" <<'AI'
#!/bin/bash
. /storage/.config/otaku/lib.sh
ui_start "$0"
# For a ZTranslate key or your own VGTranslate server, put ONE line in this file:
URLFILE=/storage/roms/otaku_os_pack/translate_url.txt

enable() {
  ra_all ai_service_enable true
  ra_all ai_service_mode 0
  ra_all ai_service_pause true
  ra_all ai_service_source_lang 0
  ra_all ai_service_target_lang 1
  ra_all ai_service_url "$1"
  msg "AI translation on (image overlay, pause, English).\nBind a button: RetroArch > Input > Hotkeys > AI Service.\nScreenshots are sent to the server you chose."
}

while menu "AI Screen Translation (RetroArch cores)" \
  zt "ZTranslate (key/URL from translate_url.txt)" \
  vg "Custom VGTranslate URL (translate_url.txt)" \
  off "Disable"
do
  case "$CHOICE" in
    zt|vg)
      url=$(head -n1 "$URLFILE" 2>/dev/null | tr -d '\r')
      if [ -z "$url" ]; then
        msg "Create $URLFILE with one line, e.g.\nhttps://ztranslate.net/service?api_key=YOURKEY\nor http://192.168.1.20:4404/"
      else
        case "$url" in http*) enable "$url";; *) msg "Line must start with http";; esac
      fi;;
    off) ra_all ai_service_enable false; msg "Disabled.";;
  esac
done
clear
AI

# ---------------------------------------------------------------- Store
cat > "$PACK/modules/Itch_Port_Store.sh" <<'STORE'
#!/bin/bash
. /storage/.config/otaku/lib.sh
ui_start "$0"
PORTS=/storage/roms/ports
INDEX=/tmp/otaku_ports.json
INDEX_URL=https://github.com/PortsMaster/PortMaster-New/releases/latest/download/ports.json
# Your own free itch.io downloads: Title|direct zip URL   (one per line)
ITCH=/storage/roms/otaku_os_pack/itch_list.txt

for c in curl jq unzip; do
  command -v $c >/dev/null 2>&1 || { msg "Missing: $c (pacman -S $c)"; exit 1; }
done

fetch() {  # $1=url $2=md5 or empty
  local z=/storage/roms/.otaku_dl.zip
  clear; echo "Downloading..."
  curl -fL --retry 3 --progress-bar -o "$z" "$1" || { rm -f "$z"; msg "Download failed."; return; }
  if [ -n "$2" ] && [ "$(md5sum "$z" | cut -d' ' -f1)" != "$2" ]; then
    rm -f "$z"; msg "Checksum mismatch, deleted."; return; fi
  mkdir -p "$PORTS"
  if unzip -o "$z" -d "$PORTS"; then
    find "$PORTS" -maxdepth 1 -name '*.sh' -exec chmod +x {} + 2>/dev/null
    msg "Installed. Refresh the game list."
  else msg "Not a valid zip."; fi
  rm -f "$z"; sync
}

portmaster() {
  [ -s "$INDEX" ] || curl -fsSL -o "$INDEX" "$INDEX_URL" || { rm -f "$INDEX"; msg "No index (check Wi-Fi)."; return; }
  local q items=() k t row
  menu "Filter by first letter" a "A-F" g "G-L" m "M-R" s "S-Z and 0-9" || return
  case "$CHOICE" in a) q='^[a-f]';; g) q='^[g-l]';; m) q='^[m-r]';; *) q='^[^a-r]';; esac
  while IFS=$'\t' read -r k t; do items+=("$k" "$t"); done < <(
    jq -r --arg q "$q" '.ports | to_entries[]
      | select(.value.attr.rtr == true)
      | select(.value.attr.title | ascii_downcase | test($q))
      | "\(.key)\t\(.value.attr.title)"' "$INDEX" | sort -t$'\t' -k2)
  [ ${#items[@]} -gt 0 ] || { msg "Nothing found."; return; }
  menu "Ready-to-run ports" "${items[@]}" || return
  row=$(jq -r --arg k "$CHOICE" '.ports[$k].source | "\(.url)\t\(.md5 // "")"' "$INDEX")
  fetch "${row%%$'\t'*}" "${row#*$'\t'}"
}

itch() {
  local items=() t u n=0 urls=()
  [ -f "$ITCH" ] || { msg "Create $ITCH\nFormat: Title|direct zip URL\nArch R also has its own itch.io app."; return; }
  while IFS='|' read -r t u; do
    u=${u%$'\r'}; [ -n "$u" ] || continue
    items+=("$n" "$t"); urls[n]="$u"; n=$((n+1))
  done < "$ITCH"
  [ $n -gt 0 ] || { msg "List is empty."; return; }
  menu "My itch.io games" "${items[@]}" || return
  fetch "${urls[$CHOICE]}" ""
}

while menu "Port Store" pm "PortMaster ready-to-run ports" it "My itch.io list" up "Refresh index"
do
  case "$CHOICE" in
    pm) portmaster;; it) itch;; up) rm -f "$INDEX"; msg "Index cleared.";;
  esac
done
clear
STORE

# ---------------------------------------------------------------- Extras from other firmwares
cat > "$PACK/modules/Otaku_Extras.sh" <<'EXTRA'
#!/bin/bash
. /storage/.config/otaku/lib.sh
ui_start "$0"

toggle() {  # $1=name, rest = key/value pairs
  local name="$1"; shift
  while [ $# -gt 1 ]; do ra_all "$1" "$2"; shift 2; done
  msg "$name saved. Applies to the next RetroArch game."
}

playtime() {
  clear; printf 'PLAYTIME (hours:min:sec)\n\n'
  local f t n=0
  while IFS= read -r f; do
    t=$(sed -n 's/.*"runtime": *"\([^"]*\)".*/\1/p' "$f")
    printf '%10s  %s\n' "$t" "$(basename "$f" .lrtl)"; n=$((n+1))
  done < <(find /storage -name '*.lrtl' 2>/dev/null) > /tmp/otaku_play
  if [ -s /tmp/otaku_play ]; then sort -t: -k1,1nr -k2,2nr -k3,3nr /tmp/otaku_play | head -n 18
  else echo "Nothing yet. Turn tracking on, then play a game."; fi
  echo; echo "[press A]"; read -r _
}

sleeptimer() {
  menu "Sleep timer (save your game first)" 30 "Power off in 30 min" 60 "Power off in 60 min" 0 "Cancel timer" || return
  systemctl stop otaku-off.timer 2>/dev/null
  systemctl reset-failed otaku-off.service 2>/dev/null
  if [ "$CHOICE" = 0 ]; then msg "Timer cancelled."; return; fi
  if systemd-run --unit=otaku-off --on-active="${CHOICE}m" systemctl poweroff >/dev/null 2>&1
  then msg "Console powers off in $CHOICE minutes."
  else msg "Could not set the timer."; fi
}

junk() {
  local n
  n=$(find /storage/roms -type f \( -name '._*' -o -name .DS_Store -o -name Thumbs.db \) 2>/dev/null | wc -l)
  [ "$n" -gt 0 ] || { msg "No junk files found."; return; }
  menu "Delete $n Mac/Windows junk files?" no "No" yes "Yes, delete" || return
  [ "$CHOICE" = yes ] || return
  find /storage/roms -type f \( -name '._*' -o -name .DS_Store -o -name Thumbs.db \) -delete 2>/dev/null
  sync; msg "Cleaned."
}

while menu "Otaku Extras" \
  rw1 "Rewind ON" rw0 "Rewind OFF" \
  px1 "Pixel-perfect scaling ON" px0 "Pixel-perfect scaling OFF" \
  fps1 "FPS counter ON" fps0 "FPS counter OFF" \
  pt1 "Playtime tracking ON" pt "View playtime" \
  sl "Sleep timer" jk "Clean junk files"
do
  case "$CHOICE" in
    rw1) toggle Rewind rewind_enable true rewind_granularity 2;;
    rw0) toggle Rewind rewind_enable false;;
    px1) toggle Scaling video_scale_integer true video_smooth false;;
    px0) toggle Scaling video_scale_integer false;;
    fps1) toggle FPS fps_show true;;
    fps0) toggle FPS fps_show false;;
    pt1) toggle Playtime content_runtime_log true;;
    pt) playtime;;
    sl) sleeptimer;;
    jk) junk;;
  esac
done
clear
EXTRA

# ---------------------------------------------------------------- Looks: bezels, shaders, kid mode
cat > "$PACK/modules/Otaku_Looks.sh" <<'LOOKS'
#!/bin/bash
. /storage/.config/otaku/lib.sh
ui_start "$0"

cfgdir() {
  local d
  d=$(sed -n 's/^rgui_config_directory *= *"\(.*\)"/\1/p' "$RA_DIR/retroarch.cfg" 2>/dev/null)
  case "$d" in ''|default) d="$RA_DIR/config";; '~'*) d="/storage${d#\~}";; esac
  echo "$d"
}

write_shaders() {
  local d="$RA_DIR/otaku-shaders" kind body
  mkdir -p "$d"
  for kind in crt lcd; do
    if [ "$kind" = crt ]; then
      body='float y = fract(UV.y * SIZE.y); c *= 0.72 + 0.40 * sin(3.14159 * y);'
    else
      body='vec2 f = fract(UV * SIZE); c *= (f.x < 0.18 || f.y < 0.18) ? 0.72 : 1.08;'
    fi
    cat > "$d/$kind.glsl" <<EOF
#if defined(VERTEX)
attribute vec4 VertexCoord;
attribute vec4 TexCoord;
uniform mat4 MVPMatrix;
varying vec2 UV;
void main() { gl_Position = MVPMatrix * VertexCoord; UV = TexCoord.xy; }
#elif defined(FRAGMENT)
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif
uniform sampler2D Texture;
uniform vec2 TextureSize;
varying vec2 UV;
void main() {
  vec3 c = texture2D(Texture, UV).rgb;
  vec2 SIZE = TextureSize;
  $body
  gl_FragColor = vec4(c, 1.0);
}
#endif
EOF
    cat > "$d/$kind.slang" <<EOF
#version 450
layout(push_constant) uniform Push { vec4 SourceSize; vec4 OriginalSize; vec4 OutputSize; uint FrameCount; } params;
layout(std140, set = 0, binding = 0) uniform UBO { mat4 MVP; } global;
#pragma stage vertex
layout(location = 0) in vec4 Position;
layout(location = 1) in vec2 TexCoord;
layout(location = 0) out vec2 UV;
void main() { gl_Position = global.MVP * Position; UV = TexCoord; }
#pragma stage fragment
layout(location = 0) in vec2 UV;
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 2) uniform sampler2D Source;
void main() {
  vec3 c = texture(Source, UV).rgb;
  vec2 SIZE = params.SourceSize.xy;
  $body
  FragColor = vec4(c, 1.0);
}
EOF
    for ext in glsl slang; do
      printf 'shaders = 1\nshader0 = "%s"\nfilter_linear0 = false\nscale_type0 = viewport\n' \
        "$d/$kind.$ext" > "$d/$kind.${ext}p"
    done
  done
}

shader() {  # crt | lcd | off
  local c ext drv
  c=$(cfgdir); mkdir -p "$c"
  for ext in glslp slangp; do
    [ -f "$c/global.$ext" ] && backup_once "$c/global.$ext"
    rm -f "$c/global.$ext"
  done
  if [ "$1" = off ]; then ra_all video_shader_enable false; msg "Shaders off."; return; fi
  write_shaders
  drv=$(sed -n 's/^video_driver *= *"\(.*\)"/\1/p' "$RA_DIR/retroarch.cfg" 2>/dev/null)
  case "$drv" in vulkan|glcore) ext=slangp;; *) ext=glslp;; esac
  cp "$RA_DIR/otaku-shaders/$1.$ext" "$c/global.$ext"
  ra_all video_shader_enable true
  ra_all auto_shaders_enable true
  msg "$1 shader on. Pick it again if you change the GPU driver."
}

make_png() {  # $1=file $2=window width $3=window height
  python3 - "$1" "$2" "$3" <<'PY'
import struct, sys, zlib
path, w, h = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
x0, y0 = (640 - w) // 2, (480 - h) // 2
raw = bytearray()
for y in range(480):
    raw.append(0)
    for x in range(640):
        if x0 <= x < x0 + w and y0 <= y < y0 + h:
            raw += b'\x00\x00\x00\x00'
        elif x0 - 4 <= x < x0 + w + 4 and y0 - 4 <= y < y0 + h + 4:
            raw += bytes((255, 92, 190, 255))
        else:
            s = 14 if (x + y) % 24 < 3 else 0
            raw += bytes((24 + y // 20 + s, 12 + s, 44 + x // 16 + s, 255))
def chunk(t, d):
    return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d))
png = (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', 640, 480, 8, 6, 0, 0, 0))
       + chunk(b'IDAT', zlib.compress(bytes(raw), 6)) + chunk(b'IEND', b''))
open(path, 'wb').write(png)
PY
}

bezels() {  # on | off
  local c d="$RA_DIR/otaku-bezels" row core win w h f
  c=$(cfgdir); mkdir -p "$d"
  if [ "$1" = on ]; then
    command -v python3 >/dev/null 2>&1 || { msg "python3 not found."; return; }
    clear; echo "Drawing bezels..."
  fi
  for row in mGBA:gba gpSP:gba Gambatte:gb; do
    core=${row%:*}; win=${row#*:}; f="$c/$core/$core.cfg"
    if [ "$1" = off ]; then
      [ -f "$f" ] && { ra_set "$f" input_overlay_enable false; ra_set "$f" video_scale_integer false; }
      continue
    fi
    if [ "$win" = gba ]; then w=480; h=320; else w=480; h=432; fi
    make_png "$d/$win.png" $w $h || { msg "Bezel drawing failed."; return; }
    printf 'overlays = 1\noverlay0_overlay = %s.png\noverlay0_full_screen = true\noverlay0_descs = 0\n' \
      "$win" > "$d/$win.cfg"
    ra_set "$f" input_overlay_enable true
    ra_set "$f" input_overlay "$d/$win.cfg"
    ra_set "$f" input_overlay_opacity 1.000000
    ra_set "$f" input_overlay_hide_in_menu true
    ra_set "$f" video_scale_integer true
  done
  msg "Bezels $1 (GBA, GB, GBC)."
}

kid() {
  ra_all kiosk_mode_enable "$1"
  msg "Kid mode = $1.\nIt locks RetroArch's settings only, not the launcher or Tools."
}

while menu "Otaku Looks" \
  bz1 "Bezels ON (GBA/GB/GBC)" bz0 "Bezels OFF" \
  crt "CRT scanlines" lcd "LCD grid" sh0 "Shaders OFF" \
  kid1 "Kid mode ON" kid0 "Kid mode OFF"
do
  case "$CHOICE" in
    bz1) bezels on;; bz0) bezels off;;
    crt) shader crt;; lcd) shader lcd;; sh0) shader off;;
    kid1) kid true;; kid0) kid false;;
  esac
done
clear
LOOKS

# ---------------------------------------------------------------- More: ideas from other devices
cat > "$PACK/modules/Otaku_More.sh" <<'MORE'
#!/bin/bash
. /storage/.config/otaku/lib.sh
ui_start "$0"
ROMS=/storage/roms
SNAP="$ROMS/otaku_snapshots"

pack_saves() {  # $1=output file
  mkdir -p "$SNAP"
  ( cd "$ROMS" && find . -path ./otaku_snapshots -prune -o -type f \
      \( -iname '*.srm' -o -iname '*.sav' -o -iname '*.dsv' -o -iname '*.state*' \) -print0 \
      > /tmp/otaku_saves )
  [ -s /tmp/otaku_saves ] || return 2
  tar -czf "$1.part" -C "$ROMS" --null -T /tmp/otaku_saves && mv "$1.part" "$1"
}

snapshot() {
  local out="$SNAP/saves-$(date +%Y%m%d-%H%M%S).tar.gz" rc=0
  clear; echo "Copying saves..."
  pack_saves "$out" || rc=$?
  case "$rc" in
    0) ls -1 "$SNAP"/saves-*.tar.gz | sort -r | tail -n +6 | while IFS= read -r f; do rm -f "$f"; done
       sync; msg "Snapshot saved. The newest 5 are kept.";;
    2) msg "No save files found yet.";;
    *) rm -f "$out.part"; msg "Snapshot failed.";;
  esac
}

restore() {
  local items=() f rc=0
  for f in $(ls -1 "$SNAP" 2>/dev/null | grep '^saves-.*\.tar\.gz$' | sort -r); do
    items+=("$f" "${f%.tar.gz}")
  done
  [ ${#items[@]} -gt 0 ] || { msg "No snapshots yet."; return; }
  menu "Restore which snapshot?" "${items[@]}" || return
  f="$CHOICE"
  menu "Overwrite current saves with $f?" no "No" yes "Yes, restore" || return
  [ "$CHOICE" = yes ] || return
  pack_saves "$SNAP/before-restore.tar.gz" || rc=$?
  [ "$rc" = 0 ] || [ "$rc" = 2 ] || { msg "Safety copy failed. Nothing changed."; return; }
  if tar -xzf "$SNAP/$f" -C "$ROMS"; then sync; msg "Restored.\nPrevious saves: before-restore.tar.gz"
  else msg "Restore failed."; fi
}

breaks() {
  menu "Break reminder (RetroArch games)" 30 "Every 30 min" 60 "Every 60 min" 0 "Off" || return
  systemctl stop otaku-break.timer 2>/dev/null
  systemctl reset-failed otaku-break.service 2>/dev/null
  if [ "$CHOICE" = 0 ]; then ra_all network_cmd_enable false; msg "Reminder off."; return; fi
  ra_all network_cmd_enable true
  ra_all network_cmd_port 55355
  if systemd-run --unit=otaku-break --on-active="${CHOICE}m" --on-unit-active="${CHOICE}m" \
       /bin/bash -c 'printf "SHOW_MSG Time for a short break" > /dev/udp/127.0.0.1/55355' >/dev/null 2>&1
  then msg "Reminder every $CHOICE min until reboot.\nUse on trusted Wi-Fi: it opens RetroArch's command port."
  else ra_all network_cmd_enable false; msg "Could not set the reminder."; fi
}

airplane() {  # 1=block 0=unblock
  local f n=0
  for f in /sys/class/rfkill/rfkill*/soft; do
    [ -w "$f" ] && echo "$1" > "$f" && n=$((n+1))
  done
  if [ "$n" = 0 ]; then msg "No radios found."
  elif [ "$1" = 1 ]; then msg "Airplane mode on. Wi-Fi and Bluetooth are off."
  else msg "Airplane mode off."; fi
}

storage() {
  clear; echo "Measuring..."
  du -sm "$ROMS"/*/ 2>/dev/null | sort -rn | head -n 14 > /tmp/otaku_du
  clear; printf 'SPACE USED (MB)\n\n'
  sed "s|$ROMS/||" /tmp/otaku_du
  echo; df -h "$ROMS" | tail -n1
  echo; echo "[press A]"; read -r _
}

surprise() {
  local f
  f=$(find "$ROMS" -type f \( -iname '*.gba' -o -iname '*.gb' -o -iname '*.gbc' -o -iname '*.nes' \
        -o -iname '*.sfc' -o -iname '*.smc' -o -iname '*.md' -o -iname '*.gen' -o -iname '*.z64' \
        -o -iname '*.n64' -o -iname '*.chd' -o -iname '*.pbp' -o -iname '*.cso' -o -iname '*.nds' \) \
        ! -name '._*' 2>/dev/null | shuf -n 1)
  if [ -n "$f" ]; then msg "Play this:\n\n$(basename "$f")\n($(basename "$(dirname "$f")"))"
  else msg "No games found."; fi
}

while menu "Otaku More" \
  snap "Snapshot my saves" rest "Restore a snapshot" \
  brk "Break reminder" air1 "Airplane mode ON" air0 "Airplane mode OFF" \
  space "Storage by system" rnd "Surprise me (random game)" \
  as1 "Autosave in-game saves ON" as0 "Autosave OFF" \
  ff3 "Fast-forward limit 3x" ff0 "Fast-forward unlimited"
do
  case "$CHOICE" in
    snap) snapshot;; rest) restore;; brk) breaks;;
    air1) airplane 1;; air0) airplane 0;;
    space) storage;; rnd) surprise;;
    as1) ra_all autosave_interval 10; msg "Battery saves are written every 10 s.";;
    as0) ra_all autosave_interval 0; msg "Autosave off.";;
    ff3) ra_all fastforward_ratio 3.000000; msg "Fast-forward capped at 3x.";;
    ff0) ra_all fastforward_ratio 0.000000; msg "Fast-forward unlimited.";;
  esac
done
clear
MORE

# ---------------------------------------------------------------- Linux app manager
cat > "$PACK/modules/Otaku_Apps.sh" <<'APPS'
#!/bin/bash
. /storage/.config/otaku/lib.sh
ui_start "$0"
LIST="$ODIR/apps.list"                      # apps this tool installed
EXTRA=/storage/roms/otaku_os_pack/apps.txt  # your own package names, one per line
APPDIR=/storage/roms/apps                   # your .sh and aarch64 AppImage files
VIDS=/storage/roms/videos

pause() { echo; echo "[press A]"; read -r _; }

add_app() {  # $1=package
  local p="$1" free
  case "$p" in ''|-*|*[!a-zA-Z0-9@._+-]*) msg "Bad package name."; return;; esac
  pacman -Q "$p" >/dev/null 2>&1 && { msg "$p is already installed."; return; }
  pacman -Si "$p" >/dev/null 2>&1 || { msg "$p is not in your package lists.\nRun a system update from Settings, then retry."; return; }
  free=$(df -Pm / | awk 'NR==2{print $4}')
  [ "$free" -gt 300 ] || { msg "Only $free MB free on the system partition."; return; }
  clear
  if pacman -S --needed --noconfirm "$p"; then mkdir -p "$ODIR"; echo "$p" >> "$LIST"; echo "Installed $p."
  else echo "Install failed. Nothing was recorded."; fi
  pause
}

store() {
  local items=(mc "File manager" htop "Task monitor" mpv "Video and music player" \
               nano "Text editor" python "Python" git "Git" tmux "Terminal multiplexer" \
               fastfetch "System summary") p
  if [ -f "$EXTRA" ]; then
    while IFS= read -r p; do p=${p%$'\r'}; [ -n "$p" ] && items+=("$p" "$p (from apps.txt)"); done < "$EXTRA"
  fi
  menu "Install an app (needs Wi-Fi)" "${items[@]}" || return
  add_app "$CHOICE"
}

remove_app() {
  local items=() p
  [ -f "$LIST" ] && while IFS= read -r p; do items+=("$p" "$p"); done < "$LIST"
  [ ${#items[@]} -gt 0 ] || { msg "Nothing installed by this tool."; return; }
  menu "Remove an app" "${items[@]}" || return
  p="$CHOICE"; clear
  if pacman -R --noconfirm "$p"; then grep -vx "$p" "$LIST" > "$LIST.tmp"; mv "$LIST.tmp" "$LIST"; fi
  pause
}

tools() {
  menu "Open (Y quits most apps)" mc "File manager" htop "Task monitor" fastfetch "System summary" || return
  command -v "$CHOICE" >/dev/null 2>&1 || { msg "Install $CHOICE first."; return; }
  clear; "$CHOICE"; [ "$CHOICE" = fastfetch ] && pause
}

videos() {
  command -v mpv >/dev/null 2>&1 || { msg "Install mpv first."; return; }
  local items=() files=() f n=0
  mkdir -p "$VIDS"
  while IFS= read -r f; do files[n]="$f"; items+=("$n" "$(basename "$f")"); n=$((n+1))
  done < <(find "$VIDS" -type f \( -iname '*.mp4' -o -iname '*.mkv' -o -iname '*.webm' -o -iname '*.mp3' \) ! -name '._*' | sort)
  [ $n -gt 0 ] || { msg "Put videos or music in roms/videos."; return; }
  menu "Play (Y quits, left/right seeks)" "${items[@]}" || return
  mpv --fs "${files[$CHOICE]}" || msg "mpv could not play it."
}

kodi_player() {
  local pkg=kodi
  if ! command -v kodi >/dev/null 2>&1; then
    pacman -Si kodi-gles >/dev/null 2>&1 && pkg=kodi-gles
    menu "Kodi is large and heavy on 1 GB RAM" no "Not now" yes "Install $pkg" || return
    [ "$CHOICE" = yes ] || return
    add_app "$pkg"
    command -v kodi >/dev/null 2>&1 || return
  fi
  mkdir -p "$VIDS"; clear
  echo "Starting Kodi. In Kodi: Videos > Files > Add videos > $VIDS"
  kodi >/tmp/otaku_kodi.log 2>&1 || msg "Kodi did not start.\nLog: /tmp/otaku_kodi.log"
}

myapps() {
  local items=() files=() f n=0 run
  mkdir -p "$APPDIR"
  for f in "$APPDIR"/*.sh "$APPDIR"/*.AppImage; do
    [ -f "$f" ] || continue
    files[n]="$f"; items+=("$n" "$(basename "$f")"); n=$((n+1))
  done
  [ $n -gt 0 ] || { msg "Put .sh or aarch64 .AppImage files in roms/apps."; return; }
  menu "My apps" "${items[@]}" || return
  f="${files[$CHOICE]}"
  menu "Runs with full system access. Trust it?" no "No" yes "Run $(basename "$f")" || return
  [ "$CHOICE" = yes ] || return
  clear
  case "$f" in
    *.sh) bash "$f";;
    *) run=/storage/.cache/otaku_app.AppImage
       cp "$f" "$run" && chmod +x "$run" && "$run" --appimage-extract-and-run
       rm -f "$run";;
  esac
  pause
}

while menu "Otaku Apps" \
  get "Install Linux apps" open "Open a tool" vid "Video and music" kodi "Kodi media center" \
  mine "My apps (roms/apps)" del "Remove an app"
do
  case "$CHOICE" in
    get) store;; open) tools;; vid) videos;; kodi) kodi_player;; mine) myapps;; del) remove_app;;
  esac
done
clear
APPS

# ---------------------------------------------------------------- Power: ideas from Steam Deck, laptops, phones
cat > "$PACK/modules/Otaku_Power.sh" <<'POWER'
#!/bin/bash
. /storage/.config/otaku/lib.sh
ui_start "$0"
BLOG="$ODIR/battery.log"

batdir() { local d; for d in /sys/class/power_supply/*; do [ -r "$d/capacity" ] && { echo "$d"; return; }; done; }

gpu_cap() {
  local d items=() f top=0
  for d in /sys/class/devfreq/*gpu*; do [ -r "$d/available_frequencies" ] && break; done
  [ -r "$d/available_frequencies" ] || { msg "GPU clock control not available on this driver."; return; }
  for f in $(cat "$d/available_frequencies"); do
    items+=("$f" "Cap at $((f/1000000)) MHz"); [ "$f" -gt "$top" ] && top=$f
  done
  menu "GPU clock cap (until reboot)" auto "No cap" "${items[@]}" || return
  [ "$CHOICE" = auto ] && CHOICE=$top
  if echo "$CHOICE" > "$d/max_freq" 2>/dev/null; then msg "GPU capped at $((CHOICE/1000000)) MHz."
  else msg "The driver refused that value."; fi
}

guard() {  # on | off
  systemctl stop otaku-guard.service 2>/dev/null
  systemctl reset-failed otaku-guard.service 2>/dev/null
  [ "$1" = off ] && { msg "Thermal guard off."; return; }
  cat > "$ODIR/guard.sh" <<'G'
#!/bin/bash
capped=0; declare -A old
restore() { local c; for c in "${!old[@]}"; do echo "${old[$c]}" > "$c/scaling_max_freq"; done; capped=0; }
trap 'restore; exit 0' TERM INT
while :; do
  t=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || echo 0)
  if [ "$capped" = 0 ] && [ "$t" -ge 75000 ]; then
    for c in /sys/devices/system/cpu/cpufreq/policy*; do
      old[$c]=$(cat "$c/scaling_max_freq"); echo 1008000 > "$c/scaling_max_freq"
    done
    capped=1
  elif [ "$capped" = 1 ] && [ "$t" -le 65000 ]; then restore
  fi
  sleep 5 & wait $!
done
G
  if systemd-run --unit=otaku-guard /bin/bash "$ODIR/guard.sh" >/dev/null 2>&1
  then msg "Guard on until reboot.\n75 C or hotter: CPU capped at 1008 MHz.\n65 C or cooler: restored."
  else msg "Could not start the guard."; fi
}

logger_on() {
  local d; d=$(batdir)
  [ -n "$d" ] || { msg "No battery found."; return; }
  systemctl stop otaku-batt.timer 2>/dev/null
  systemctl reset-failed otaku-batt.service 2>/dev/null
  cat > "$ODIR/battlog.sh" <<B
#!/bin/bash
echo "\$(date +%s) \$(cat $d/capacity) \$(cat $d/status)" >> "$BLOG"
tail -n 300 "$BLOG" > "$BLOG.tmp" && mv "$BLOG.tmp" "$BLOG"
B
  if systemd-run --unit=otaku-batt --on-active=1s --on-unit-active=5m /bin/bash "$ODIR/battlog.sh" >/dev/null 2>&1
  then msg "Logging every 5 minutes until reboot."
  else msg "Could not start logging."; fi
}

battery() {
  local d full design; d=$(batdir)
  [ -n "$d" ] || { msg "No battery found."; return; }
  clear; printf 'BATTERY\n\nNow: %s%% (%s)\n' "$(cat "$d/capacity")" "$(cat "$d/status" 2>/dev/null)"
  full=$(cat "$d/charge_full" 2>/dev/null); design=$(cat "$d/charge_full_design" 2>/dev/null)
  [ -n "$full" ] && [ "${design:-0}" -gt 0 ] && echo "Health (gauge estimate): $((full*100/design))%"
  if [ -s "$BLOG" ]; then
    awk '$3!="Discharging"{n=0;next} n && $1-t>600{n=0}
         {if(!n){t0=$1;c0=$2;n=1} t=$1;c=$2}
         END{if(n && t-t0>=1800 && c0>c){r=(c0-c)*3600/(t-t0); printf "Drain %.1f%%/hour, about %.1f h left\n",r,c/r}
             else print "Need 30+ minutes of readings on battery."}' "$BLOG"
    echo; tail -n 8 "$BLOG" | while read -r ts cap _; do
      printf '%s %3s%% %s\n' "$(date -d "@$ts" +%H:%M)" "$cap" "$(printf '%*s' $((cap/4)) '' | tr ' ' '#')"
    done
  else echo "Turn logging on for drain rate and time left."; fi
  echo; echo "[press A]"; read -r _
}

while menu "Otaku Power" \
  gpu "GPU clock cap" g1 "Thermal guard ON" g0 "Thermal guard OFF" \
  blog "Start battery logging" bat "Battery report"
do
  case "$CHOICE" in
    gpu) gpu_cap;; g1) guard on;; g0) guard off;;
    blog) logger_on;; bat) battery;;
  esac
done
clear
POWER

# ---------------------------------------------------------------- launcher themes
mk_theme() {  # $1=folder $2=name $3=bg $4=surface $5=elevated $6=text $7=muted $8=accent $9=accent_text
  mkdir -p "$PACK/themes/$1"
  cat > "$PACK/themes/$1/theme.toml" <<EOF
name = "$2"
description = { en = "Otaku OS theme" }
author = "Otaku OS"
version = "1.0.0"
license = "CC BY 4.0"
min_launcher = "0.1.0"
background = "$3"
surface = "$4"
surface_elevated = "$5"
border = "$8"
badge = "$5"
text = "$6"
text_secondary = "$6"
muted = "$7"
dim = "$7"
accent = "$8"
accent_text = "$9"
accent_text_secondary = "$9"
scrim = "#000000CC"
corners = 0
#BG

[view.lista.systems]
title = "screen"
divider = false
summary = false
list = { x = 0.03125, y = 0.2, w = 0.6, h = 0.65, row = 0.083, selected = 0.083, gap = 0.0, font = 0.045, selected_font = 0.045, radius = 0 }

[view.lista.games]
divider = false
list = { x = 0.03125, y = 0.2, w = 0.6, h = 0.65, row = 0.075, selected = 0.075, gap = 0.0, font = 0.038, selected_font = 0.038, radius = 0 }
art = { x = 0.68125, y = 0.2, w = 0.275, h = 0.5, fit = "contain" }
EOF
}
mk_theme otaku-mini  "Otaku Mini"  "#000000" "#000000" "#161616" "#FFFFFF" "#8A8A8A" "#FFFFFF" "#000000"
mk_theme otaku-anime "Otaku Anime" "#140A24" "#1E1038CC" "#35205ACC" "#FFF4FB" "#C3A9D6" "#FF5CBE" "#140A24"

# ---------------------------------------------------------------- installer
cat > "$PACK/install_otaku_os.sh" <<'INST'
#!/bin/bash
# Run on the R36S:  bash /storage/roms/otaku_os_pack/install_otaku_os.sh
set -e
SRC="$(cd "$(dirname "$0")" && pwd)"
[ -d /storage/.config ] || { echo "Run this on the R36S, not the phone."; exit 1; }
. "$SRC/lib.sh"
mkdir -p "$MODDIR" "$ODIR"
cp "$SRC/lib.sh" "$SRC/otaku.gptk" "$ODIR/"
for f in "$SRC"/modules/*.sh; do
  sed 's/\r$//' "$f" > "$MODDIR/$(basename "$f")"
  chmod +x "$MODDIR/$(basename "$f")"
  echo "installed $(basename "$f")"
done
if [ -d "$SRC/themes" ]; then
  mkdir -p /storage/.config/archr-launcher/themes
  cp -r "$SRC"/themes/. /storage/.config/archr-launcher/themes/
  echo "themes installed (Settings > Appearance > Theme)"
fi
mkdir -p /storage/.cache
echo Otaku-OS > /storage/.cache/hostname
kv_set "$(syscfg)" system.hostname Otaku-OS
hostname Otaku-OS 2>/dev/null || true
for c in dialog curl jq unzip iw foot gptokeyb vulkaninfo; do
  command -v $c >/dev/null 2>&1 || echo "note: '$c' not found on PATH"
done
sync
echo "Otaku OS 1.1 installed. Reboot, then open Tools."
INST
chmod +x "$PACK/install_otaku_os.sh" "$PACK"/modules/*.sh
say "Installer pack: $PACK"
}

###############################################################################
# IMAGE BUILD
###############################################################################
install_deps() {
  say "Installing Termux packages..."
  pkg install -y python mtools gzip coreutils >/dev/null || die "pkg install failed"
  if ! command -v fsck.vfat >/dev/null 2>&1; then
    pkg install -y dosfstools >/dev/null 2>&1 || {
      pkg install -y root-repo >/dev/null && pkg install -y dosfstools >/dev/null; } \
      || die "Could not install dosfstools"
  fi
  python -c 'import PIL' 2>/dev/null || pkg install -y python-pillow >/dev/null \
    || die "Could not install Pillow"
}

newest() {  # newest file in $DL matching any of the given name patterns
  local pat args=()
  for pat in "$@"; do args+=(-o -iname "$pat"); done
  find "$DL" -maxdepth 1 -type f \( "${args[@]:1}" \) -printf '%T@ %p\n' 2>/dev/null \
    | sort -rn | head -n1 | cut -d' ' -f2-
}

build_image() {
  local src wall work part start size panel logo list f
  src=$(newest 'ArchR*.img.gz' 'ArchR*.img' 'Arch-R*.img.gz' 'Arch-R*.img')
  [ -n "$src" ] || die "No ArchR*.img.gz or .img in $DL"
  wall=$(newest '*otaku*.png' '*otaku*.jpg' '*otaku*.jpeg' '*wallpaper*.png' '*wallpaper*.jpg' '*wallpaper*.jpeg')
  [ -n "$wall" ] || die "No *otaku* or *wallpaper* png/jpg in $DL"
  say "Base:      $src"
  say "Wallpaper: $wall"
  case "$src" in *clone*) warn "This is the CLONE image. Keeping all DTBs."; REMOVE_CLONE_DTBS=0;; esac

  work=$(mktemp -d "$HOME/otaku.XXXXXX")
  trap "rm -rf '$work' '$OUT.part'" EXIT

  say "Unpacking (needs several GB free)..."
  case "$src" in
    *.gz) gunzip -c "$src" > "$OUT.part" || die "Decompress failed (bad download or no space)";;
    *)    cp "$src" "$OUT.part" || die "Copy failed";;
  esac

  part=$(python - "$OUT.part" <<'PY'
import os, struct, sys
p = sys.argv[1]
with open(p, 'rb') as f:
    mbr = f.read(512)
    if mbr[510:512] != b'\x55\xaa':
        sys.exit("No MBR signature")
    for i in range(4):
        e = mbr[446 + i*16 : 462 + i*16]
        ptype = e[4]
        start, count = struct.unpack('<II', e[8:16])
        if ptype == 0xEE:
            sys.exit("GPT image, not supported")
        if ptype in (0x0B, 0x0C, 0x0E) and count:
            f.seek(start * 512)
            bs = f.read(512)
            if bs[82:87] == b'FAT32' or bs[54:57] == b'FAT':
                off, size = start * 512, count * 512
                if off + size > os.path.getsize(p):
                    sys.exit("Image is truncated")
                print(off, size)
                break
    else:
        sys.exit("No FAT boot partition found")
PY
) || die "Partition table parse failed"
  read -r start size <<< "$part"
  say "Boot partition: offset $start, $((size/1048576)) MB"

  dd if="$OUT.part" of="$work/boot.img" bs=1M iflag=skip_bytes,count_bytes \
     skip="$start" count="$size" status=none

  if ! fsck.vfat -n "$work/boot.img" >"$work/fsck.log" 2>&1; then
    if [ "$FSCK_FIX" = 1 ]; then
      fsck.vfat -a "$work/boot.img" || [ $? -eq 1 ] || die "fsck.vfat could not repair"
    else
      warn "fsck.vfat reports issues (left alone; Arch R warns repairs can boot-loop)."
      warn "To repair anyway: FSCK_FIX=1 bash otaku_os.sh"
    fi
  fi

  export MTOOLS_SKIP_CHECK=1
  list=$(mdir -i "$work/boot.img" -/ -b ::) || die "mtools cannot read the boot partition"

  # Panel: Arch R uses overlays/mipi-panel.dtbo, built from YOUR stock DTB
  panel=$(newest 'mipi-panel.dtbo' 'panel0*.dtbo')
  if [ -n "$panel" ]; then
    grep -qi '^::/overlays/' <<< "$list" || mmd -i "$work/boot.img" ::/overlays
    mcopy -o -i "$work/boot.img" "$panel" ::/overlays/mipi-panel.dtbo
    say "Panel overlay installed from $(basename "$panel")"
  else
    f=$(grep -i 'panel0[^/]*\.dtbo$' <<< "$list" | head -n1 || true)
    if [ -n "$f" ]; then
      mcopy -i "$work/boot.img" "$f" "$work/p0.dtbo"
      mcopy -o -i "$work/boot.img" "$work/p0.dtbo" ::/overlays/mipi-panel.dtbo
      say "Panel 0 overlay set from $f"
    else
      warn "NO PANEL OVERLAY SET. The screen may stay black."
      warn "Make mipi-panel.dtbo at https://arch-r.io/overlay-generator/ , save it to Downloads, rebuild."
    fi
  fi

  # Legacy layout only: replace the default DTB if the user supplies panel0.dtb
  f=$(newest 'panel0.dtb')
  if [ -n "$f" ] && grep -qi 'rk3326-r36s-linux\.dtb$' <<< "$list"; then
    mcopy -o -i "$work/boot.img" "$f" ::/rk3326-r36s-linux.dtb
    say "rk3326-r36s-linux.dtb replaced with your panel0.dtb"
  fi

  if [ "$REMOVE_CLONE_DTBS" = 1 ]; then
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      mdel -i "$work/boot.img" "$f" && say "Removed clone DTB $f"
    done < <(grep -i 'clone[^/]*\.dtb$' <<< "$list" || true)
  fi

  logo="$work/logo.bmp"
  python - "$wall" "$logo" <<'PY' || die "Wallpaper conversion failed"
import sys
from PIL import Image, ImageOps
im = ImageOps.exif_transpose(Image.open(sys.argv[1])).convert('RGBA')
bg = Image.new('RGBA', im.size, (0, 0, 0, 255))
im = Image.alpha_composite(bg, im).convert('RGB')
ImageOps.fit(im, (640, 480), Image.LANCZOS).save(sys.argv[2], 'BMP')
PY
  mcopy -o -i "$work/boot.img" "$logo" ::/logo.bmp || die "logo.bmp did not fit on boot partition"

  [ "$(stat -c %s "$work/boot.img")" = "$size" ] || die "Boot partition size changed"
  dd if="$work/boot.img" of="$OUT.part" bs=1M oflag=seek_bytes seek="$start" conv=notrunc status=none
  sync
  mv "$OUT.part" "$OUT"
  say "Image ready: $OUT"
}

theme_art() {  # your wallpaper becomes the Otaku Anime background
  local wall t="$PACK/themes/otaku-anime"
  wall=$(newest '*otaku*.png' '*otaku*.jpg' '*otaku*.jpeg' '*wallpaper*.png' '*wallpaper*.jpg' '*wallpaper*.jpeg')
  if [ -n "$wall" ] && python -c 'import PIL' 2>/dev/null; then
    mkdir -p "$t/images"
    python - "$wall" "$t/images/background.png" <<'PY' || { warn "Theme background failed"; return 0; }
import sys
from PIL import Image, ImageOps, ImageEnhance
im = ImageOps.exif_transpose(Image.open(sys.argv[1])).convert('RGB')
im = ImageOps.fit(im, (640, 480), Image.LANCZOS)
ImageEnhance.Brightness(im).enhance(0.55).save(sys.argv[2], 'PNG')
PY
    sed -i 's|^#BG$|background_image = "images/background.png"|' "$t/theme.toml"
    say "Anime theme background made from $(basename "$wall")"
  else
    warn "No wallpaper or Pillow: Otaku Anime will use a plain colour."
  fi
}

make_pack
if [ "$PACK_ONLY" = 0 ]; then
  install_deps
  build_image
fi
theme_art
say "Done. Flash the .img, boot once, copy otaku_os_pack to roms/, then run install_otaku_os.sh."

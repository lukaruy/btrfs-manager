#!/bin/bash
set -e

MNT="/mnt/btrfs_admin"
EFI_MNT="/mnt/efi_admin"
TOP_MNT="/mnt/btrfs_top" # ручное монтирование subvolid=5, не снимается при выходе

BASE_ENVS=(
  "angelos:AngelOS"
)

ISOLATED_SYS_SUBVOLS=("root")

DISK=""
UUID=""
EFI_DISK=""
BOOTLOADER=""

find_btrfs_disk() {
  local root_src
  root_src=$(findmnt -no SOURCE / 2>/dev/null | sed 's/\[.*\]//' || true)
  if [[ "$root_src" == /dev/* ]] && [ "$(findmnt -no FSTYPE / 2>/dev/null)" = "btrfs" ]; then
    DISK="$root_src"
    return
  fi

  local part
  for part in $(lsblk -rnpo NAME,FSTYPE | awk '$2=="btrfs"{print $1}'); do
    sudo mkdir -p "$MNT"
    if sudo mount -o subvolid=5 "$part" "$MNT" 2>/dev/null; then
      if [ -d "$MNT/@" ] && [ -f "$MNT/@/etc/fstab" ]; then
        DISK="$part"
        sudo umount "$MNT"
        return
      fi
      sudo umount "$MNT"
    fi
  done

  echo "Ошибка: раздел BTRFS с базовым подтомом @ не найден!"
  exit 1
}

OS_LABEL="Linux"
LABEL_RE="CachyOS|Arch Linux" # названия, по которым узнаём свои записи

# Название системы берётся из os-release базового подтома @
set_os_label() {
  local file id="" name=""
  for file in "$MNT/@/etc/os-release" "$MNT/@/usr/lib/os-release"; do
    [ -f "$file" ] || continue
    id=$(sed -n 's/^ID=//p' "$file" | tr -d "\"'")
    name=$(sed -n 's/^NAME=//p' "$file" | tr -cd 'A-Za-z0-9 ._+!-')
    break
  done
  case "$id" in
  cachyos) OS_LABEL="CachyOS" ;; # как в прежних записях
  *) OS_LABEL="${name:-Linux}" ;;
  esac
  LABEL_RE="CachyOS|Arch Linux|$(printf '%s' "$OS_LABEL" | sed 's/[.+]/\\&/g')"
}

mount_root() {
  [ -z "$DISK" ] && find_btrfs_disk
  sudo mkdir -p "$MNT"
  if ! mountpoint -q "$MNT"; then
    sudo mount -o subvolid=5 "$DISK" "$MNT"
  fi

  set_os_label

  if [ -f "$MNT/@/etc/fstab" ]; then
    UUID=$(awk '$2=="/"{sub(/UUID=/,"",$1); print $1}' "$MNT/@/etc/fstab")
    local efi_uuid
    efi_uuid=$(awk '$2=="/boot" || $2=="/boot/efi"{sub(/UUID=/,"",$1); print $1; exit}' "$MNT/@/etc/fstab")
    if [ -n "$efi_uuid" ]; then
      EFI_DISK="/dev/disk/by-uuid/$efi_uuid"
    fi
  fi

  if [ -z "$EFI_DISK" ]; then
    local boot_src
    boot_src=$(findmnt -no SOURCE /boot 2>/dev/null | sed 's/\[.*\]//' || true)
    [[ "$boot_src" == /dev/* ]] && EFI_DISK="$boot_src"
  fi
}

unmount_all() {
  for d in "$MNT"/@*; do
    [ -d "$d" ] || continue
    mountpoint -q "$d/var/cache" && sudo umount "$d/var/cache" 2>/dev/null || true
    mountpoint -q "$d/boot" && sudo umount "$d/boot" 2>/dev/null || true
  done

  if mountpoint -q "$EFI_MNT"; then
    sudo umount "$EFI_MNT" 2>/dev/null || true
  fi
  sudo rmdir "$EFI_MNT" 2>/dev/null || true

  if mountpoint -q "$MNT"; then
    sudo umount "$MNT" 2>/dev/null || true
  fi
  sudo rmdir "$MNT" 2>/dev/null || true
}

trap unmount_all EXIT

get_efi_dir() {
  local efi_dir="/boot"
  if ! mountpoint -q /boot; then
    [ -z "$EFI_DISK" ] && mount_root
    sudo mkdir -p "$EFI_MNT"
    if ! mountpoint -q "$EFI_MNT"; then
      sudo mount "$EFI_DISK" "$EFI_MNT"
    fi
    efi_dir="$EFI_MNT"
  fi
  echo "$efi_dir"
}

detect_bootloader() {
  local efi_dir
  efi_dir=$(get_efi_dir)
  if sudo test -f "$(get_limine_conf)"; then
    BOOTLOADER="limine"
  elif sudo test -d "$efi_dir/loader/entries"; then
    BOOTLOADER="systemd-boot"
  else
    echo "Ошибка: поддерживаемый загрузчик (Limine или systemd-boot) не найден в $efi_dir!"
    exit 1
  fi
}

get_limine_conf() {
  local efi_dir path
  efi_dir=$(get_efi_dir)
  for path in limine.conf limine/limine.conf EFI/limine/limine.conf EFI/arch-limine/limine.conf EFI/BOOT/limine.conf; do
    if sudo test -f "$efi_dir/$path"; then
      echo "$efi_dir/$path"
      return
    fi
  done
  echo "$efi_dir/limine.conf"
}

ensure_data_subvol() {
  if [ ! -d "$MNT/@data" ]; then
    sudo btrfs subvolume create "$MNT/@data"
  fi
  sudo chown -R 1000:1000 "$MNT/@data"
  mkdir -p "$MNT/@data"/{Downloads,Documents,Pictures,Music,Videos,Projects,Games}
}

setup_snapshots_subvol() {
  local target_root="$1"
  if [ -d "$target_root/.snapshots" ] && ! sudo btrfs subvolume show "$target_root/.snapshots" >/dev/null 2>&1; then
    sudo rm -rf "$target_root/.snapshots"
  fi
  if [ ! -d "$target_root/.snapshots" ]; then
    sudo btrfs subvolume create "$target_root/.snapshots"
    sudo chmod 750 "$target_root/.snapshots"
  fi
}

delete_subvol_recursive() {
  local target="$1"
  local rel="${target#$MNT/}"
  if [ -d "$target" ]; then
    sudo btrfs subvolume list "$MNT" 2>/dev/null | awk '{print $9}' | grep "^${rel}/" | awk '{print length, $0}' | sort -rn | cut -d" " -f2- | while read -r sub; do
      sudo btrfs subvolume delete "$MNT/$sub"
    done
    sudo btrfs subvolume delete "$target"
  fi
}

update_env_fstab() {
  local env="$1"
  local fstab="$MNT/@$env/etc/fstab"

  sudo awk -v e="$env" -v uuid="$UUID" -v iso=" ${ISOLATED_SYS_SUBVOLS[*]} " '
    $1 ~ /^UUID=/ && ($2 == "/" || $2 == "/home" || $2 == "/root" || $2 == "/srv" || $2 == "/var/tmp" || $2 == "/var/log" || $2 == "/var/cache" || $2 == "/data") {
        $1 = "UUID=" uuid
    }
    $2 == "/"        { sub(/subvol=\/?@[^,]*/, "subvol=/@" e) }
    $2 == "/home"    { sub(/subvol=\/?@[^,]*/, "subvol=/@home_" e) }
    $2 == "/root"    { if (index(iso, " root ")) sub(/subvol=\/?@[^,]*/, "subvol=/@root_" e); else sub(/subvol=\/?@[^,]*/, "subvol=/@root") }
    $2 == "/srv"     { if (index(iso, " srv "))  sub(/subvol=\/?@[^,]*/, "subvol=/@srv_" e);  else sub(/subvol=\/?@[^,]*/, "subvol=/@srv") }
    $2 == "/var/tmp" { if (index(iso, " tmp "))  sub(/subvol=\/?@[^,]*/, "subvol=/@tmp_" e);  else sub(/subvol=\/?@[^,]*/, "subvol=/@tmp") }
    $2 == "/var/log" { if (index(iso, " log "))  sub(/subvol=\/?@[^,]*/, "subvol=/@log_" e);  else sub(/subvol=\/?@[^,]*/, "subvol=/@log") }
    { print }
    ' "$fstab" | sudo tee "${fstab}.tmp" >/dev/null
  sudo mv "${fstab}.tmp" "$fstab"

  sudo mkdir -p "$MNT/@$env/data"
  if ! grep -qE "subvol=/?@data" "$fstab"; then
    echo "UUID=$UUID  /data  btrfs  subvol=/@data,defaults,noatime,compress=zstd  0 0" | sudo tee -a "$fstab" >/dev/null
  fi
}

create_env_subvols() {
  local env="$1"
  local src="${2:-base}"
  local src_root="@"
  local src_home="@home"

  if [ "$src" != "base" ]; then
    src_root="@$src"
    src_home="@home_$src"
  fi

  if [ ! -d "$MNT/$src_root" ]; then
    echo "Ошибка: исходный подтом $src_root не найден!"
    exit 1
  fi

  ensure_data_subvol

  if [ ! -d "$MNT/@$env" ]; then
    sudo btrfs subvolume snapshot "$MNT/$src_root" "$MNT/@$env"
  fi
  if [ ! -d "$MNT/@home_$env" ]; then
    sudo btrfs subvolume snapshot "$MNT/$src_home" "$MNT/@home_$env"
  fi

  for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
    local src_sys="@$sub"
    if [ "$src" != "base" ] && [ -d "$MNT/@${sub}_${src}" ]; then
      src_sys="@${sub}_${src}"
    fi
    if [ -d "$MNT/$src_sys" ] && [ ! -d "$MNT/@${sub}_${env}" ]; then
      sudo btrfs subvolume snapshot "$MNT/$src_sys" "$MNT/@${sub}_${env}"
    fi
  done

  setup_snapshots_subvol "$MNT/@$env"
  update_env_fstab "$env"

  local user_dir
  user_dir=$(ls "$MNT/@home_$env" | head -n 1)
  if [ -n "$user_dir" ]; then
    for folder in Downloads Documents Pictures Music Videos Projects; do
      sudo rm -rf "$MNT/@home_$env/$user_dir/$folder"
      sudo ln -s "/data/$folder" "$MNT/@home_$env/$user_dir/$folder"
    done
    sudo chown -h -R 1000:1000 "$MNT/@home_$env/$user_dir"
  fi
}

add_limine_entry() {
  local env="$1"
  local title="${2:-$env}"
  local conf
  conf=$(get_limine_conf)

  if sudo grep -qE "rootflags=([^ ]*,)?subvol=/?@$env([ ,]|$)" "$conf"; then
    echo "Запись для @$env уже есть в $conf"
    return
  fi

  sudo cp "$conf" "${conf}.bak"

  sudo python3 - "$conf" "$env" "$title" "$OS_LABEL" <<'PY'
import re, sys
conf, env, title, label = sys.argv[1:]
text = open(conf).read()
base = re.compile(r'(rootflags=(?:\S*,)?subvol=)/?@(?=[ ,]|$)', re.M)

# делим конфиг на блоки по заголовкам, шаблон - первый блок основной системы
blocks = [[]]
for line in text.splitlines():
    s = line.strip()
    if s.startswith('/'):
        blocks.append([])
    elif s and not s.startswith('#'):
        blocks[-1].append(s)
body = next((b for b in blocks[1:] if any(base.search(l) for l in b)), None)
if body is None:
    sys.exit('Ошибка: в limine.conf нет записи с rootflags=subvol=/@, запись не добавлена')

out = []
for l in body:
    if l.startswith(('path:', 'kernel_path:', 'module_path:')):
        l = l.split('#')[0]
    out.append('        ' + base.sub(lambda m: m.group(1) + '/@' + env, l))
entry = f'    //{label} ({title})\n' + '\n'.join(out) + '\n\n'

m = re.search(r'^/\+(?:4 )?Environments[ \t]*\n', text, re.M)
if m:
    text = text[:m.end()] + entry + text[m.end():]
elif '/+Other systems and bootloaders' in text:
    text = text.replace('/+Other systems and bootloaders', '/+Environments\n' + entry + '/+Other systems and bootloaders', 1)
else:
    text = text.rstrip('\n') + '\n\n/+Environments\n' + entry
open(conf, 'w').write(text)
PY
  echo "Пункт '$OS_LABEL ($title)' добавлен в $conf"
}

remove_limine_entry() {
  local env="$1"
  local conf
  conf=$(get_limine_conf)

  sudo cp "$conf" "${conf}.bak"

  sudo python3 - "$conf" "$env" "$LABEL_RE" <<'PY'
import re, sys
conf, env, labels = sys.argv[1:]
mine = re.compile(r'rootflags=(?:\S*,)?subvol=/?@' + re.escape(env) + r'(?=[ ,]|$)', re.M)
chunks = [[]]
for line in open(conf):
    if line.strip().startswith('/'):
        chunks.append([])
    chunks[-1].append(line)
with open(conf, 'w') as f:
    for c in chunks:
        ours = c and re.match(r'\s*//(?:' + labels + r') \(', c[0])
        if not (ours and mine.search(''.join(c))):
            f.writelines(c)
PY
  echo "Запись для @$env удалена из $conf"
}

add_systemd_boot_entry() {
  local env="$1"
  local title="${2:-$env}"
  local efi_dir
  efi_dir=$(get_efi_dir)
  local entries_dir="$efi_dir/loader/entries"
  local target_file="$entries_dir/cachyos-${env}.conf"

  if sudo test -f "$target_file"; then
    echo "Запись для @$env уже есть в $target_file"
    return
  fi

  local base_entry=""
  local f
  for f in $(sudo find "$entries_dir" -maxdepth 1 -name '*.conf' | sort); do
    if sudo grep -qE "rootflags=([^ ]*,)?subvol=/?@([ ,]|$)" "$f"; then
      base_entry="$f"
      break
    fi
  done

  if [ -z "$base_entry" ]; then
    echo "Ошибка: базовый файл записи с rootflags=subvol=/@ не найден в $entries_dir!"
    exit 1
  fi

  # разделитель # : символ | занят внутри регулярного выражения
  local safe_title
  safe_title=$(printf '%s' "$title" | sed 's/[\\&#]/\\&/g')
  sudo cp "$base_entry" "$target_file"
  if ! sudo sed -i -E "s#^title .*#title $OS_LABEL ($safe_title)#; s#(rootflags=([^ ]*,)?subvol=)/?@([ ,]|$)#\1/@${env}\3#g" "$target_file"; then
    sudo rm -f "$target_file"
    echo "Ошибка: не удалось создать запись для @$env"
    exit 1
  fi
  echo "Запись '$OS_LABEL ($title)' создана в $target_file"
}

remove_systemd_boot_entry() {
  local env="$1"
  local efi_dir
  efi_dir=$(get_efi_dir)
  local entries_dir="$efi_dir/loader/entries"
  local target_file="$entries_dir/cachyos-${env}.conf"

  if sudo test -f "$target_file"; then
    sudo rm -f "$target_file"
    echo "Файл записи $target_file удалён."
  else
    local f
    for f in $(sudo find "$entries_dir" -maxdepth 1 -name '*.conf' | sort); do
      if sudo grep -qE "rootflags=([^ ]*,)?subvol=/?@${env}([ ,]|$)" "$f"; then
        sudo rm -f "$f"
        echo "Файл записи $f удалён."
      fi
    done
  fi
}

rebuild_systemd_boot_entries() {
  local entries_dir env item f title
  entries_dir="$(get_efi_dir)/loader/entries"

  # Без базовой записи восстановить нечего: проверяем до удаления
  if ! sudo grep -rqE "rootflags=([^ ]*,)?subvol=/?@([ ,]|$)" "$entries_dir"; then
    echo "Ошибка: базовая запись с rootflags=subvol=/@ не найдена в $entries_dir. Ничего не удалено."
    exit 1
  fi

  for env in $(get_all_envs); do
    # пропускаем подтома, которые не являются системами
    [ -f "$MNT/@$env/etc/fstab" ] || continue

    # сохраняем прежнее название из меню загрузчика
    title=""
    f="$entries_dir/cachyos-${env}.conf"
    if sudo test -f "$f"; then
      title=$(sudo sed -n -E "s/^title ($LABEL_RE) \\((.*)\\)$/\\2/p" "$f")
    fi
    if [ -z "$title" ]; then
      title="$env"
      for item in "${BASE_ENVS[@]}"; do
        [ "${item%%:*}" = "$env" ] && title="${item##*:}"
      done
    fi

    remove_systemd_boot_entry "$env"
    add_systemd_boot_entry "$env" "$title"
  done
}

rebuild_limine_entries() {
  local conf env item title
  conf=$(get_limine_conf)

  if ! sudo grep -qE "rootflags=([^ ]*,)?subvol=/?@([ ,]|$)" "$conf"; then
    echo "Ошибка: запись с rootflags=subvol=/@ не найдена в $conf. Ничего не изменено."
    exit 1
  fi

  for env in $(get_all_envs); do
    [ -f "$MNT/@$env/etc/fstab" ] || continue

    title=$(sudo awk -v head="^[[:space:]]*//($LABEL_RE) [(]" -v re="rootflags=([^ ]*,)?subvol=/?@${env}([ ,]|$)" '
      $0 ~ head { t = $0; sub(/^[^(]*\(/, "", t); sub(/\)[[:space:]]*$/, "", t); next }
      /^[[:space:]]*\// { t = "" }
      t != "" && $0 ~ re { print t; exit }
    ' "$conf")
    if [ -z "$title" ]; then
      title="$env"
      for item in "${BASE_ENVS[@]}"; do
        [ "${item%%:*}" = "$env" ] && title="${item##*:}"
      done
    fi

    remove_limine_entry "$env"
    add_limine_entry "$env" "$title"
  done
}

add_boot_entry() {
  [ -z "$BOOTLOADER" ] && detect_bootloader
  if [ "$BOOTLOADER" = "limine" ]; then
    add_limine_entry "$1" "$2"
  elif [ "$BOOTLOADER" = "systemd-boot" ]; then
    add_systemd_boot_entry "$1" "$2"
  fi
}

remove_boot_entry() {
  [ -z "$BOOTLOADER" ] && detect_bootloader
  if [ "$BOOTLOADER" = "limine" ]; then
    remove_limine_entry "$1"
  elif [ "$BOOTLOADER" = "systemd-boot" ]; then
    remove_systemd_boot_entry "$1"
  fi
}

warn_sdboot_manage() {
  [ "$BOOTLOADER" = "systemd-boot" ] || return 0
  local root conf
  for root in "$MNT"/@ $(get_all_envs | sed "s|^|$MNT/@|"); do
    conf="$root/etc/sdboot-manage.conf"
    [ -f "$conf" ] || continue
    if ! sudo grep -qE "^[[:space:]]*REMOVE_EXISTING=[\"']?no" "$conf"; then
      echo "ВНИМАНИЕ: в ${root#$MNT/} sdboot-manage может удалить записи окружений."
      echo "  Задайте REMOVE_EXISTING=\"no\" в /etc/sdboot-manage.conf этой системы."
    fi
  done
}

get_all_envs() {
  for dir in "$MNT"/@*; do
    [ -d "$dir" ] || continue
    local name
    name=$(basename "$dir")
    case "$name" in
    @ | @home | @home_* | @data | @backups | @cache | @cache_* | @log | @log_* | @root | @root_* | @srv | @srv_* | @tmp | @tmp_*)
      continue
      ;;
    *)
      echo "${name#@}"
      ;;
    esac
  done
}

backup_single_target() {
  local target="$1"
  local snap_dir="$2"

  if [ "$target" = "base" ]; then
    [ -d "$MNT/@" ] || {
      echo "Ошибка: подтом @ не найден!"; exit 1
    }
    sudo btrfs subvolume snapshot -r "$MNT/@" "$snap_dir/@"
    [ -d "$MNT/@home" ] && sudo btrfs subvolume snapshot -r "$MNT/@home" "$snap_dir/@home"
    for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
      [ -d "$MNT/@$sub" ] && sudo btrfs subvolume snapshot -r "$MNT/@$sub" "$snap_dir/@$sub"
    done
  else
    [ -d "$MNT/@$target" ] || {
      echo "Ошибка: окружение '@$target' не найдено!"; exit 1
    }
    sudo btrfs subvolume snapshot -r "$MNT/@$target" "$snap_dir/@$target"
    [ -d "$MNT/@home_$target" ] && sudo btrfs subvolume snapshot -r "$MNT/@home_$target" "$snap_dir/@home_$target"
    for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
      [ -d "$MNT/@${sub}_${target}" ] && sudo btrfs subvolume snapshot -r "$MNT/@${sub}_${target}" "$snap_dir/@${sub}_${target}"
    done
  fi
}

# ---------- Интерактивное меню ----------

ask() {
  read -rp "$1" ANSWER || exit 0
}

confirm() {
  ask "$1 [y/N]: "
  [[ "$ANSWER" =~ ^([yY]|[дД])$ ]]
}

mouse_on() {
  stty -echo 2>/dev/null || true
  printf '\e[?1003h\e[?1006h'
}
mouse_off() {
  printf '\e[?1006l\e[?1003l'
  stty echo 2>/dev/null || true
}

# center "текст" ширина_экрана [атрибут]: строка по центру, остаток строки очищается
center() {
  local pad=$((($2 - ${#1}) / 2))
  [ "$pad" -lt 0 ] && pad=0
  printf '%*s\e[%sm%s\e[0m\e[K\n' "$pad" "" "${3:-0}" "$1"
}

# choose "Заголовок" вариант...  -> результат в CHOICE, 1 = назад
# Стрелки или колесо — выбор, Enter или клик — подтвердить, q / ← — назад
choose() {
  local header="$1" i key rest cur=0
  shift
  if [ $# -eq 0 ]; then
    ask "Выбирать не из чего. Нажмите Enter..."
    return 1
  fi
  local items=("$@")
  local drawn=-1 top=0
  clear 2>/dev/null || true
  while true; do
   if [ "$cur" -ne "$drawn" ]; then
    drawn=$cur
    local rows="" cols="" hint width=0 n item line
    read -r rows cols < <(stty size 2>/dev/null) || true
    rows=${rows:-24}
    cols=${cols:-80}
    hint="↑/↓/колесо — выбор, Enter/клик — ОК, ←/q — назад"

    # ширина полосы выделения — по самому длинному пункту
    for item in "${items[@]}"; do
      [ "${#item}" -gt "$width" ] && width=${#item}
    done
    width=$((width + 6))

    # отступ сверху (меню: заголовок, пустая, пункты, пустая, подсказка)
    top=$(((rows - ${#items[@]} - 5) / 2))
    [ "$top" -lt 0 ] && top=0

    printf '\e[H'
    for ((n = 0; n < top; n++)); do printf '\e[K\n'; done
    center "$header" "$cols"
    printf '\e[K\n'
    for i in "${!items[@]}"; do
      item="${items[$i]}"
      # текст по левому краю, сам блок — по центру экрана
      printf -v line '   %s%*s' "$item" "$((width - ${#item} - 3))" ""
      if [ "$i" -eq "$cur" ]; then
        center " > ${line:3}" "$cols" 7
      else
        center "$line" "$cols"
      fi
    done
    printf '\e[K\n'
    center "$hint" "$cols"
    printf '\e[J'
    mouse_on
   fi

    IFS= read -rsn1 key || { mouse_off; exit 0; }
    if [ "$key" = $'\e' ]; then
      rest=""
      IFS= read -rsn2 -t 0.2 rest || true
      key+="$rest"
    fi

    # Событие мыши (SGR): ESC [ < кнопка ; x ; y M|m
    if [ "$key" = $'\e[<' ]; then
      local ev="" ch="" btn x y row
      while IFS= read -rsn1 -t 0.2 ch; do
        ev+="$ch"
        [[ "$ch" == [Mm] ]] && break
      done
      IFS=';' read -r btn x y <<<"${ev%[Mm]}"
      case "$btn" in
      32 | 35) # движение мыши: подсветить пункт под курсором
        row=$((y - 3 - top))
        if [ "$row" -ge 0 ] && [ "$row" -lt "${#items[@]}" ]; then
          cur=$row
        fi
        continue
        ;;
      64) key=$'\e[A' ;;
      65) key=$'\e[B' ;;
      0)
        # строки: 1 — заголовок, 2 — пустая, с 3-й — пункты
        row=$((y - 3 - top))
        if [[ "$ev" == *m ]] && [ "$row" -ge 0 ] && [ "$row" -lt "${#items[@]}" ]; then
          cur=$row
          key=""
        else
          continue
        fi
        ;;
      *) continue ;;
      esac
    fi

    case "$key" in
    $'\e[A' | $'\eOA' | k) cur=$(((cur - 1 + ${#items[@]}) % ${#items[@]})) ;;
    $'\e[B' | $'\eOB' | j) cur=$(((cur + 1) % ${#items[@]})) ;;
    $'\e[D' | $'\eOD' | q)
      mouse_off
      return 1
      ;;
    "")
      mouse_off
      CHOICE="${items[$cur]}"
      CHOICE_IDX=$cur
      return 0
      ;;
    esac
  done
}

# Списки читаем и сразу размонтируем: команда запускается отдельным процессом
load_lists() {
  mount_root
  ENVS=($(get_all_envs))
  SNAPS=()
  local d
  for d in "$MNT/@backups"/*; do
    [ -d "$d" ] && SNAPS+=("$(basename "$d")")
  done
  unmount_all
}

load_snap_targets() {
  mount_root
  TARGETS=()
  local d name
  for d in "$MNT/@backups/$1"/@*; do
    [ -d "$d" ] || continue
    name=$(basename "$d")
    case "$name" in
    @) TARGETS+=("base") ;;
    @home | @home_* | @root | @root_* | @srv | @srv_* | @tmp | @tmp_* | @log | @log_*) ;;
    *) TARGETS+=("${name#@}") ;;
    esac
  done
  unmount_all
}

run_cmd() {
  echo
  bash "$0" "$@" || echo "Команда завершилась с ошибкой."
  ask "Нажмите Enter, чтобы вернуться в меню..."
}

menu_add() {
  local name title
  ask "Имя подтома (латиница, цифры, - _; пусто = назад): "
  name="$ANSWER"
  [ -z "$name" ] && return
  if ! [[ "$name" =~ ^[A-Za-z0-9_-]+$ ]] || [[ "$name" =~ ^(base|data|backups|cache|home|root|srv|tmp|log)(_.*)?$ ]]; then
    ask "Недопустимое имя. Нажмите Enter..."
    return
  fi
  ask "Название в меню загрузчика [$name]: "
  title="${ANSWER:-$name}"
  if [[ "$title" == *[\'\"\\\|\&\$\{\}]* ]]; then
    ask "Название без кавычек и спецсимволов. Нажмите Enter..."
    return
  fi
  load_lists
  choose "Откуда клонировать?" base "${ENVS[@]}" || return 0
  run_cmd add "$name" "$title" "$CHOICE"
}

menu_reset() {
  local env
  load_lists
  choose "Какое окружение сбросить?" "${ENVS[@]}" || return 0
  env="$CHOICE"
  choose "Из какого источника?" base "${ENVS[@]}" || return 0
  if [ "$CHOICE" = "$env" ]; then
    ask "Источник совпадает с целью: так окружение будет потеряно. Нажмите Enter..."
    return
  fi
  confirm "Все данные @$env и @home_$env будут удалены. Продолжить?" || return 0
  run_cmd reset "$env" "$CHOICE"
}

menu_remove() {
  load_lists
  choose "Какое окружение удалить?" "${ENVS[@]}" || return 0
  confirm "Удалить '@$CHOICE' со всеми подтомами безвозвратно?" || return 0
  run_cmd remove "$CHOICE"
}

menu_backup() {
  load_lists
  choose "Что сохранить?" "всё" base "${ENVS[@]}" || return 0
  if [ "$CHOICE" = "всё" ]; then
    run_cmd backup
  else
    run_cmd backup "$CHOICE"
  fi
}

menu_restore() {
  local snap
  load_lists
  choose "Из какого снимка?" "${SNAPS[@]}" || return 0
  snap="$CHOICE"
  load_snap_targets "$snap"
  choose "Что восстановить?" "${TARGETS[@]}" || return 0
  confirm "Текущее состояние '$CHOICE' будет заменено снимком $snap. Продолжить?" || return 0
  run_cmd restore "$snap" "$CHOICE"
}

mount_top() {
  if mountpoint -q "$TOP_MNT"; then
    echo "Уже смонтировано: $TOP_MNT"
    return
  fi
  if [ -z "$DISK" ]; then
    find_btrfs_disk
  fi
  sudo mkdir -p "$TOP_MNT"
  sudo mount -o ro,subvolid=5 "$DISK" "$TOP_MNT"
  echo "Смонтировано (только чтение): $TOP_MNT"
  echo "Резервные копии: $TOP_MNT/@backups"
}

umount_top() {
  if ! mountpoint -q "$TOP_MNT"; then
    echo "Не смонтировано."
    return
  fi
  if ! sudo umount "$TOP_MNT"; then
    echo "Ошибка: закройте файлы и выйдите из $TOP_MNT, затем повторите."
    exit 1
  fi
  sudo rmdir "$TOP_MNT"
  echo "Размонтировано."
}

# Разовая перезагрузка в выбранное окружение (только systemd-boot)
reboot_into() {
  local env="$1" dir entry="" f
  mount_root
  detect_bootloader
  if [ "$BOOTLOADER" != "systemd-boot" ]; then
    echo "Ошибка: быстрая перезагрузка работает только с systemd-boot."
    exit 1
  fi
  dir="$(get_efi_dir)/loader/entries"

  if [ "$env" = "base" ]; then
    # сначала обычная запись CachyOS, потом любая другая видимая запись @
    for f in "$dir/linux-cachyos.conf" $(sudo find "$dir" -maxdepth 1 -name '*.conf' | sort); do
      sudo grep -qE "rootflags=([^ ]*,)?subvol=/?@([ ,]|$)" "$f" 2>/dev/null || continue
      sudo grep -qE "^architecture " "$f" && continue
      entry="$f"
      break
    done
  elif sudo test -f "$dir/cachyos-${env}.conf"; then
    entry="$dir/cachyos-${env}.conf"
  fi

  if [ -z "$entry" ]; then
    echo "Ошибка: в загрузчике нет видимой записи для '$env'."
    exit 1
  fi
  entry="${entry##*/}"
  unmount_all
  echo "Перезагрузка в $entry..."
  sudo systemctl reboot --boot-loader-entry="$entry"
}

menu_reboot() {
  load_lists
  choose "В какое окружение перезагрузиться?" base "${ENVS[@]}" || return 0
  confirm "Сохраните работу. Перезагрузиться в '$CHOICE' сейчас?" || return 0
  run_cmd reboot "$CHOICE"
}

delete_backup() {
  local name="$1" dir sub
  # только одно имя папки: без путей, чтобы не выйти за пределы @backups
  if [ -z "$name" ] || [[ "$name" == */* || "$name" == .* ]]; then
    echo "Ошибка: недопустимое имя снимка '$name'."
    exit 1
  fi
  mount_root
  dir="$MNT/@backups/$name"
  if [ ! -d "$dir" ]; then
    echo "Ошибка: снимок '$name' не найден."
    exit 1
  fi
  for sub in "$dir"/@*; do
    delete_subvol_recursive "$sub"
  done
  if ! sudo rmdir "$dir"; then
    echo "Подтома удалены, но в $name остались другие файлы."
    exit 1
  fi
  echo "Снимок $name удалён."
}

menu_delete_backup() {
  load_lists
  choose "Какой снимок удалить?" "${SNAPS[@]}" || return 0
  confirm "Удалить снимок $CHOICE безвозвратно?" || return 0
  run_cmd delete-backup "$CHOICE"
}

main_menu() {
  trap 'mouse_off; exit 130' INT TERM
  while true; do
    local top_item="Смонтировать subvolid=5"
    mountpoint -q "$TOP_MNT" && top_item="Размонтировать subvolid=5"
    choose "=== Менеджер BTRFS: CachyOS / Arch ===" \
      "Список окружений и снимков" \
      "Добавить окружение" \
      "Сбросить окружение" \
      "Удалить окружение" \
      "Сделать резервный снимок" \
      "Восстановить из снимка" \
      "Синхронизация с обновлением системы" \
      "Синхронизация без обновления" \
      "Первичная разметка (init)" \
      "Разделить системные подтома" \
      "Исправить fstab" \
      "Пересобрать записи загрузчика" \
      "Исправить .snapshots" \
      "$top_item" \
      "Перезагрузиться в окружение" \
      "Удалить резервный снимок" \
      "Выход" || exit 0
    case "$((CHOICE_IDX + 1))" in
    1) run_cmd list ;;
    2) menu_add ;;
    3) menu_reset ;;
    4) menu_remove ;;
    5) menu_backup ;;
    6) menu_restore ;;
    7) confirm "Обновить пакеты во всех системах?" && run_cmd sync || true ;;
    8) run_cmd sync --rebuild-only ;;
    9) confirm "Запустить первичную разметку?" && run_cmd init || true ;;
    10) confirm "Разделить системные подтома и переписать fstab?" && run_cmd split-sys || true ;;
    11) run_cmd fix-fstab ;;
    12) confirm "Записи загрузчика будут пересозданы. Продолжить?" && run_cmd rebuild-boot || true ;;
    13) run_cmd fix ;;
    14)
      if mountpoint -q "$TOP_MNT"; then
        run_cmd umount
      else
        run_cmd mount
      fi
      ;;
    15) menu_reboot ;;
    16) menu_delete_backup ;;
    17) exit 0 ;;
    esac
  done
}

case "$1" in
add | reset | remove)
  if [[ "$2" =~ ^(base|data|backups|cache|snapshots|swap|pkg|home|root|srv|tmp|log)(_.*)?$ || "$2" == @* || "$2" == */* ]]; then
    echo "Ошибка: '$2' — служебное имя, это не окружение."
    exit 1
  fi
  ;;
esac

case "$1" in
"" | menu)
  main_menu
  ;;

init)
  mount_root
  detect_bootloader
  sudo rmdir "$MNT/boot_efi" 2>/dev/null || true
  ensure_data_subvol

  for item in "${BASE_ENVS[@]}"; do
    env="${item%%:*}"
    title="${item##*:}"
    create_env_subvols "$env" "base"
    add_boot_entry "$env" "$title"
  done

  echo "=== SUBVOLUMES ==="
  sudo btrfs subvolume list "$MNT"
  echo "=== BOOTLOADER ($BOOTLOADER) ==="
  if [ "$BOOTLOADER" = "limine" ]; then
    sudo tail -n 45 "$(get_limine_conf)"
  else
    sudo ls -la "$(get_efi_dir)/loader/entries"
  fi
  echo "Готово: окружения, @data, .snapshots и загрузчик ($BOOTLOADER) настроены (UUID: $UUID)."
  warn_sdboot_manage
  ;;

reset)
  ENV="$2"
  SOURCE="${3:-base}"
  if [ -z "$ENV" ] || [ "$ENV" = "base" ] || [ "$ENV" = "data" ] || [ "$ENV" = "backups" ]; then
    echo "Использование: bash $0 reset <имя_окружения> [источник: base|kde|...]"
    exit 1
  fi
  CURRENT_SUB=$(findmnt -no OPTIONS / 2>/dev/null | grep -oE 'subvol=/@[^,]+' | sed 's|subvol=/@||' || true)
  if [ "$CURRENT_SUB" = "$ENV" ]; then
    echo "Ошибка: нельзя сбросить окружение '@$ENV', в которое вы сейчас загружены! Загрузитесь в другое или в Live-сессию."
    exit 1
  fi
  mount_root
  SRC_ROOT="@$SOURCE"
  SRC_HOME="@home_$SOURCE"
  if [ "$SOURCE" = "base" ]; then
    SRC_ROOT="@"
    SRC_HOME="@home"
  fi
  if [ "$SOURCE" = "$ENV" ] || [ ! -d "$MNT/$SRC_ROOT" ] || [ ! -d "$MNT/$SRC_HOME" ]; then
    echo "Ошибка: источник '$SOURCE' не подходит. Ничего не удалено."
    exit 1
  fi
  delete_subvol_recursive "$MNT/@$ENV"
  delete_subvol_recursive "$MNT/@home_$ENV"
  for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
    delete_subvol_recursive "$MNT/@${sub}_${ENV}"
  done
  create_env_subvols "$ENV" "$SOURCE"
  echo "Готово: окружение '@$ENV' сброшено до чистого '$SOURCE' (запись в загрузчике сохранена)."
  ;;

split-sys)
  mount_root
  for env in $(get_all_envs); do
    for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
      if [ -d "$MNT/@$sub" ] && [ ! -d "$MNT/@${sub}_${env}" ]; then
        sudo btrfs subvolume snapshot "$MNT/@$sub" "$MNT/@${sub}_${env}"
      fi
    done
    update_env_fstab "$env"
    echo "Системные подтома (${ISOLATED_SYS_SUBVOLS[*]}) разделены для @$env"
  done
  echo "Готово: во всех окружениях настроены выбранные системные подтома."
  ;;

fix-fstab)
  mount_root
  for env in $(get_all_envs); do
    update_env_fstab "$env"
    echo "Проверен и исправлен fstab для @$env (UUID: $UUID)"
  done
  ;;

rebuild-boot | rebuild-limine)
  mount_root
  detect_bootloader
  if [ "$BOOTLOADER" = "limine" ]; then
    rebuild_limine_entries
  else
    rebuild_systemd_boot_entries
  fi
  echo "=== ПРОВЕРКА ЗАГРУЗЧИКА ($BOOTLOADER) ==="
  if [ "$BOOTLOADER" = "limine" ]; then
    sudo tail -n 45 "$(get_limine_conf)"
  else
    sudo ls -la "$(get_efi_dir)/loader/entries"
  fi
  warn_sdboot_manage
  ;;

add)
  ENV="$2"
  TITLE="${3:-$ENV}"
  SOURCE="${4:-base}"
  if [ -z "$ENV" ]; then
    echo "Использование: bash $0 add <имя_подтома> [\"Название в меню\"] [источник: base|kde|...]"
    exit 1
  fi
  mount_root
  create_env_subvols "$ENV" "$SOURCE"
  add_boot_entry "$ENV" "$TITLE"
  echo "Готово: окружение '@$ENV' (клон '$SOURCE') создано и добавлено в $BOOTLOADER."
  warn_sdboot_manage
  ;;

remove)
  ENV="$2"
  if [ -z "$ENV" ] || [ "$ENV" = "base" ] || [ "$ENV" = "data" ] || [ "$ENV" = "backups" ]; then
    echo "Использование: bash $0 remove <имя_окружения>"
    exit 1
  fi
  CURRENT_SUB=$(findmnt -no OPTIONS / 2>/dev/null | grep -oE 'subvol=/@[^,]+' | sed 's|subvol=/@||' || true)
  if [ "$CURRENT_SUB" = "$ENV" ]; then
    echo "Ошибка: нельзя удалить окружение '@$ENV', в которое вы сейчас загружены! Загрузитесь в другое."
    exit 1
  fi
  mount_root
  delete_subvol_recursive "$MNT/@$ENV"
  delete_subvol_recursive "$MNT/@home_$ENV"
  for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
    delete_subvol_recursive "$MNT/@${sub}_${ENV}"
  done
  remove_boot_entry "$ENV"
  echo "Готово: окружение '@$ENV' и все его подтома полностью удалены."
  ;;

fix)
  mount_root
  for env in $(get_all_envs); do
    setup_snapshots_subvol "$MNT/@$env"
  done
  echo "Готово: подтома .snapshots проверены во всех окружениях: $(get_all_envs | tr '\n' ' ')"
  ;;

backup)
  TARGET="$2"
  mount_root
  DATE=$(date +%Y-%m-%d_%H-%M)
  if [ ! -d "$MNT/@backups" ]; then
    sudo btrfs subvolume create "$MNT/@backups"
  fi

  if [ -n "$TARGET" ]; then
    SNAP_NAME="${DATE}_${TARGET}"
    [ -d "$MNT/@backups/$SNAP_NAME" ] && SNAP_NAME="${DATE}_${TARGET}_$(date +%S)"
    sudo mkdir -p "$MNT/@backups/$SNAP_NAME"
    backup_single_target "$TARGET" "$MNT/@backups/$SNAP_NAME"
    echo "Готово: окружение '$TARGET' сохранено в @backups/$SNAP_NAME"
  else
    SNAP_NAME="$DATE"
    [ -d "$MNT/@backups/$SNAP_NAME" ] && SNAP_NAME="${DATE}_$(date +%S)"
    sudo mkdir -p "$MNT/@backups/$SNAP_NAME"
    backup_single_target "base" "$MNT/@backups/$SNAP_NAME"
    for env in $(get_all_envs); do
      backup_single_target "$env" "$MNT/@backups/$SNAP_NAME"
    done
    echo "Готово: резерв и все окружения ($(get_all_envs | tr '\n' ' ')) сохранены в @backups/$SNAP_NAME"
  fi
  ;;

list)
  mount_root
  detect_bootloader
  echo "Раздел BTRFS: $DISK (UUID: $UUID)"
  echo "Раздел EFI:   $EFI_DISK (Загрузчик: $BOOTLOADER)"
  echo "Активные окружения: $(get_all_envs | tr '\n' ' ')"
  echo "Доступные снимки в @backups:"
  if [ -d "$MNT/@backups" ] && [ -n "$(ls -A "$MNT/@backups" 2>/dev/null)" ]; then
    for snap in "$MNT/@backups"/*; do
      [ -d "$snap" ] || continue
      sname=$(basename "$snap")
      roots=$(ls -1 "$snap" 2>/dev/null | grep -vE '^@(home|root|srv|tmp|log)' | tr '\n' ' ')
      echo "  $sname  [ $roots]"
    done
  else
    echo "  Снимков пока нет."
  fi
  ;;

restore)
  DATE="$2"
  TARGET="$3"
  if [ -z "$DATE" ] || [ -z "$TARGET" ]; then
    echo "Использование: bash $0 restore <ДАТА_СНИМКА> <имя_окружения|base>"
    exit 1
  fi
  CURRENT_SUB=$(findmnt -no OPTIONS / 2>/dev/null | grep -oE 'subvol=/@[^,]+' | sed 's|subvol=/@||' || true)
  if [ "$CURRENT_SUB" = "$TARGET" ] || { [ "$TARGET" = "base" ] && [ "$CURRENT_SUB" = "" ]; }; then
    echo "Ошибка: нельзя откатить окружение '$TARGET', в которое вы сейчас загружены! Загрузитесь в другое."
    exit 1
  fi
  mount_root

  if [ "$TARGET" = "base" ]; then
    ROOT_SUB="@"
    HOME_SUB="@home"
  else
    ROOT_SUB="@$TARGET"
    HOME_SUB="@home_$TARGET"
  fi

  if [ ! -d "$MNT/@backups/$DATE/$ROOT_SUB" ]; then
    echo "Ошибка: снимок $DATE/$ROOT_SUB не найден!"
    exit 1
  fi

  if [ ! -d "$MNT/@backups/$DATE/$HOME_SUB" ]; then
    echo "Ошибка: снимок $DATE/$HOME_SUB не найден! Ничего не удалено."
    exit 1
  fi

  delete_subvol_recursive "$MNT/$ROOT_SUB"
  delete_subvol_recursive "$MNT/$HOME_SUB"

  sudo btrfs subvolume snapshot "$MNT/@backups/$DATE/$ROOT_SUB" "$MNT/$ROOT_SUB"
  sudo btrfs subvolume snapshot "$MNT/@backups/$DATE/$HOME_SUB" "$MNT/$HOME_SUB"

  for sub in "${ISOLATED_SYS_SUBVOLS[@]}"; do
    local_sys="@${sub}_${TARGET}"
    [ "$TARGET" = "base" ] && local_sys="@$sub"
    if [ -d "$MNT/@backups/$DATE/$local_sys" ]; then
      delete_subvol_recursive "$MNT/$local_sys"
      sudo btrfs subvolume snapshot "$MNT/@backups/$DATE/$local_sys" "$MNT/$local_sys"
    fi
  done

  if [ "$TARGET" != "base" ]; then
    setup_snapshots_subvol "$MNT/$ROOT_SUB"
  fi

  echo "Готово: система '$TARGET' и её подтома восстановлены из снимка $DATE. Перезагрузитесь."
  ;;

sync)
  MODE="${2:-full}"
  mount_root
  detect_bootloader
  if awk '$1 !~ /^#/ && ($2 == "/boot/efi" || $2 == "/efi") {f=1} END {exit !f}' "$MNT/@/etc/fstab"; then
    echo "Ошибка: EFI-раздел смонтирован не в /boot. sync для такой схемы не подходит."
    exit 1
  fi
  if [ "$MODE" = "--rebuild-only" ]; then
    VERSIONS=$(for sub in "@" $(get_all_envs | sed "s/^/@/"); do
      [ -f "$MNT/$sub/etc/fstab" ] && ls "$MNT/$sub/usr/lib/modules" | tr '\n' ' ' && echo
    done | sort -u | wc -l)
    if [ "$VERSIONS" -gt 1 ]; then
      echo "Ошибка: в окружениях разные версии ядер, а EFI-раздел общий."
      echo "  Выполните полный sync (с обновлением пакетов)."
      exit 1
    fi
  fi
  EFI_DIR=$(get_efi_dir)
  for sub in "@" $(get_all_envs | sed "s/^/@/"); do
    [ -f "$MNT/$sub/etc/fstab" ] || continue
    echo "=== Синхронизация $sub ==="
    sudo mount --bind "$EFI_DIR" "$MNT/$sub/boot"
    [ -d "$MNT/@cache" ] && sudo mount --bind "$MNT/@cache" "$MNT/$sub/var/cache"
    [ "$MODE" != "--rebuild-only" ] && sudo arch-chroot "$MNT/$sub" pacman -Syu --noconfirm
    sudo arch-chroot "$MNT/$sub" mkinitcpio -P
    [ -d "$MNT/@cache" ] && sudo umount "$MNT/$sub/var/cache"
    sudo umount "$MNT/$sub/boot"
  done
  if [ "$BOOTLOADER" = "limine" ]; then
    CONF=$(get_limine_conf)
    sudo sed -i -E "/(module_path:|path:)/ s/#[a-f0-9]+//g" "$CONF"
  fi
  echo "Готово: все окружения синхронизированы с ядром ($BOOTLOADER)."
  warn_sdboot_manage
  ;;

delete-backup)
  delete_backup "$2"
  ;;

reboot)
  if [ -z "$2" ]; then
    echo "Использование: bash $0 reboot <имя|base>"
    exit 1
  fi
  reboot_into "$2"
  ;;

mount)
  mount_top
  ;;

umount)
  umount_top
  ;;

*)
  echo "Команды управления мультизагрузкой CachyOS / Arch Linux:"
  echo "  bash $0 init                                - полная разметка (окружения, @data, @root и загрузчик)"
  echo "  bash $0 reset <имя> [источник]              - сбросить окружение до чистого @ (или другого) без удаления из меню"
  echo "  bash $0 add <имя> [\"Название\"] [источник] - создать/клонировать окружение и добавить в загрузчик"
  echo "  bash $0 remove <имя>                        - удалить окружение, все его подтома и запись из загрузчика"
  echo "  bash $0 split-sys                           - разделить выбранные системные подтома для существующих окружений"
  echo "  bash $0 fix-fstab                           - исправить точки монтирования в fstab всех окружений"
  echo "  bash $0 rebuild-boot                        - пересобрать записи загрузчика (Limine или systemd-boot)"
  echo "  bash $0 fix                                 - создать/исправить .snapshots во всех окружениях"
  echo "  bash $0 backup [имя|base]                   - снимок всех окружений или одного выбранного в @backups"
  echo "  bash $0 list                                - показать диски, загрузчик, окружения и снимки"
  echo "  bash $0 restore <ДАТА_СНИМКА> <имя|base>    - откатить выбранное окружение со всеми его подтомами"
  echo "  bash $0 delete-backup <СНИМОК>              - удалить резервный снимок"
  echo "  bash $0 reboot <имя|base>                   - сразу перезагрузиться в окружение (systemd-boot)"
  echo "  bash $0 mount | umount                      - открыть/закрыть subvolid=5 в $TOP_MNT (только чтение)"
  echo "  bash $0 sync [--rebuild-only]       - обновить ядра/модули во всех окружениях и очистить Limine"
  ;;
esac

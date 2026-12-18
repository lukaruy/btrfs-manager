# CachyOS / Arch Linux BTRFS Multi-Boot Manager

Универсальный менеджер окружений и снимков на базе **BTRFS** с автоматическим определением и поддержкой загрузчиков **Limine** и **systemd-boot**.

Скрипт позволяет держать несколько независимых рабочих столов или конфигураций (например, KDE Plasma, GNOME, Sway, тестовые сборки) на одном разделе BTRFS, мгновенно клонировать их, сбрасывать до «заводского» состояния, делать точечные резервные копии и синхронизировать ядра Linux между всеми системами.

---

## Архитектура подтомов

На одном разделе BTRFS организуется следующая структура:

| Подтом | Точка монтирования | Назначение |
| :--- | :--- | :--- |
| **`@`** и **`@home`** | `/` и `/home` (резерв) | Эталонный «чистый» корень системы, с которого создаются новые окружения. |
| **`@<env>`** и **`@home_<env>`** | `/` и `/home` | Изолированные системные корни и пользовательские профили каждого окружения (`@kde`, `@gnome` и др.). |
| **`@root_<env>`** | `/root` | Раздельные домашние каталоги суперпользователя (опционально настраивается через `ISOLATED_SYS_SUBVOLS`). |
| **`@data`** | `/data` | Единый общий склад для всех систем (`Downloads`, `Documents`, `Pictures`, `Music`, `Videos`, `Projects`, `Games`), привязанный через символические ссылки. |
| **`@backups`** | *(только при снимках)* | Сейф с замороженными (read-only) снимками окружений. |
| **`@cache`**, **`@log`**, **`@tmp`**, **`@srv`** | `/var/cache`, `/var/log`, `/var/tmp`, `/srv` | Общие системные подтома для экономии места и единого кэша пакетов `pacman`. |

---

## Быстрый старт

Скачайте скрипт в общий каталог `/data` (или любую удобную директорию) и сделайте его исполняемым:

```bash
sudo curl -fsSL https://raw.githubusercontent.com/lukaruy/cachyos-btrfs-manager/main/btrfs-manager.sh -o /data/btrfs-manager.sh
sudo chmod +x /data/btrfs-manager.sh
```

*(Опционально) Создайте короткий псевдоним `bm` для удобного вызова из любого места:*
```bash
sudo ln -sf /data/btrfs-manager.sh /usr/local/bin/bm
```

Перед первичной разметкой (`init`) откройте `btrfs-manager.sh` и при необходимости отредактируйте массив `BASE_ENVS`:
```bash
BASE_ENVS=(
  "kde:KDE Plasma"
  "gnome:GNOME Desktop"
)
```

---

## Команды и примеры использования

| Команда | Описание | Пример |
| :--- | :--- | :--- |
| **`init`** | Первичная разметка: создаёт `@data`, базовые окружения из `BASE_ENVS`, `.snapshots`, правит `fstab` и добавляет пункты в загрузчик. | `bash btrfs-manager.sh init` |
| **`add`** | Создаёт новое чистое окружение с эталонного `@` или клонирует уже настроенное (указав источник третьим аргументом). | `bash btrfs-manager.sh add sway "Sway WM"`<br>`bash btrfs-manager.sh add kde_test "KDE Test" kde` |
| **`reset`** | Сбрасывает выбранное окружение до чистого `@` (или другого источника) с сохранением его записи в меню загрузчика. | `bash btrfs-manager.sh reset kde` |
| **`remove`** | Полностью удаляет окружение, все его вложенные подтома (`.snapshots`, `machines`, `portables`) и запись из загрузчика. | `bash btrfs-manager.sh remove kde_test` |
| **`backup`** | Делает мгновенный read-only снимок всех окружений сразу или только одного выбранного в `@backups`. | `bash btrfs-manager.sh backup`<br>`bash btrfs-manager.sh backup kde` |
| **`list`** | Показывает найденные разделы BTRFS/EFI, активный загрузчик (`Limine` или `systemd-boot`), список окружений и содержимое снимков. | `bash btrfs-manager.sh list` |
| **`restore`** | Откатывает выбранное окружение (или `base`) на указанную дату снимка из `@backups`. | `bash btrfs-manager.sh restore 2026-12-18_14-30 kde` |
| **`sync-kernels`** | Синхронизирует ядра и модули (`/usr/lib/modules`) во всех окружениях через `arch-chroot`, пересобирает `initramfs` и чистит хеши в `limine.conf`. | `bash btrfs-manager.sh sync-kernels`<br>`bash btrfs-manager.sh sync-kernels --rebuild-only` |
| **`fix-fstab`** | Проверяет и обновляет `UUID` и пути подтомов в `/etc/fstab` всех окружений. | `bash btrfs-manager.sh fix-fstab` |
| **`fix`** | Проверяет и пересоздаёт вложенные подтома `.snapshots` для корректной работы Snapper. | `bash btrfs-manager.sh fix` |
| **`split-sys`** | Выделяет системные подтома из `ISOLATED_SYS_SUBVOLS` (например, `root`, `log`, `tmp`) для уже существующих окружений. | `bash btrfs-manager.sh split-sys` |
| **`rebuild-boot`** | Пересобирает записи меню загрузки для активного загрузчика (`Limine` или `systemd-boot`). | `bash btrfs-manager.sh rebuild-boot` |

---

## Особенности и рекомендации

### 1. Поддержка Limine и systemd-boot
Скрипт автоматически определяет установленный на EFI-разделе загрузчик:
* **Limine:** читает шаблон `//linux-cachyos` (или `//linux`) в `limine.conf`, создаёт секцию `/+4 Environments` и автоматически удаляет хеши `#...` у путей ядра, предотвращая ошибку `Blake2b panic` после обновлений.
* **systemd-boot:** находит базовую запись с `rootflags=subvol=/@` в `/boot/loader/entries/`, генерирует отдельные файлы `cachyos-<env>.conf` с актуальным `title` и `rootflags=subvol=/@<env>` и очищает их при удалении окружений.

### 2. Синхронизация ядер (`sync-kernels`)
Поскольку раздел `/boot` один общий на все окружения, после обновления пакета ядра (`linux-cachyos`, `linux` и др.) в одной из систем необходимо запустить `sync-kernels`. Скрипт по очереди примонтирует `/boot` и `@cache` в каждый корень, обновит пакеты и пересоберёт `initramfs`, чтобы остальные системы не падали в `Emergency mode` из-за несовпадения версий `/usr/lib/modules`.

### 3. Работа в Live-окружении, `cachyos-recovery` и WSL 2
* **Live USB / `cachyos-recovery`:** скрипт сам сканирует все разделы BTRFS на дисках, находит корень с `@`, считывает актуальные `UUID` разделов BTRFS и EFI напрямую из `@/etc/fstab` и монтирует всё автоматически.
* **Служба `limine-snapper-sync`:** при использовании Limine в мультизагрузочной схеме рекомендуется отключить эту службу в клонированных окружениях (`sudo systemctl disable --now limine-snapper-sync.service`), чтобы она не перезаписывала общий `limine.conf`. Сами автоматические снимки `Snapper` продолжат работать в фоновом режиме.

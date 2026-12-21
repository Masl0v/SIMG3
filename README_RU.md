<p align="right">
  <a href="README_RU.md"><kbd>🇷🇺 Русский</kbd></a>
  <a href="README.md"><kbd>🇬🇧 English</kbd></a>
</p>

# SIMG3

Экран или окно Mac в очках **DJI Goggles 3** — по USB, без перепрошивки очков,
без аккаунтов и без облака. Программный обход отсутствия HDMI-входа для
FPV-симуляторов на macOS.

![Симулятор Uncrashed, выведенный в DJI Goggles 3](docs/screenshot-uncrashed.jpg)

> **Перед подключением.** В меню очков включи **OTG** (в английском интерфейсе:
> `Settings → About → OTG Wired Connection`) и подключи очки к Mac кабелем с
> передачей данных. Без OTG macOS их не видит — `adb`, `enable_adb.py` и
> приложение не смогут начать сессию. После перезагрузки очков ADB нужно
> включать заново.

## Зачем это нужно (сценарии использования)

В очках DJI Goggles 3 **нет физического HDMI-входа**. SIMG3 превращает обычный
USB-кабель с передачей данных в видеолинк с малой задержкой с Mac, поэтому очки
работают как экран без аппаратной модификации — это программный **обход
отсутствия HDMI-in** для Goggles 3.

- **FPV-симуляторы на Mac.** Полёты в любом FPV-симуляторе, который работает на
  macOS — Liftoff, Uncrashed, Velocidrone, Tryp FPV, DRL — в очках как на
  экране, до 100 fps. Не нужны HDMI-вход, карта захвата и отдельный монитор.
  Захват окна (`MIRROR_WINDOW=Uncrashed`) даёт резкую картинку 1:1 1080p.
- **Личный экран 1080p / 100 Гц для работы или видео.** Очки как персональный
  монитор в поездке, самолёте или там, где обычный экран неудобен. Звука пока
  нет — видеотракт без аудио.
- **Безопасно и обратимо.** Прошивка не изменяется, постоянный root не ставится:
  root-ADB включается только на текущую сессию (метод `07/64` от toolya) и после
  перезагрузки включается заново; файлы лежат в `/data/local/tmp`, `/system` не
  трогается; аккаунт DJI и облако не нужны.

**Что умеет**

- **Стрим экрана или окна Mac в очки.** 1920×1080, 50 или 100 fps (панель
  G3 идёт на 100,079187 Гц — темп держит пейсер отправителя), H.264 или H.265,
  10–30 Мбит/с. Аппаратный декодер VC8000D в очках, запись прямо в
  видео-плоскость. Задержка по меткам в потоке — около 32 мс (видимые
  ~27 мс).
- **Свои слои не мешают.** Штатный UI очков перерисовывается непрозрачным по
  нажатию кнопок; `uialpha` гасит его alpha и возвращает стрим на экран
  (keeper повторяет раз в 2 с).
- **Панель управления** `GogglesStream.app` — одна кнопка.
- **ADB** — на сессию, кадром `07/64` (метод toolya); в `/system` ничего не
  пишется.

## Требования

- **Подключение:** очки подключены к Mac кабелем с передачей данных; в меню
  очков включён **OTG** (`Settings → About → OTG Wired Connection`).
- **Очки:** DJI Goggles 3 (E3T ZV902), прошивка **01.00.1600** (build 38460).
  Ниже или выше — не проверялось.
- **Mac:** macOS 14+ с Apple Silicon. ScreenCaptureKit и VideoToolbox.
  Xcode Command Line Tools (`swiftc`) нужны только если собирать отправитель и
  приложение самому — в релизах они уже собраны.
- **adb** (platform-tools): `brew install --cask android-platform-tools` или
  свой. `mirror.sh` ищет его в `PATH` и в `/opt/homebrew/bin`.
- **Python 3** + `pyusb` + `libusb-package` — для включения ADB
  (ставится из `tools/requirements.txt`).
- **NDK r27c** — только если собирать бинарники для очков самому; готовые уже
  лежат в `g3/`.

## Готовое приложение (без сборки)

Собранные Mac-файлы лежат в **[Releases](https://github.com/Masl0v/SIMG3/releases)**
(arm64, macOS 14+):

| Файл | Что внутри |
|---|---|
| `SIMG3-macos.zip` | готовый комплект для запуска: `GogglesStream.app`, отправитель `mac/maccap_vt`, бинарники для очков, `mirror.sh` и скрипт включения ADB |
| `GogglesStream.app.zip` | только приложение — если остальные файлы уже есть |

Исходники в архив не входят — они в [репозитории SIMG3](https://github.com/Masl0v/SIMG3).

```bash
unzip SIMG3-macos.zip
cd SIMG3

python3 -m venv tools/.venv
tools/.venv/bin/pip install -r tools/requirements.txt

tools/.venv/bin/python tools/enable_adb.py --enable   # очки включены, OTG включён, кабель данных
open GogglesStream.app
```

Компилировать нечего: `swiftc` и NDK не нужны. Командная строка (`mirror.sh`)
при этом работает как раньше — приложение лишь запускает её.

Если скачали только `GogglesStream.app.zip`, распакуйте приложение рядом с
`mirror.sh` (в корень клона или в `~/SIMG3`), а `mac/maccap_vt` возьмите из
`SIMG3-macos.zip` либо соберите шагом 3 ниже.

**Первый запуск.** Приложение подписано ad-hoc и не нотаризовано, поэтому macOS
скажет, что разработчика нельзя проверить:

- правый клик по `GogglesStream.app` → «Открыть» → «Открыть», или
  `xattr -dr com.apple.quarantine GogglesStream.app`;
- разрешение **Запись экрана** выдаётся приложению (не Терминалу) —
  Системные настройки → Приватность и безопасность → Запись экрана → включить
  Goggles Stream, затем «Перезапустить приложение» на плашке в окне.

Разрешение привязано к подписи. У одной версии приложения оно сохраняется между
запусками; после обновления версии (новый бинарник — новая подпись) галочка
может стоять, а доступа не быть. Лечение:

```bash
tccutil reset ScreenCapture local.simdisplay.gogglesstream
open GogglesStream.app
```

## Быстрый старт (из исходников)

```bash
git clone https://github.com/Masl0v/SIMG3.git
cd SIMG3

# 1. Зависимости
python3 -m venv tools/.venv
tools/.venv/bin/pip install -r tools/requirements.txt

# 2. Включить root-ADB (очки включены, OTG включён, кабель данных!)
tools/.venv/bin/python tools/enable_adb.py --enable

# 3. Собрать отправитель
cd mac
xcrun swiftc -O -o maccap_vt maccap_vt.swift \
  -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo \
  -framework VideoToolbox -framework CoreImage
cd ..

# 4. Стрим
./mirror.sh up
```

При первом запуске macOS спросит разрешение **Screen Recording** для
Терминала (или для собранного приложения) — выдайте и перезапустите команду.

Окно вместо всего экрана (на 16:9 окне — путь 1:1 в панель 1920×1080, заметно
резче):

```bash
MIRROR_WINDOW=Uncrashed ./mirror.sh up
(cd mac && ./maccap_vt --list-windows)   # список доступных окон
```

Вместо шагов 3–4 можно собрать приложение-панель:

```bash
cd ui && ./build.sh && open ../GogglesStream.app
```

## Команды `mirror.sh`

| Команда | Что делает |
|---|---|
| `./mirror.sh up [fps] [Mbps]` | всё сразу: adb forward, приёмник, alpha-keeper, отправитель |
| `./mirror.sh status` | что запущено и последняя строка отправителя |
| `./mirror.sh stop` | остановить отправитель, приёмник и keeper |
| `./mirror.sh video` | вернуть картинку после нажатия кнопки на очках |
| `./mirror.sh fps N [Mbps]` | перезапустить только отправитель |
| `./mirror.sh hold` | держать alpha выключенным (отладка) |

Переменные: `MIRROR_CODEC=hevc`, `MIRROR_WINDOW=Uncrashed` (захват окна),
`MIRROR_MBPS`, `MIRROR_KEYFRAME`, `MIRROR_SERIAL`. Полный список — в шапке
`mirror.sh`.

## Как это устроено (кратко)

```
Mac: ScreenCaptureKit → VideoToolbox → TCP :9100 → adb forward → очки
очки: g3live → OMX VC8000D → плоскость 4 (video), 1080p
```

* Панель глаз — VOP0, 1920×1080 @ 100,079187 Гц. Плоскости: `plane 4 video`
  (order 0), `plane 6 gfx1` (order 1), `plane 5 gfx0` (order 2 — штатный UI;
  его alpha гасим `uialpha`, чтобы видео было видно).
* `g3live` открывает декодер VC8000D и рендерер через OMX IL; буферы
  возвращаются из `EmptyBufferDone`; есть вариант HEVC.
* `uialpha` обнуляет alpha-байт `gfx0`/`gfx1` (штатный UI перерисовывает
  `gfx0` по нажатию кнопок — keeper повторяет раз в 2 с).
* ADB включается только на сессию кадром `07/64`; перезагрузка — снова.

## Безопасность и ограничения

- **Ничего не пишется в прошивку.** ADB — на сессию; файлы — в
  `/data/local/tmp`; `/system` под dm-verity не трогаем.
- Это неофициальный непрофессиональный проект: может нарушать условия DJI,
  используйте на своём железе и на свой риск.
- **Нет звука**, нет обратного стрима (из очков на Мак); только macOS (отправитель).
- Проверено на одной ревизии G3 и одной прошивке 01.00.1600.

## Структура

```
mac/        maccap_vt.swift (отправитель)
g3/         исходники и готовые бинарники для очков:
            g3live.*, uialpha.*, logshim.c, fake_inotify.c
ui/         StreamPanel.swift — приложение GogglesStream.app
tools/      enable_adb.py (кадр 07/64), requirements.txt, release.sh (сборка релиза)
docs/       RELEASE_NOTES.md
mirror.sh   оркестратор стрима
```

## Сборка бинарников для очков

Нужен Android NDK r27c:

```bash
CC=/path/to/android-ndk-r27c/toolchains/llvm/prebuilt/darwin-x86_64/bin/aarch64-linux-android30-clang

$CC -O2 -o g3/uialpha g3/uialpha.c
$CC -shared -fPIC -O2 -o g3/libfake_inotify.so g3/fake_inotify.c
$CC -shared -fPIC -O2 -o g3/liblogshim.so g3/logshim.c
```

`g3live.bin` — готовая сборка, исходник в `g3/`.

## Новый релиз

Тег `v*` собирает и публикует релиз сам: GitHub Actions
(`.github/workflows/release.yml`) запускает `tools/release.sh`,
собирает `mac/maccap_vt` и `GogglesStream.app` (ad-hoc подпись, версия из
тега) и прикладывает `GogglesStream.app.zip` и `SIMG3-macos.zip` с текстом
`docs/RELEASE_NOTES.md`.

```bash
git tag v1.0.2 && git push origin v1.0.2
```

То же самое вручную (без CI):

```bash
tools/release.sh 1.0.2        # → dist/GogglesStream.app.zip, dist/SIMG3-macos.zip
gh release create v1.0.2 dist/*.zip --title "SIMG3 v1.0.2" \
    --notes-file docs/RELEASE_NOTES.md
```

## Благодарности

- **toolya** (grom-labs/toolya) — метод включения ADB кадром `07/64`;
  `tools/enable_adb.py` — самостоятельная Python-реализация этого метода.
  toolya — https://toolya.dev, AGPL-3.0; обязательное уведомление и атрибуция —
  в [NOTICE](NOTICE).
- Исследования DJI Goggles 3 (g3unit): ROM/OMX/дисплейные плоскости, `RETAIL_ROOT`.
- **goggles-bridge** (Ammaar-Alam) — идея и код маковского захвата
  (ScreenCaptureKit + VideoToolbox), USB-транспорт на MI04, разбор DUML V1;
  GPL-3.0, текст лицензии — в [LICENSES/GPL-3.0.txt](LICENSES/GPL-3.0.txt).
- `dji-goggles3-display-unit` (ggurov) — кадр `07/64` для root-ADB, карта
  USB-сети, `/proc/display` и работа с плоскостями.

## Лицензия

GNU AGPL v3.0 — см. [LICENSE](LICENSE); исходный код — в
[репозитории](https://github.com/Masl0v/SIMG3). Сторонние уведомления и лицензии —
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md); обязательное уведомление toolya —
[NOTICE](NOTICE). Проект не связан с DJI. DJI, DJI Goggles — товарные знаки
SZ DJI Technology Co., Ltd.

© 2026 Masl0v.

# SIMG3 — готовые сборки для Mac

Экран или окно Mac в очках **DJI Goggles 3** по USB. Компилировать ничего не
нужно: отправитель и приложение-панель уже собраны (arm64, macOS 14+).

> **Перед подключением.** В меню очков включи **OTG** (`Settings → About →
> OTG Wired Connection`) и подключи их к Mac кабелем с передачей данных. Без
> OTG macOS не видит очки.

## Что скачать

- **`SIMG3-macos.zip`** — готовый комплект для запуска: `GogglesStream.app`,
  отправитель `mac/maccap_vt`, бинарники для очков и скрипты. Самый простой путь.
- **`GogglesStream.app.zip`** — только приложение, если остальные файлы уже есть.

Исходники в архив не входят — они в [репозитории SIMG3](https://github.com/Masl0v/SIMG3);
ссылка на исходный код этой версии также лежит в `SOURCE.txt` внутри архива.

## Как поставить

```bash
# из SIMG3-macos.zip
unzip SIMG3-macos.zip
cd SIMG3

# один раз: Python-зависимости для включения ADB
python3 -m venv tools/.venv
tools/.venv/bin/pip install -r tools/requirements.txt

# один раз на сессию: очки включены, OTG включён, подключены кабелем данных
tools/.venv/bin/python tools/enable_adb.py --enable

# запустить панель
open GogglesStream.app
```

Ещё на Mac нужны `adb` (platform-tools: `brew install --cask
android-platform-tools`) и Python 3. Xcode Command Line Tools и Android NDK
не нужны — бинарники для очков лежат в `g3/`.

Если скачали только `GogglesStream.app.zip`: распакуйте приложение в корень
склонированного репозитория (рядом с `mirror.sh`) или в `~/SIMG3`. Отправитель
`mac/maccap_vt` либо возьмите из `SIMG3-macos.zip`, либо соберите: шаг 3 в
README.

## Первый запуск после скачивания

Приложение подписано ad-hoc и не нотаризовано, поэтому macOS его задержит:

- **правый клик по `GogglesStream.app` → «Открыть» → «Открыть»**, или
  ```bash
  xattr -dr com.apple.quarantine GogglesStream.app
  ```
- затем выдайте **Запись экрана** (Системные настройки → Приватность и
  безопасность → Запись экрана) и перезапустите приложение. Разрешение
  спрашивается у приложения, а не у Терминала.

Разрешение привязано к подписи приложения: после обновления версии оно может
не подхватиться, хотя галочка стоит. Тогда:

```bash
tccutil reset ScreenCapture local.simdisplay.gogglesstream
open GogglesStream.app
```

## Что проверено

DJI Goggles 3 (E3T ZV902), прошивка **01.00.1600**. Другая прошивка или
ревизия — на свой риск. Подробности, задержки и ограничения — в
[README](https://github.com/Masl0v/SIMG3#readme).

Исходники и лицензии — в [репозитории SIMG3](https://github.com/Masl0v/SIMG3):
GNU AGPL v3.0, [LICENSE](LICENSE), [NOTICE](NOTICE) и
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Проект неофициальный и не связан с DJI.

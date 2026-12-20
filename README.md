# TGDrive

**Your personal cloud, powered by Telegram.**

Нативное iOS-приложение (Swift 6, SwiftUI, iOS 16.0+), превращающее ваш личный приватный Telegram-канал в персональное облачное хранилище оригинальных фотографий и видео без сжатия, с опциональным сквозным шифрованием AES-256-GCM (Argon2id), потоковым архивированием и разделением огромных видео в ZIP64, встроенным локальным прокси на базе протокола `tg-ws-proxy`, восстановлением после переустановки и безопасным освобождением памяти iPhone.

---

## Возможности и архитектура

- **Настоящая интеграция Telegram MTProto (`TDLibKit` / TDLib 1.8.71)**: пользовательская авторизация через API ID, API Hash, номер телефона, код подтверждения и 2FA-пароль (SRP). Не используется Bot API.
- **Обнаружение облака после переустановки**: приватный канал `TGDrive` помечается служебным сообщением `TGDrive service channel` с уникальным `TGDrive UUID`. После переустановки приложение автоматически находит существующее облако (или предлагает выбрать при наличии нескольких каналов) и перестраивает локальную SQLite-базу из проверенных `*.tgdrive.manifest.json`.
- **Оригиналы без сжатия**: фотографии и видео отправляются строго как Telegram-документы (`disableContentTypeDetection = true`) с сохранением оригинального имени, разрешения и формата (включая HEIC, RAW/DNG, MOV, MP4).
- **Огромные видео (ZIP64 + тома ~1 GiB)**: потоковая упаковка в ZIP64 (Store, без перекодирования и без загрузки видео целиком в RAM) с автоматическим разделением на тома, учитывающим динамический лимит вашего Telegram-аккаунта (обычный / Premium), с SHA-256 каждой части и manifest-файлом.
- **Сквозное шифрование AES-256-GCM + Argon2id**: шифрование выполняется на устройстве **до** отправки в Telegram с уникальной 32-байтовой солью и уникальным nonce для каждого файла/части (эталонная C-реализация `P-H-C/phc-winner-argon2` + `CryptoKit.AES.GCM`). Пароль не сохраняется в открытом виде.
- **Встроенный локальный прокси (`tg-ws-proxy` на iOS без VPN)**:
  - Оригинальный `Flowseal/tg-ws-proxy` написан на Python, который нельзя запускать дочерним процессом в песочнице iOS.
  - В `ProxyManager` реализован нативный in-process Swift-сервер на `Network.framework` (`NWListener` строго на `127.0.0.1`) + `CommonCrypto` (AES-256-CTR) + RFC 6455 TLS WebSocket (`wss://kws*.web.telegram.org/apiws` и опциональный Cloudflare Worker WSS-домен).
  - Не использует iOS VPN API, `NetworkExtension` и не перенаправляет трафик других приложений.
  - **Fail-closed**: если переключатель «Включить прокси» активен, а прокси недоступен, прямое соединение блокируется и отображается понятная ошибка.
- **Безопасное «Освободить место»**: онлайн-проверка существования manifest и каждой части видео в Telegram перед показом списка кандидатов; удаление только локальных копий в Photos после подтверждения пользователя и системного запроса iOS. Оригиналы в Telegram никогда не удаляются.
- **Ограничения iOS**:
  - Поддерживается `BGProcessingTask` (`com.tgdrive.ios.sync`) для продолжения синхронизации, но iOS жёстко ограничивает фоновое время и сетевую активность — для загрузки многогигабайтных видео рекомендуется оставлять приложение открытым.

### Модульная структура (`Packages/TGDriveKit`)

Проект разделён на независимые Swift-модули:
`TGDriveApp`, `Authentication`, `TelegramClient`, `CloudManager`, `CloudDiscovery`, `PhotoLibrary`, `SyncEngine`, `UploadManager`, `DownloadManager`, `ArchiveManager`, `EncryptionManager`, `ProxyManager`, `StorageManager`, `MetadataDatabase`, `RecoveryManager`, `Settings`, `UI` (+ базовые модели `TGDriveModels`).

---

## Сборка unsigned IPA через GitHub Actions (без MacBook)

Проект спроектирован так, чтобы разработку, проверку и компиляцию можно было полностью выполнять через браузер и GitHub Actions — **MacBook и Apple Developer Account не требуются**.

### 1. Как загрузить TGDrive в GitHub

1. Создайте новый репозиторий на [github.com](https://github.com/new) (публичный или приватный), например `TGDrive`.
2. Загрузите содержимое папки `TGDrive/` в корень репозитория (через `git push` или через веб-интерфейс GitHub):
   ```bash
   cd TGDrive
   git init
   git branch -M main
   git add .
   git commit -m "Initial TGDrive iOS app"
   git remote add origin https://github.com/<ВАШ_ЛОГИН>/TGDrive.git
   git push -u origin main
   ```
3. Убедитесь, что в репозитории присутствует ровно один workflow-файл:
   `.github/workflows/build.yml`

### 2. Как запустить единственный workflow

Workflow **Build TGDrive Unsigned IPA** запускается автоматически:
- при каждом `push` в ветку `main` или `master`;
- при создании Pull Request.

Для ручного запуска с iPhone или из браузера:
1. Откройте ваш репозиторий на GitHub.
2. Перейдите во вкладку **Actions**.
3. Выберите workflow **Build TGDrive Unsigned IPA** в левом списке.
4. Нажмите кнопку **Run workflow** → выберите ветку `main` → нажмите **Run workflow**.

Во время выполнения GitHub Actions на runner `macos-15` с **Xcode 16.4** и **Deployment Target iOS 16.0**:
1. Сгенерирует `TGDrive.xcodeproj` из `project.yml` через XcodeGen.
2. Разрешит зависимости Swift Package Manager (`TDLibKit`, `phc-winner-argon2`).
3. Запустит модульные тесты `TGDriveTests` на iOS Simulator.
4. Соберёт Release-сборку для `iphoneos` с `CODE_SIGNING_ALLOWED=NO` и `CODE_SIGNING_REQUIRED=NO`.
5. Упакует `Payload/TGDrive.app` в `TGDrive-unsigned.ipa` и проверит структуру архива, `Info.plist`, `CFBundleIdentifier` (`com.tgdrive.ios`), `MinimumOSVersion` (`16.0`) и отсутствие подписи.

### 3. Где скачать `TGDrive-unsigned.ipa` (GitHub Actions Artifacts)

1. Откройте вкладку **Actions** вашего репозитория и нажмите на завершённый успешный запуск (зелёная галочка).
2. Прокрутите страницу вниз до раздела **Artifacts**.
3. Нажмите на артефакт **`TGDrive-unsigned-IPA`** — скачается ZIP-архив, внутри которого находятся:
   - `TGDrive-unsigned.ipa` — готовый неподписанный IPA-файл (iOS 16.0+);
   - `xcodebuild-release.log` — полный лог компиляции Release;
   - `xcodebuild-test.log` — полный лог прохождения unit-тестов;
   - `build-environment.txt` — версии Swift, Xcode, Deployment Target, Bundle ID и SHA-256 итогового IPA.

> Если сборка завершилась с ошибкой, артефакт IPA не создаётся и не публикуется — изучите лог шага в Actions.

---

## Самостоятельная подпись и установка IPA

**TGDrive не содержит встроенной системы подписания, сертификатов и provisioning profiles.** Вы самостоятельно выбираете инструмент для подписи и установки `TGDrive-unsigned.ipa` на ваш iPhone (iOS 16.0 и новее):

| Способ установки | Как работает | Ограничения |
|---|---|---|
| **AltStore / SideStore** | Подписывает IPA вашим бесплатным или платным Apple ID и устанавливает на iPhone (SideStore обновляет подпись прямо на iPhone без ПК после первичной настройки). | С бесплатным Apple ID: максимум 3 активных приложения (включая само AltStore/SideStore), подпись действует **7 дней** и требует периодического обновления; часть системных возможностей (например, расширенные push/entitlements) недоступна. |
| **Собственный Apple Developer Certificate** (платный аккаунт \$99/год или enterprise/ad-hoc подпись через сторонние подписывальщики) | Подписываете `TGDrive-unsigned.ipa` собственным сертификатом и профилем (`ios-app-signer`, `zsign`, `Feather`, `ESign` и др.). | Требует активный платный сертификат Apple Developer; срок действия до 1 года. |
| **LiveContainer** | Запускает неподписанные/переподписанные IPA внутри контейнера на iOS без расходования лимита 3 приложений. | Требует предварительной установки LiveContainer (через AltStore/SideStore); фоновое выполнение и системная интеграция зависят от ограничений самого LiveContainer. |
| **TrollStore** | Постоянная установка без 7-дневного истечения подписи на совместимых устройствах. | Поддерживается **только** на ограниченных версиях iOS (например, iOS 14.0 – 16.6.1 / 17.0 в зависимости от чипа и уязвимости CoreTrust). На более новых версиях iOS (17.0.1+, 18+) недоступен. |

> **Поддержка версий iOS**: минимальная поддерживаемая версия TGDrive — **iOS 16.0**. Совместимость конкретного способа установки зависит от версии iOS и модели вашего устройства.

---

## Получение Telegram API ID и API Hash

1. Откройте [https://my.telegram.org](https://my.telegram.org) и войдите под вашим аккаунтом Telegram.
2. Перейдите в раздел **API development tools**.
3. Создайте приложение (платформа iOS) и скопируйте **App api_id** и **App api_hash**.
4. Введите их на первом экране TGDrive. При необходимости включите переключатель **«Включить прокси»** прямо на экране настройки.

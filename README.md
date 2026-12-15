<h1 align="center">XTZGram for iOS</h1>

<p align="center">
  Независимый форк официального <a href="https://github.com/TelegramMessenger/Telegram-iOS">Telegram-iOS</a> от <b>Fruzz</b> (<a href="https://gram.xtzhub.tech">gram.xtzhub.tech</a>).<br>
  Часть экосистемы <a href="https://github.com/0xFruzz/XTZGram">XTZGram Desktop</a> и <a href="https://github.com/0xFruzz/XTZGram-Android">XTZGram Android</a>.
</p>

## Установка (`.ipa`)
Скачайте `XTZGram-ios-*.ipa` со [страницы релизов](https://github.com/0xFruzz/XTZGram-iOS/releases/latest) и установите на iPhone через **TrollStore**, **SideStore**, **AltStore**, **Sideloadly**, **Feather** или **ESign**.

## Сборка
Сборка автоматизирована через GitHub Actions ([ios-build.yml](.github/workflows/ios-build.yml)) на `macos-15` (Bazel + `Make.py`) с использованием секретов `TELEGRAM_API_ID` и `TELEGRAM_API_HASH`.

## Лицензия
Распространяется под [GNU GPL v2+](LICENSE) на основе [TelegramMessenger/Telegram-iOS](https://github.com/TelegramMessenger/Telegram-iOS).

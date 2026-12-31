# ReTypeR — дорожная карта v1.4.5

> ✅ **АКТУАЛЬНОЕ СОСТОЯНИЕ НА 2026-12-31 (v1.4.5 / build 12):**
> Релиз **1.4.5 / build 12** ([`project.yml`](../project.yml)) — фикс повторного открытия/пролага поповера меню-бара при повторном клике на иконку (`AppDelegate`):
> перевод кнопки статус-бара на `mouseDown`, `PopoverToggleGuard` по `eventNumber`, `NSPopoverDelegate` без утечки глобального `eventMonitor`, закрытие по `didResignActiveNotification` и перенос фокуса на окно поповера.
> **GitHub Release [v1.4.5](https://github.com/zevatov/ReTypeR/releases/tag/v1.4.5) опубликован** (универсальный `ReTypeR.dmg` `arm64 + x86_64`, `4.3 МБ`, тег `v1.4.5`, репозиторий `zevatov/ReTypeR` — **public**).
> Юнит-тесты: **93/93 passed** (`xcodebuild test`, 0 failures, 0 warnings).
> Продуктовый OCR-режим удалён из прод-кода 2026-09-14 (история — [`CHANGELOG.md`](../CHANGELOG.md)).
> Создано подробное [`docs/SETTINGS_GUIDE.md`](SETTINGS_GUIDE.md).

---

## Текущее состояние компонентов (v1.4.5)

| Компонент | Статус | Доказательство |
|---|---|---|
| Классы A–H алгоритма конвертации | ✅ обновлены (v1.4.3) | `SmartScorer.swift`: защита брендов/имён (`Hullyeah`), `gk.c`→`плюс`, хвостовые `.`/`,` (`можно.`), `шейдеры`, `оч`/`гпт`/`тд`, защита `РФ`/`ВК`/`ПК`, ANSI `\`→`ё`, 1-typo |
| Ввод/буфер/AX-пайплайн | ✅ защищён (v1.4.3) | `TextService.swift`, `ConversionEngine.swift`: AX-гард двойной вставки, read-only/runaway `Cmd+A` гарды, фикс пустого `AXSelectedText` (Firefox), `NSPasteboard.accessBehavior`, логирование `api_disabled`/`empty` |
| Права и macOS 27 Golden Gate | ✅ обновлены (v1.4.4) | `PermissionsManager.swift`, `OnboardingView.swift`, `SettingsView.swift`, `AppDelegate.swift`: `kAXTrustedCheckTargetAllApplications`, «Обход защиты системы и приложений», `Privacy_Pasteboard`, `KeyboardShortcuts 3.1.0`, дедупликация `@Published` + coalesced таймер (`5 с / tol 1.5 с`) |
| Расширенные частотные словари | ✅ 57.8k RU / 46.7k EN | `Sources/Resources/frequency_ru.txt`, `frequency_en.txt`, матрицы `bigram_ru.bin`, `bigram_en.bin` |
| Регистронезависимость (CAPS) и Shift-пунктуация | ✅ реализованы | Поддержка `<`, `>`, `{`, `}` как соответствий русским буквам ЙЦУКЕН; снятие ограничений на CAPS |
| Внутренняя пунктуация и фонотактика | ✅ реализованы | `.pf.` $\to$ `юзаю`; `hasImpossibleCyrillicCluster` (`вьп` $\to$ `dmg`) |
| Мультимониторный статус-бар и поповер | ✅ исправлен (v1.4.5) | Чистый `com.retyper.app`, динамический `NSAppearance.currentDrawing()` (~0% idle CPU), чёткое переключение поповера по `mouseDown` + `PopoverToggleGuard` + `NSPopoverDelegate` |
| OCR / Approach S | ⛔ **Удалён из прода (2026-09-14)** | Удалён из рантайма; `NSScreenCaptureUsageDescription` отсутствует; сохраняется только scoring-флаг |
| Юнит-тесты | ✅ 93/93 passed | 93 теста / 0 failures / 0 warnings: `AlgorithmStressTests`, `FrequencyAndCaptureTests`, `LayoutMapperTests`, `LogRegressionTests`, `SyntheticKeyRegressionTests` |
| Сборка и релиз | ✅ [GitHub Release v1.4.5](https://github.com/zevatov/ReTypeR/releases/tag/v1.4.5) опубликован | Универсальный `ReTypeR.dmg` (`arm64 + x86_64`, `4.3 МБ`), сборка 1.4.5 / build 12; Apple Development (Team ID `3ZMM724J2P`), Hardened Runtime, без notarization; репо `zevatov/ReTypeR` public |
| Минималистичный апдейтер | ✅ реализован | [`UpdateChecker.swift`](../Sources/Services/UpdateChecker.swift): один GET-запрос `releases/latest` при открытии настроек, бейдж «Доступна X», тихий «актуально» при отсутствии релиза/сети |
| Privacy opt-in | ✅ усилен (v1.4.0–1.4.3) | История и журнал с кнопками очистки, приватный ротируемый `retyper.log` (`0600`), контроль `NSPasteboard.accessBehavior` |
| Документация | ✅ синхронизирована | [`docs/SETTINGS_GUIDE.md`](SETTINGS_GUIDE.md), [`docs/AGENT_PIPELINE.md`](AGENT_PIPELINE.md), [`docs/ARCHITECTURE_V13.md`](ARCHITECTURE_V13.md), [`README.md`](../README.md) |

---

## 🗺️ Дорожная карта и Экосистема (The Native macOS Suite)

### 🍏 Концепция экосистемы
ReTypeR развивается в рамках серии нативных, бесплатных, приватных и сверхбыстрых утилит для macOS от Stanislav Zevatov:
- **[SingAR](https://github.com/zevatov/SingAR)** — нативный голосовой ввод, ассистент диктовки и vibe-кодинга для macOS (локальный Whisper + Metal, буфер обмена).
- **[ReTypeR](https://github.com/zevatov/ReTypeR)** — мгновенная умная автоконвертация раскладки клавиатуры без сети и задержек.

### 🎯 Ближайшие этапы развития ReTypeR:
- [ ] **v1.5.0 — Редизайн и поднастройка меню настроек (Следующий релиз):**
  - Обновление внешнего вида окна параметров под современные визуальные гайдлайны macOS 15 Sequoia.
  - Повышение наглядности управления горячими клавишами и раскладками.
  - Улучшение группировки системных чекбоксов и индикаторов статуса.
- [ ] **Интеграция в экосистему:**
  - Общие шорткаты и стандарты взаимодействия с родственными утилитами экосистемы.

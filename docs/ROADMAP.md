# ReTypeR — дорожная карта v1.4.0

> ✅ **АКТУАЛЬНОЕ СОСТОЯНИЕ НА 2026-12-02 (v1.4.0 / build 7):**
> Релиз **1.4.0 / build 7** ([`project.yml`](../project.yml)) — backend-обновление надёжности:
> устранены двойная вставка и гонки буфера обмена (`TextService`, `ConversionEngine`),
> исправлены регрессии `SmartScorer` (`кароч`, `хф`, `рфмфд` → `haval`, `фтньщвуд` → `anymodel`,
> `ыещтладн` → `stonkfly`, `xtryb kjub` → `чекни логи`, `of` → `ща` в активном RU-контексте,
> `j,cblbfyt` → `обсидиане` + `ratioOK`, `'n` → `эт`, запрет разреза слитных приставок `анти-`/`пере-`),
> исправлен сброс `history.json` при выключенной истории (`StatisticsManager`),
> оптимизирован `ConversionLogger`. UI не менялся.
> **GitHub Release [v1.4.0](https://github.com/zevatov/ReTypeR/releases/tag/v1.4.0) опубликован**
> (вложение универсального `ReTypeR.dmg` `arm64 + x86_64`, тег `v1.4.0`, репозиторий `zevatov/ReTypeR` — **public**).
> Юнит-тесты: **72/72 passed** (`xcodebuild test`).
> Продуктовый OCR-режим удалён из прод-кода 2026-09-14 (история — [`CHANGELOG.md`](../CHANGELOG.md)).
> Создано подробное [`docs/SETTINGS_GUIDE.md`](SETTINGS_GUIDE.md).

---

## Текущее состояние компонентов (v1.4.0)

| Компонент | Статус | Доказательство |
|---|---|---|
| Классы A–H алгоритма конвертации | ✅ обновлены (v1.4.0) | `SmartScorer.swift`: фикс `hasEdgeArtifact`, непарных скобок, биграмм-порогов (5+/7+), `of`→`ща`, `ratioOK`, `'n`→`эт`, `protectedSplitPrefixes` |
| Ввод/буфер/AX-пайплайн | ✅ защищён (v1.4.0) | `TextService.swift`, `ConversionEngine.swift`: AX-гард двойной вставки, `isConverting`, `.privateState`, `changeCount`-проверка |
| Расширенные частотные словари | ✅ 57.8k RU / 46.7k EN | `Sources/Resources/frequency_ru.txt`, `frequency_en.txt`, матрицы `bigram_ru.bin`, `bigram_en.bin` |
| Регистронезависимость (CAPS) и Shift-пунктуация | ✅ реализованы | Поддержка `<`, `>`, `{`, `}` как соответствий русским буквам ЙЦУКЕН; снятие ограничений на CAPS |
| Внутренняя пунктуация и фонотактика | ✅ реализованы | `.pf.` $\to$ `юзаю`; `hasImpossibleCyrillicCluster` (`вьп` $\to$ `dmg`) |
| Мультимониторный статус-бар | ✅ исправлен | Чистый `com.retyper.app`, отказ от `autosaveName`, прямое рисование SF Symbol с динамической палитрой |
| OCR / Approach S | ⛔ **Удалён из прода (2026-09-14)** | Удалён из рантайма; `NSScreenCaptureUsageDescription` отсутствует; сохраняется только scoring-флаг |
| Юнит-тесты | ✅ 72/72 passed | 72 теста / 0 failures: `AlgorithmStressTests`, `FrequencyAndCaptureTests`, `LayoutMapperTests`, `LogRegressionTests`, `SyntheticKeyRegressionTests` |
| Сборка и релиз | ✅ [GitHub Release v1.4.0](https://github.com/zevatov/ReTypeR/releases/tag/v1.4.0) опубликован | Универсальный `ReTypeR.dmg` (`arm64 + x86_64`), сборка 1.4.0 / build 7; Apple Development (Team ID `3ZMM724J2P`), Hardened Runtime, без notarization; репо `zevatov/ReTypeR` public |
| Минималистичный апдейтер | ✅ реализован | [`UpdateChecker.swift`](../Sources/Services/UpdateChecker.swift): один GET-запрос `releases/latest` при открытии настроек, бейдж «Доступна X», тихий «актуально» при отсутствии релиза/сети |
| Privacy opt-in | ✅ усилен (v1.4.0) | История opt-in (`isHistoryEnabled`) + удаление `history.json` при сбросе; журнал opt-in (`isConversionLogEnabled`) |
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

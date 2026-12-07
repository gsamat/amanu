import Foundation

enum SettingsSchema {
    enum Kind {
        case toggle, choice([String]), number(unit: String), text, multilineText, list
        var isMultiline: Bool { if case .multilineText = self { true } else { false } }
    }
    struct Entry {
        let path: [String], label: String, help: String, kind: Kind, defaultValue: Any
        let hasValueDefault: Bool, needsRestart: Bool, askedInSetup: Bool
    }
    struct Section { let title: String, entries: [Entry] }

    private static func e(_ path: [String], _ en: String, _ ru: String, _ helpEN: String, _ helpRU: String, _ kind: Kind, default v: Any, restart: Bool = false, setup: Bool = false) -> Entry { Entry(path, localised(en, ru), localised(helpEN, helpRU), kind, default: v, needsRestart: restart, askedInSetup: setup) }
    private static func e(_ path: [String], _ en: String, _ ru: String, _ helpEN: String, _ helpRU: String, _ kind: Kind, as desc: String, restart: Bool = false, setup: Bool = false) -> Entry { Entry(path, localised(en, ru), localised(helpEN, helpRU), kind, describedAs: desc, needsRestart: restart, askedInSetup: setup) }
    private static func s(_ en: String, _ ru: String, _ entries: [Entry]) -> Section { Section(title: localised(en, ru), entries: entries) }

    private static func localModelEntries(supported: Bool) -> [Entry] {
        let cloud = e(["transcription", "cloud"], "Cloud engine", "Облачный движок", "Which service auto uploads to when a key is available.", "В какой сервис auto отправляет запись, когда есть ключ.", .choice(["assemblyai", "openai", "elevenlabs"]), default: "assemblyai", setup: true)
        return supported ? [
            e(["live_transcription", "enabled"], "Show a live transcript", "Показывать расшифровку по ходу встречи", "Uses an additional local NVIDIA model while a meeting is being recorded.", "Пока идёт запись, работает ещё одна локальная модель NVIDIA.", .toggle, default: false, setup: true),
            e(["transcription", "engine"], "Engine", "Движок", "auto: the cloud engine when there's a key and the network answers, parakeet otherwise.", "auto — облачный движок, когда есть ключ и отвечает сеть, иначе parakeet.", .choice(["auto", "assemblyai", "openai", "elevenlabs", "parakeet", "whisper", "gigaam"]), default: "auto", setup: true),
            cloud,
            e(["transcription", "local_engine"], "Local engine", "Локальный движок", "Which private model auto uses when the cloud is unavailable.", "Какую локальную модель auto использует, когда облако недоступно.", .choice(["parakeet", "whisper", "gigaam"]), default: "parakeet", setup: true),
            e(["transcription", "model"], "Parakeet model", "Модель parakeet", "v3 covers 25 European languages; v2 is English-only.", "v3 знает 25 европейских языков, v2 — только английский.", .choice(["v3", "v2"]), default: "v3"),
            e(["transcription", "local_diarization"], "Tell apart the far side's speakers", "Различать говорящих на той стороне", "A second local model over the system track labels several people on the other end as \"them A\", \"them B\". Off keeps one \"them\".", "Ещё одна локальная модель по дорожке системы помечает нескольких собеседников как «them A», «them B». Выключено — остаётся одно «them».", .toggle, default: false),
        ] : [
            e(["transcription", "engine"], "Engine", "Движок", "auto: the cloud engine when there's a key and the network answers, local Whisper or GigaAM otherwise; parakeet needs Apple Silicon.", "auto — облачный движок, когда есть ключ и отвечает сеть, иначе локальные Whisper или GigaAM; parakeet нужен Apple Silicon.", .choice(["auto", "assemblyai", "openai", "elevenlabs", "whisper", "gigaam"]), default: "auto", setup: true),
            cloud,
            e(["transcription", "local_engine"], "Local engine", "Локальный движок", "Which private model auto uses when the cloud is unavailable. Whisper and GigaAM run on Intel CPUs.", "Какую локальную модель auto использует, когда облако недоступно. Whisper и GigaAM работают на Intel.", .choice(["whisper", "gigaam"]), default: "whisper", setup: true),
        ]
    }

    static var sections: [Section] {
        let sec = Kind.number(unit: localised("seconds", "с")), min = Kind.number(unit: localised("minutes", "мин"))
        return [
            s("Recording by itself", "Автоматическая запись", [
                e(["auto_record", "enabled"], "Record meetings automatically", "Записывать встречи автоматически", "Start and stop on their own when a call begins and ends.", "Запись начинается и заканчивается сама, вместе со звонком.", .toggle, default: true, setup: true),
                e(["auto_record", "mic_activity"], "Start when a call app takes the mic", "Начинать по микрофону", "Fires for Zoom, Teams, Meet in a browser tab, Telegram — no per-app setup.", "Срабатывает на Zoom, Teams, Meet во вкладке браузера, Telegram — настраивать каждое приложение не нужно.", .toggle, default: true),
                e(["auto_record", "calendar"], "Start from calendar events", "Начинать по событиям календаря", "Events with other attendees or a conference link. Needs calendar access.", "События с другими участниками или ссылкой на созвон. Нужен доступ к календарю.", .toggle, default: false, restart: true),
                e(["auto_record", "start_delay_seconds"], "Wait before starting", "Ждать перед началом", "How long a call app must hold the microphone before this counts as a meeting.", "Сколько приложение звонка должно держать микрофон, чтобы это считалось встречей.", sec, default: 3),
                e(["auto_record", "stop_delay_seconds"], "Wait before stopping", "Ждать перед остановкой", "How long nobody may hold the mic, and the far end stay quiet, before it ends.", "Сколько никто не держит микрофон и молчит дальняя сторона, прежде чем встреча кончится.", sec, default: 15),
                e(["auto_record", "min_duration_seconds"], "Discard meetings shorter than", "Выбрасывать встречи короче", "A mic that opened for a few seconds was never a meeting. The wait before stopping doesn't count. Automatic recordings only.", "Микрофон, открытый на несколько секунд, встречей не был. Ожидание перед остановкой не считается. Только для автоматических записей.", sec, default: 45),
                e(["auto_record", "silence_stop_minutes"], "Stop after silence on both tracks", "Останавливать после тишины на обеих дорожках", "The backstop against an app that never releases the microphone.", "Страховка от приложения, которое так и не отпускает микрофон.", min, default: 10),
                e(["auto_record", "max_duration_minutes"], "Hard duration ceiling", "Жёсткий предел длительности", "Applies to manual recordings too — whatever this is, it stopped being a meeting.", "Касается и ручных записей: что бы это ни было, встречей оно быть перестало.", min, default: 300),
                e(["auto_record", "any_app"], "Record any app that opens the mic", "Записывать любое приложение с микрофоном", "Start from microphone activity even for apps outside the call list. Dictation tools and excluded apps still do not count.", "Начинать запись по микрофону даже для приложений вне списка звонков. Диктовка и исключённые приложения по-прежнему не учитываются.", .toggle, default: false),
                e(["auto_record", "apps"], "Call apps", "Приложения для звонков", "App names (for example, Comet) or bundle-id prefixes. Browser helpers count too. Blank restores the standard list. Applies when recording any app is off.", "Названия приложений (например, Comet) или префиксы bundle id. Вспомогательные процессы браузера тоже учитываются. Пустое поле возвращает стандартный список. Применяется, когда запись любого приложения выключена.", .list, as: localised("known call apps and browsers", "известные звонилки и браузеры")),
                e(["auto_record", "ignore_apps"], "Never count these", "Никогда не считать звонком", "Bundle ids or app names that never start a recording, whatever they do with the mic.", "Bundle id или имена приложений, которые не начинают запись, что бы они ни делали с микрофоном.", .list, as: localised("empty", "пусто")),
            ]),
            s("Audio", "Звук", [
                e(["system_audio"], "Record system audio from", "Записывать звук системы", "app: only the call app's output. all: everything the Mac plays, music and notifications included.", "app — только вывод приложения звонка. all — всё, что играет мак, вместе с музыкой и уведомлениями.", .choice(["app", "all"]), default: "app"),
                e(["mic_voice_processing"], "Cancel echo on the mic", "Гасить эхо на микрофоне", "For meetings played through speakers, so the far end isn't recorded onto your track as well. Ducks other playback while active; pointless on headphones.", "Для встреч через колонки, чтобы дальняя сторона не попадала ещё и на вашу дорожку. Пока работает, приглушает остальной звук; в наушниках бесполезно.", .toggle, default: false),
                e(["offline_echo_cancellation"], "Remove echo before transcription", "Убирать эхо перед расшифровкой", "After recording, cleans a copy of the microphone track using the other side's audio. Does not change what you hear during the call or the saved original audio.", "После записи очищает копию микрофонной дорожки по звуку собеседника. Не меняет звук во время звонка и сохранённое исходное аудио.", .toggle, default: true),
                e(["keep_audio"], "Keep the audio after transcribing", "Оставлять звук после расшифровки", "Saves one stereo M4A: your mic on the left, the other side on the right. A recording that never got a transcript is kept either way.", "Сохраняет один стереофайл M4A: ваш микрофон слева, дальняя сторона справа. Запись, которая так и не получила расшифровку, остаётся в любом случае.", .toggle, default: false, setup: true),
                e(["recordings_dir"], "Recordings folder", "Папка записей", "Where sessions land.", "Куда складываются встречи.", .text, as: "~/Recordings", setup: true),
            ]),
            s("Transcription", "Расшифровка", [e(["transcription", "enabled"], "Transcribe recordings", "Расшифровывать записи", "Off means record only; the on_stop hook still fires.", "Выключено — только запись; хук on_stop всё равно срабатывает.", .toggle, default: true, setup: true)] + localModelEntries(supported: Platform.supportsLocalModels) + [
                e(["transcription", "language_mode"], "Recognition language mode", "Режим языка распознавания", "Auto detects the language; fixed uses the language selected below.", "Автоматический режим определяет язык по аудио; фиксированный использует выбранный ниже язык.", .choice(["auto", "fixed"]), as: localised("automatic for new configurations; existing policies are preserved", "автоматически для новых настроек; прежние настройки сохраняются"), setup: true),
                e(["transcription", "language"], "Recognition language", "Язык распознавания", "Two-letter language code used only in fixed mode; ignored in auto mode.", "Двухбуквенный код языка: используется только в фиксированном режиме и не влияет на автоматический.", .text, as: localised("choose a language for fixed mode", "выберите язык для фиксированного режима"), setup: true),
                e(["transcription", "whisper", "vad"], "Whisper: detect speech before decoding", "Whisper: определять речь перед распознаванием", "Downloads a verified 0.9 MB Silero model once. Can reduce silence hallucinations, but may miss very quiet speech. Does not alter saved audio.", "Один раз скачивает проверенную модель Silero, 0,9 МБ. Может уменьшить выдуманный текст на тишине, но пропустить очень тихую речь. Не меняет сохранённое аудио.", .toggle, default: false),
                e(["transcript_echo_filter"], "Drop echoed speech", "Убирать отражённую речь", "Removes mic segments duplicating system audio — the far end coming back through the speakers.", "Убирает куски с микрофона, повторяющие звук системы, — дальнюю сторону, вернувшуюся через колонки.", .toggle, default: true),
                e(["transcription", "assemblyai", "api_key_path"], "AssemblyAI key file", "Файл ключа AssemblyAI", "Where the cloud engine's key is read from. ASSEMBLYAI_API_KEY wins over it.", "Откуда читается ключ облачного движка. ASSEMBLYAI_API_KEY важнее.", .text, as: "~/.config/amanu/keys/assemblyai"),
                e(["transcription", "assemblyai", "speech_model"], "AssemblyAI speech model", "Модель речи AssemblyAI", "Empty sends nothing and lets the API pick its own default.", "Пусто — ничего не отправляется, и API выбирает сам.", .text, as: localised("the API's own default", "выбор самого API")),
                e(["transcription", "openai", "model"], "OpenAI model", "Модель OpenAI", "The default is the only OpenAI model that returns both timings and speakers.", "По умолчанию стоит единственная модель OpenAI, которая возвращает и время, и говорящих.", .text, default: "gpt-4o-transcribe-diarize"),
                e(["transcription", "openai", "api_key_path"], "OpenAI key file", "Файл ключа OpenAI", "Where the OpenAI transcription key is read from. OPENAI_API_KEY wins over it.", "Откуда читается ключ OpenAI для расшифровки. OPENAI_API_KEY важнее.", .text, as: "~/.config/amanu/keys/openai"),
                e(["transcription", "elevenlabs", "api_key_path"], "ElevenLabs key file", "Файл ключа ElevenLabs", "Where the ElevenLabs key is read from. ELEVENLABS_API_KEY wins over it.", "Откуда читается ключ ElevenLabs. ELEVENLABS_API_KEY важнее.", .text, as: "~/.config/amanu/keys/elevenlabs"),
            ]),
            s("Summaries", "Саммари", [
                e(["summary", "enabled"], "Write a summary", "Писать саммари", "Topic, key points, decisions, action items, open questions.", "Тема, главное, решения, задачи, открытые вопросы.", .toggle, default: true, setup: true),
                e(["summary", "backend"], "Which model to ask", "У какой модели спрашивать", "auto walks the chain: claude CLI, Anthropic API, codex CLI, OpenAI API, ollama — subscriptions before metered keys. none skips summarizing without turning off the rest.", "auto идёт по цепочке: claude CLI, Anthropic API, codex CLI, OpenAI API, ollama — сначала подписки, потом платные ключи. none пропускает саммари, не выключая всего остального.", .choice(["auto", "claude-cli", "anthropic-api", "codex-cli", "openai-api", "ollama", "none"]), default: "auto"),
                e(["summary", "model"], "Anthropic model", "Модель Anthropic", "Used on the API path, and by the claude CLI once it is set here; left empty, the CLI uses whatever model Claude Code is set to.", "Для пути через API, а если задана здесь, то и для claude CLI; пусто — CLI берёт ту модель, на которую настроен Claude Code.", .text, default: "claude-opus-5"),
                e(["summary", "openai_model"], "OpenAI API model", "Модель OpenAI API", "Used by the OpenAI API. Codex uses its own configured model.", "Для OpenAI API. Codex использует модель из собственных настроек.", .text, default: "gpt-5"),
                e(["summary", "openai_base_url"], "OpenAI-compatible Base URL", "Base URL OpenAI-compatible API", "The API root, including /v1. Leave the default for OpenAI itself. Anything not on this Mac must be https.", "Корень API вместе с /v1. Для самого OpenAI оставьте значение по умолчанию. Всё, что не на этом маке, — только https.", .text, default: "https://api.openai.com/v1"),
                e(["summary", "openai_compatible"], "OpenAI-compatible service", "OpenAI-compatible сервис", "Use the custom server URL and its own key.", "Использовать URL сервера и его собственный ключ.", .toggle, default: false, setup: true),
                e(["summary", "ollama_model"], "Local model", "Локальная модель", "The fully-offline fallback.", "Запасной вариант, целиком без сети.", .text, default: "qwen3:8b"),
                e(["summary", "ollama_base_url"], "Ollama Base URL", "Base URL Ollama", "Where Amanu reaches Ollama. Another machine sees the meeting, and must be reached over https — plain http is only accepted on this Mac.", "Где Amanu находит Ollama. Другая машина увидит содержимое встречи, и адрес у неё должен быть https — простой http принимается только на этом маке.", .text, default: "http://127.0.0.1:11434"),
                e(["summary", "language"], "Summary language", "Язык саммари", "Leave empty to write in whichever language the meeting was held in.", "Пусто — саммари пишется на языке самой встречи.", .text, as: localised("the language of the meeting", "язык встречи")),
                e(["summary", "template"], "Summary template", "Шаблон саммари", "Instructions sent to the model. Clear the field to restore the built-in template.", "Инструкции для модели. Очистите поле, чтобы вернуть встроенный шаблон.", .multilineText, default: SummaryTemplate.default),
                e(["summary", "api_key_path"], "Anthropic key file", "Файл ключа Anthropic", "Where the Anthropic key is read from. ANTHROPIC_API_KEY wins over it.", "Откуда читается ключ Anthropic. ANTHROPIC_API_KEY важнее.", .text, as: "~/.config/amanu/keys/anthropic"),
                e(["summary", "openai_api_key_path"], "OpenAI key file", "Файл ключа OpenAI", "Where the key for OpenAI's own API is read from. It is sent to api.openai.com and nowhere else. OPENAI_API_KEY wins over it.", "Откуда читается ключ к API самой OpenAI. Он уходит только на api.openai.com. OPENAI_API_KEY важнее.", .text, as: "~/.config/amanu/keys/openai"),
                e(["summary", "openai_compatible_api_key_path"], "Compatible server key file", "Файл ключа совместимого сервера", "Where the key for the OpenAI Base URL is read from when it is not OpenAI's own — OpenRouter, Groq, a server of your own.", "Откуда читается ключ к OpenAI Base URL, когда это не сама OpenAI, — OpenRouter, Groq, свой сервер.", .text, as: "~/.config/amanu/keys/openai-compatible"),
            ]),
            s("Calendar and naming", "Календарь и имена", [
                e(["calendar"], "Read the calendar", "Читать календарь", "Names sessions after the meeting and records attendees. Separate from starting recordings from events.", "Называет встречу по событию и запоминает участников. Это не то же самое, что начинать запись по событию.", .toggle, default: true, restart: true),
                e(Config.Key.excludedCalendarIDs.path, "Excluded calendars", "Исключённые календари", "Calendars skipped when matching meetings or starting recordings from events.", "Календари, события которых пропускаются при подборе встреч и запуске записи.", .list, as: localised("Use all calendars", "Использовать все календари"), setup: true),
                e(["speaker_names", "enabled"], "Put names to speakers", "Подставлять имена говорящих", "Works out who \"them A\" was from the invitees and from people addressing each other, and applies it only when the transcript proves it.", "Догадывается, кто такой «them A», по участникам события и по тому, как люди обращаются друг к другу, и подставляет имя, только когда расшифровка это подтверждает.", .toggle, default: true),
                e(["user_name"], "Your name", "Ваше имя", "Used instead of \"me\". Empty falls back to the account's full name, and to \"me\" if that isn't a person's name.", "Ставится вместо «me». Пусто — берётся полное имя учётной записи, а если оно не похоже на имя человека, остаётся «me».", .text, as: localised("the account's full name", "полное имя учётной записи")),
                e(["speaker_names", "backend"], "Which model to ask", "У какой модели спрашивать", "summary sends the transcript wherever summaries go, and nowhere when they are off — only your own name is filled in then. Anything else is a choice for naming alone; none asks no model.", "summary отправляет расшифровку туда же, куда и саммари, а если саммари выключены — никуда, и подставляется только ваше имя. Любой другой вариант — выбор только для имён; none — не спрашивать никакую модель.", .choice(["summary", "auto", "claude-cli", "anthropic-api", "codex-cli", "openai-api", "ollama", "none"]), default: "summary"),
                e(["speaker_names", "model"], "Anthropic model for naming", "Модель Anthropic для имён", "Naming is an easier job than summarizing; empty uses the summary's model.", "Имена — работа проще саммари; пусто — та же модель, что у саммари.", .text, as: localised("the summary's model", "модель саммари")),
            ]),
            s("Interface", "Интерфейс", [
                e(["interface_language"], "Language of amanu's own windows", "Язык окон amanu", "auto follows the Mac. Not the language of your meetings, and not the one summaries are written in — those are settings of their own.", "auto — как на маке. Это не язык встреч и не язык саммари: у тех есть собственные настройки.", .choice(InterfaceLanguage.configuredValues), default: InterfaceLanguage.automatic, restart: true),
                e(["dock_icon"], "Show in the Dock", "Показывать в доке", "Off makes amanu a menu-bar-only accessory — which the menu bar hides when it runs out of room.", "Выключено — amanu живёт только в строке меню, а строка меню прячет значок, когда ей не хватает места.", .toggle, default: true, setup: true),
                e(["menu_bar_icon"], "Show in the menu bar", "Показывать в строке меню", "Off with the Dock icon too leaves amanu with no icon anywhere: open Amanu again to bring its window back.", "Выключено вместе со значком в доке — amanu нигде не видно: чтобы вернуть окно, откройте Amanu ещё раз.", .toggle, default: true, setup: true),
                e(["window"], "Open the window at launch", "Открывать окно при запуске", "The Dock icon opens it either way.", "Значок в доке открывает его в любом случае.", .toggle, default: true, restart: true),
                e(["on_stop"], "Run after each session", "Запускать после каждой встречи", "A shell command, given the session folder as its argument, after the transcript and summary are written.", "Команда оболочки; получает папку встречи аргументом после того, как записаны расшифровка и саммари.", .text, as: localised("nothing", "ничего")),
            ]),
            s("Statistics", "Статистика", [e(["analytics"], "Send usage statistics", "Отправлять статистику об использовании", "Feature usage with a random installation identifier; no meeting content.", "Использование функций со случайным идентификатором установки; без содержимого встреч.", .toggle, default: true, setup: true)]),
        ]
    }

    static var everyEntry: [Entry] {
        let shown = sections.flatMap(\.entries), paths = Set(shown.map(\.path))
        return shown + localModelEntries(supported: true).filter { !paths.contains($0.path) }
    }
    enum ValueDefault: Sendable, Equatable { case flag(Bool), number(Double), string(String) }
    static func valueDefault(for key: Config.Key) -> ValueDefault? { valueDefaults[key.rawValue] }
    private static let valueDefaults: [String: ValueDefault] = everyEntry.reduce(into: [:]) { defaults, entry in
        guard entry.hasValueDefault else { return }
        let key = entry.path.joined(separator: ".")
        switch (entry.kind, entry.defaultValue) {
        case (.toggle, let v as Bool): defaults[key] = .flag(v)
        case (.number, let v as Int): defaults[key] = .number(Double(v))
        case (.number, let v as Double): defaults[key] = .number(v)
        case (_, let v as String): defaults[key] = .string(v)
        default: assertionFailure("\(key) has a default of the wrong type")
        }
    }
    static var advancedSections: [Section] {
        sections.map { Section(title: $0.title, entries: $0.entries.filter { !$0.askedInSetup }) }.filter { !$0.entries.isEmpty }
    }
    static func describeDefault(_ entry: Entry) -> String {
        switch entry.kind {
        case .toggle: entry.defaultValue as? Bool == true ? localised("on", "включено") : localised("off", "выключено")
        case .number(let unit): "\(entry.defaultValue) \(unit)"
        default: "\(entry.defaultValue)"
        }
    }
    enum Input { case flag(Bool), choice(String), text(String) }
    enum Resolution { case set(Any), clear, invalid }
    static func changes(_ resolution: Resolution, from stored: Any?) -> Bool {
        switch resolution {
        case .invalid: false
        case .clear: stored != nil
        case .set(let value): !same(value, stored)
        }
    }
    private static func same(_ lhs: Any, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case let (a as Bool, b as Bool): a == b
        case let (a as String, b as String): a == b
        case let (a as [String], b as [String]): a == b
        case let (a as NSNumber, b as NSNumber): a == b
        default: false
        }
    }
    static func resolve(_ input: Input, for entry: Entry) -> Resolution {
        switch (input, entry.kind) {
        case (.flag(let on), .toggle): return entry.defaultValue as? Bool == on ? .clear : .set(on)
        case (.choice(let title), .choice(let options)): return !options.contains(title) ? .invalid : (entry.defaultValue as? String == title ? .clear : .set(title))
        case (.text(let raw), .number):
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return .clear }
            guard let n = Int(text), n > 0 else { return .invalid }
            return entry.defaultValue as? Int == n ? .clear : .set(n)
        case (.text(let raw), .text), (.text(let raw), .multilineText):
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty || (entry.hasValueDefault && entry.defaultValue as? String == text) ? .clear : .set(text)
        case (.text(let raw), .list):
            let items = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return items.isEmpty ? .clear : .set(items)
        default: return .invalid
        }
    }
    static let unrenderedKeys = ["transcription.assemblyai.api_key", "transcription.elevenlabs.api_key", "transcription.whisper.language"]
    static let deprecatedKeys = ["compress_tracks", "keep_uncompressed"]
    static var unrenderedLocalModelKeys: [String] { Platform.supportsAppleSiliconModels ? [] : ["live_transcription.enabled", "transcription.model", "transcription.local_diarization"] }
    static var knownKeys: [String] { sections.flatMap(\.entries).map { $0.path.joined(separator: ".") } + unrenderedLocalModelKeys + unrenderedKeys + deprecatedKeys }
    static func strayKeys(in config: [String: Any]) -> [String] {
        let known = Set(knownKeys)
        func walk(_ object: [String: Any], prefix: [String]) -> [String] {
            object.flatMap { key, value -> [String] in
                let path = prefix + [key], joined = path.joined(separator: ".")
                if known.contains(joined) { return [] }
                return (value as? [String: Any]).flatMap { nested in known.contains { $0.hasPrefix(joined + ".") } ? walk(nested, prefix: path) : nil } ?? [joined]
            }
        }
        return walk(config, prefix: []).sorted()
    }
}

extension SettingsSchema.Entry {
    init(_ path: [String], _ label: String, _ help: String, _ kind: SettingsSchema.Kind, default defaultValue: Any, needsRestart: Bool = false, askedInSetup: Bool = false) { self.init(path: path, label: label, help: help, kind: kind, defaultValue: defaultValue, hasValueDefault: true, needsRestart: needsRestart, askedInSetup: askedInSetup) }
    init(_ path: [String], _ label: String, _ help: String, _ kind: SettingsSchema.Kind, describedAs description: String, needsRestart: Bool = false, askedInSetup: Bool = false) { self.init(path: path, label: label, help: help, kind: kind, defaultValue: description, hasValueDefault: false, needsRestart: needsRestart, askedInSetup: askedInSetup) }
}

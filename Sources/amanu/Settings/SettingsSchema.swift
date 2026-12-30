import Foundation

/// Every setting amanu has, described once: where it lives in the config file,
/// what it does, what it defaults to, and whether changing it takes effect now
/// or at the next launch.
///
/// One list, three readers — the settings window renders it, `Config` takes
/// its defaults from it and reads only the keys it names (`Config.Key`), and
/// the README's config reference is written against it. The point is that nothing is
/// secret: a setting that exists but appears in no window and no README is a
/// setting nobody will ever find. The window follows automatically; the README
/// is prose, so `SettingsDocumentationTests` is what keeps it honest.
enum SettingsSchema {
    enum Kind {
        case toggle
        /// A fixed set of values, rendered as a pop-up.
        case choice([String])
        case number(unit: String)
        case text
        /// A wrapping, vertically roomy text field for prompts and templates.
        case multilineText
        /// A comma-separated list, stored as an array of strings.
        case list

        var isMultiline: Bool {
            if case .multilineText = self { return true }
            return false
        }
    }

    struct Entry {
        /// Path into the config JSON, e.g. `["auto_record", "start_delay_seconds"]`.
        let path: [String]
        let label: String
        /// One line saying what it does — in the window, under the control.
        let help: String
        let kind: Kind
        /// Rendered as the field's placeholder, so the default is visible
        /// without having to set it — which is what lets an untouched config
        /// file stay empty and still be readable.
        let defaultValue: Any
        /// Whether `defaultValue` is the value amanu uses when the key is
        /// absent — which `Config` then reads from here rather than writing
        /// it a second time — or only words saying what happens instead:
        /// "the language of the meeting", "the account's full name".
        let hasValueDefault: Bool
        /// True when the value is only read at startup. Saying so beats a
        /// user changing a switch and quietly getting nothing.
        let needsRestart: Bool
        /// True when the setup form already asks this, and asks it fully —
        /// every value the schema allows is reachable from a control there.
        /// Those settings are left out of the Advanced tab, which is the
        /// tab's whole premise: it is what setup doesn't ask. Asked twice in
        /// one window, in two vocabularies, they were two controls a person
        /// had to work out were the same control.
        ///
        /// It is `askedInSetup`, not `hidden`: the entry stays in the list,
        /// so `knownKeys` still knows it, the README still has to document
        /// it, and the config file still reads as a record of decisions.
        /// Partial coverage does not count: a control must expose every
        /// value before its Advanced counterpart can be omitted.
        let askedInSetup: Bool

        init(
            _ path: [String],
            _ label: String,
            _ help: String,
            _ kind: Kind,
            default defaultValue: Any,
            needsRestart: Bool = false,
            askedInSetup: Bool = false
        ) {
            self.path = path
            self.label = label
            self.help = help
            self.kind = kind
            self.defaultValue = defaultValue
            self.hasValueDefault = true
            self.needsRestart = needsRestart
            self.askedInSetup = askedInSetup
        }

        /// A setting whose absence is not a value but a behaviour, shown in
        /// the window as a sentence about it.
        init(
            _ path: [String],
            _ label: String,
            _ help: String,
            _ kind: Kind,
            describedAs description: String,
            needsRestart: Bool = false,
            askedInSetup: Bool = false
        ) {
            self.path = path
            self.label = label
            self.help = help
            self.kind = kind
            self.defaultValue = description
            self.hasValueDefault = false
            self.needsRestart = needsRestart
            self.askedInSetup = askedInSetup
        }
    }

    struct Section {
        let title: String
        let entries: [Entry]
    }

    /// The shared language decision is independent of local-model support.
    private static var languageEntries: [Entry] {
        [
            Entry(
                ["transcription", "language_mode"],
                localised("Recognition language mode", "Режим языка распознавания"),
                localised(
                    "Auto detects the language; fixed uses the language selected below.",
                    "Автоматический режим определяет язык по аудио; фиксированный использует выбранный ниже язык."),
                .choice(["auto", "fixed"]),
                describedAs: localised(
                    "automatic for new configurations; existing policies are preserved",
                    "автоматически для новых настроек; прежние настройки сохраняются"),
                askedInSetup: true),
            Entry(
                ["transcription", "language"],
                localised("Recognition language", "Язык распознавания"),
                localised(
                    "Two-letter language code used only in fixed mode; ignored in auto mode.",
                    "Двухбуквенный код языка: используется только в фиксированном режиме и не влияет на автоматический."
                ),
                .text,
                describedAs: localised("choose a language for fixed mode", "выберите язык для фиксированного режима"),
                askedInSetup: true),
            Entry(["transcription", "whisper", "vad"],
                  localised("Whisper: detect speech before decoding", "Whisper: определять речь перед распознаванием"),
                  localised(
                      "Downloads a verified 0.9 MB Silero model once. Can reduce silence hallucinations, but may miss very quiet speech. Does not alter saved audio.",
                      "Один раз скачивает проверенную модель Silero, 0,9 МБ. Может уменьшить выдуманный текст на тишине, но пропустить очень тихую речь. Не меняет сохранённое аудио."),
                  .toggle, default: false),
        ]
    }

    /// The settings that only exist where a local model can run. On Intel the
    /// window would otherwise show a live-transcript switch that does nothing
    /// and a choice of engines with only one real option in it — settings that
    /// lie are worse than settings that are missing.
    private static var localModelEntries: [Entry] {
        localModelEntries(supported: Platform.supportsLocalModels)
    }

    private static func localModelEntries(supported: Bool) -> [Entry] {
        let liveEntries = [
            Entry(["live_transcription", "enabled"],
                  localised("Show a live transcript", "Показывать расшифровку по ходу встречи"),
                  localised(
                      "Streams live captions while a meeting is being recorded, locally or through a cloud provider.",
                      "Показывает расшифровку по ходу встречи — локально или через облачный провайдер."),
                  .toggle, default: false, askedInSetup: true),
            Entry(["live_transcription", "provider"],
                  localised("Live transcript provider", "Провайдер расшифровки на лету"),
                  localised(
                      "local runs NVIDIA Nemotron on Apple Silicon; gemini, openai, and deepgram stream audio over WebSockets.",
                      "local запускает NVIDIA Nemotron на Apple Silicon; gemini, openai и deepgram передают аудио по WebSocket."),
                  .choice(["local", "gemini", "openai", "deepgram"]),
                  default: "local", askedInSetup: true),
        ]
        guard supported else {
            return liveEntries + [
                Entry(["transcription", "engine"], localised("Engine", "Движок"),
                      localised(
                          "auto: the cloud engine when there's a key and the network answers, the selected local model otherwise; parakeet needs Apple Silicon.",
                          "auto — облачный движок, когда есть ключ и отвечает сеть, иначе выбранная локальная модель; parakeet нужен Apple Silicon."),
                      .choice(["auto", "assemblyai", "openai", "elevenlabs", "whisper", "gigaam", "tinyasr"]),
                      default: "auto", askedInSetup: true),
                Entry(["transcription", "cloud"], localised("Cloud engine", "Облачный движок"),
                      localised(
                          "Which service auto uploads to when a key is available.",
                          "В какой сервис auto отправляет запись, когда есть ключ."),
                      .choice(["assemblyai", "openai", "elevenlabs"]), default: "assemblyai", askedInSetup: true),
                Entry(["transcription", "local_engine"],
                      localised("Local engine", "Локальный движок"),
                      localised(
                          "Which private model auto uses when the cloud is unavailable. Whisper, GigaAM and TinyASR run on Intel CPUs.",
                          "Какую локальную модель auto использует, когда облако недоступно. Whisper, GigaAM и TinyASR работают на Intel."),
                      .choice(["whisper", "gigaam", "tinyasr"]),
                      default: "whisper", askedInSetup: true),
            ]
        }
        return liveEntries + [
            Entry(["transcription", "engine"], localised("Engine", "Движок"),
                  localised(
                      "auto: the cloud engine when there's a key and the network answers, parakeet otherwise.",
                      "auto — облачный движок, когда есть ключ и отвечает сеть, иначе parakeet."),
                      .choice(["auto", "assemblyai", "openai", "elevenlabs", "parakeet", "whisper", "gigaam", "tinyasr"]), default: "auto", askedInSetup: true),
            Entry(["transcription", "cloud"], localised("Cloud engine", "Облачный движок"),
                  localised(
                      "Which service auto uploads to when a key is available.",
                      "В какой сервис auto отправляет запись, когда есть ключ."),
                  .choice(["assemblyai", "openai", "elevenlabs"]), default: "assemblyai", askedInSetup: true),
            Entry(["transcription", "local_engine"],
                  localised("Local engine", "Локальный движок"),
                  localised(
                      "Which private model auto uses when the cloud is unavailable.",
                      "Какую локальную модель auto использует, когда облако недоступно."),
                  .choice(["parakeet", "whisper", "gigaam", "tinyasr"]),
                  default: "parakeet", askedInSetup: true),
            Entry(["transcription", "model"], localised("Parakeet model", "Модель parakeet"),
                  localised(
                      "v3 covers 25 European languages; v2 is English-only.",
                      "v3 знает 25 европейских языков, v2 — только английский."),
                  .choice(["v3", "v2"]), default: "v3"),
            Entry(["transcription", "local_diarization"],
                  localised("Tell apart the far side's speakers",
                            "Различать говорящих на той стороне"),
                  localised(
                      "A second local model over the system track labels several people on the "
                          + "other end as \"them A\", \"them B\". Off keeps one \"them\".",
                      "Ещё одна локальная модель по дорожке системы помечает нескольких собеседников "
                          + "как «them A», «them B». Выключено — остаётся одно «them»."),
                  .toggle, default: false),
        ]
    }

    // A computed property rather than a stored one: the entries carry `Any`
    // defaults for display, which a global constant can't be under strict
    // concurrency checking, and building the list is free.
    static var sections: [Section] { [
        Section(title: localised("Recording by itself", "Автоматическая запись"), entries: [
            Entry(["auto_record", "enabled"],
                  localised("Record meetings automatically", "Записывать встречи автоматически"),
                  localised(
                      "Start and stop on their own when a call begins and ends.",
                      "Запись начинается и заканчивается сама, вместе со звонком."),
                  .toggle, default: true, askedInSetup: true),
            Entry(["auto_record", "mic_activity"],
                  localised("Start when a call app takes the mic", "Начинать по микрофону"),
                  localised(
                      "Fires for Zoom, Teams, Meet in a browser tab, Telegram — no per-app setup.",
                      "Срабатывает на Zoom, Teams, Meet во вкладке браузера, Telegram — настраивать "
                          + "каждое приложение не нужно."),
                  .toggle, default: true),
            Entry(["auto_record", "calendar"],
                  localised("Start from calendar events", "Начинать по событиям календаря"),
                  localised(
                      "Events with other attendees or a conference link. Needs calendar access.",
                      "События с другими участниками или ссылкой на созвон. Нужен доступ к календарю."),
                  .toggle, default: false, needsRestart: true),
            Entry(["auto_record", "start_delay_seconds"],
                  localised("Wait before starting", "Ждать перед началом"),
                  localised(
                      "How long a call app must hold the microphone before this counts as a meeting.",
                      "Сколько приложение звонка должно держать микрофон, чтобы это считалось встречей."),
                  .number(unit: localised("seconds", "с")), default: 3),
            Entry(["auto_record", "stop_delay_seconds"],
                  localised("Wait before stopping", "Ждать перед остановкой"),
                  localised(
                      "How long nobody may hold the mic, and the far end stay quiet, before it ends.",
                      "Сколько никто не держит микрофон и молчит дальняя сторона, прежде чем встреча "
                          + "кончится."),
                  .number(unit: localised("seconds", "с")), default: 15),
            Entry(["auto_record", "min_duration_seconds"],
                  localised("Discard meetings shorter than", "Выбрасывать встречи короче"),
                  localised(
                      "A mic that opened for a few seconds was never a meeting. The wait before "
                          + "stopping doesn't count. Automatic recordings only.",
                      "Микрофон, открытый на несколько секунд, встречей не был. Ожидание перед "
                          + "остановкой не считается. Только для автоматических записей."),
                  .number(unit: localised("seconds", "с")), default: 45),
            Entry(["auto_record", "silence_stop_minutes"],
                  localised("Stop after silence on both tracks", "Останавливать после тишины на обеих дорожках"),
                  localised(
                      "The backstop against an app that never releases the microphone.",
                      "Страховка от приложения, которое так и не отпускает микрофон."),
                  .number(unit: localised("minutes", "мин")), default: 10),
            Entry(["auto_record", "max_duration_minutes"],
                  localised("Hard duration ceiling", "Жёсткий предел длительности"),
                  localised(
                      "Applies to manual recordings too — whatever this is, it stopped being a meeting.",
                      "Касается и ручных записей: что бы это ни было, встречей оно быть перестало."),
                  .number(unit: localised("minutes", "мин")), default: 300),
            Entry(["auto_record", "any_app"],
                  localised("Record any app that opens the mic", "Записывать любое приложение с микрофоном"),
                  localised(
                      "Start from microphone activity even for apps outside the call list. "
                          + "Dictation tools and excluded apps still do not count.",
                      "Начинать запись по микрофону даже для приложений вне списка звонков. "
                          + "Диктовка и исключённые приложения по-прежнему не учитываются."),
                  .toggle, default: false),
            Entry(["auto_record", "apps"], localised("Call apps", "Приложения для звонков"),
                  localised(
                      "App names (for example, Comet) or bundle-id prefixes. Browser helpers count too. "
                          + "Blank restores the standard list. Applies when recording any app is off.",
                      "Названия приложений (например, Comet) или префиксы bundle id. "
                          + "Вспомогательные процессы браузера тоже учитываются. "
                          + "Пустое поле возвращает стандартный список. "
                          + "Применяется, когда запись любого приложения выключена."),
                  .list,
                  describedAs: localised(
                      "known call apps and browsers", "известные звонилки и браузеры")),
            Entry(["auto_record", "ignore_apps"],
                  localised("Never count these", "Никогда не считать звонком"),
                  localised(
                      "Bundle ids or app names that never start a recording, whatever they do with the mic.",
                      "Bundle id или имена приложений, которые не начинают запись, что бы они ни "
                          + "делали с микрофоном."),
                  .list, describedAs: localised("empty", "пусто")),
        ]),

        Section(title: localised("Audio", "Звук"), entries: [
            Entry(["system_audio"],
                  localised("Record system audio from", "Записывать звук системы"),
                  localised(
                      "app: only the call app's output. all: everything the Mac plays, music and notifications included.",
                      "app — только вывод приложения звонка. all — всё, что играет мак, вместе с "
                          + "музыкой и уведомлениями."),
                  .choice(["app", "all"]), default: "app"),
            Entry(["mic_voice_processing"],
                  localised("Cancel echo on the mic", "Гасить эхо на микрофоне"),
                  localised(
                      "For meetings played through speakers, so the far end isn't recorded onto your track as well. Ducks other playback while active; pointless on headphones.",
                      "Для встреч через колонки, чтобы дальняя сторона не попадала ещё и на вашу "
                          + "дорожку. Пока работает, приглушает остальной звук; в наушниках бесполезно."),
                  .toggle, default: false),
            Entry(["offline_echo_cancellation"],
                  localised("Remove echo before transcription", "Убирать эхо перед расшифровкой"),
                  localised(
                      "After recording, cleans a copy of the microphone track using the other side's audio. Does not change what you hear during the call or the saved original audio.",
                      "После записи очищает копию микрофонной дорожки по звуку собеседника. Не меняет звук во время звонка и сохранённое исходное аудио."),
                  .toggle, default: true),
            Entry(["keep_audio"],
                  localised("Keep the audio after transcribing", "Оставлять звук после расшифровки"),
                  localised(
                      "Saves one stereo M4A: your mic on the left, the other side on the right. A recording that never got a transcript is kept either way.",
                      "Сохраняет один стереофайл M4A: ваш микрофон слева, дальняя сторона справа. "
                          + "Запись, которая так и не получила расшифровку, остаётся в любом случае."),
                  .toggle, default: false, askedInSetup: true),
            Entry(["recordings_dir"], localised("Recordings folder", "Папка записей"),
                  localised("Where sessions land.", "Куда складываются встречи."),
                  .text, describedAs: "~/Recordings", askedInSetup: true),
        ]),

        Section(title: localised("Transcription", "Расшифровка"), entries: [
            Entry(["transcription", "enabled"],
                  localised("Transcribe recordings", "Расшифровывать записи"),
                  localised(
                      "Off means record only; the on_stop hook still fires.",
                      "Выключено — только запись; хук on_stop всё равно срабатывает."),
                  .toggle, default: true, askedInSetup: true),
        ] + localModelEntries + languageEntries + [
            Entry(["transcript_echo_filter"],
                  localised("Drop echoed speech", "Убирать отражённую речь"),
                  localised(
                      "Removes mic segments duplicating system audio — the far end coming back through the speakers.",
                      "Убирает куски с микрофона, повторяющие звук системы, — дальнюю сторону, "
                          + "вернувшуюся через колонки."),
                  .toggle, default: true),
            Entry(["transcription", "assemblyai", "api_key_path"],
                  localised("AssemblyAI key file", "Файл ключа AssemblyAI"),
                  localised(
                      "Where the cloud engine's key is read from. ASSEMBLYAI_API_KEY wins over it.",
                      "Откуда читается ключ облачного движка. ASSEMBLYAI_API_KEY важнее."),
                  .text, describedAs: "~/.config/amanu/keys/assemblyai"),
            Entry(["transcription", "assemblyai", "speech_model"],
                  localised("AssemblyAI speech model", "Модель речи AssemblyAI"),
                  localised(
                      "Empty sends nothing and lets the API pick its own default.",
                      "Пусто — ничего не отправляется, и API выбирает сам."),
                  .text, describedAs: localised("the API's own default", "выбор самого API")),
            Entry(["transcription", "openai", "model"], localised("OpenAI model", "Модель OpenAI"),
                  localised(
                      "The default is the only OpenAI model that returns both timings and speakers.",
                      "По умолчанию стоит единственная модель OpenAI, которая возвращает и время, "
                          + "и говорящих."),
                  .text, default: "gpt-4o-transcribe-diarize"),
            Entry(["transcription", "openai", "api_key_path"],
                  localised("OpenAI key file", "Файл ключа OpenAI"),
                  localised(
                      "Where the OpenAI transcription key is read from. OPENAI_API_KEY wins over it.",
                      "Откуда читается ключ OpenAI для расшифровки. OPENAI_API_KEY важнее."),
                  .text, describedAs: "~/.config/amanu/keys/openai"),
            Entry(["transcription", "elevenlabs", "api_key_path"],
                  localised("ElevenLabs key file", "Файл ключа ElevenLabs"),
                  localised(
                      "Where the ElevenLabs key is read from. ELEVENLABS_API_KEY wins over it.",
                      "Откуда читается ключ ElevenLabs. ELEVENLABS_API_KEY важнее."),
                  .text, describedAs: "~/.config/amanu/keys/elevenlabs"),
            Entry(["live_transcription", "gemini", "model"],
                  localised("Gemini live model", "Live-модель Gemini"),
                  localised(
                      "Google Gemini Live API model for real-time captions.",
                      "Модель Google Gemini Live API для расшифровки на лету."),
                  .text, default: "gemini-transcribe-live-1"),
            Entry(["live_transcription", "gemini", "api_key_path"],
                  localised("Gemini key file", "Файл ключа Gemini"),
                  localised(
                      "Where the Gemini key is read from. GEMINI_API_KEY or GOOGLE_API_KEY wins over it.",
                      "Откуда читается ключ Gemini. GEMINI_API_KEY или GOOGLE_API_KEY важнее."),
                  .text, describedAs: "~/.config/amanu/keys/gemini"),
            Entry(["live_transcription", "openai", "model"],
                  localised("OpenAI live model", "Live-модель OpenAI"),
                  localised(
                      "OpenAI Realtime API model for live captions. Reuses your OpenAI API key.",
                      "Модель OpenAI Realtime API для расшифровки на лету. Использует тот же ключ OpenAI."),
                  .text, default: "gpt-live-transcribe"),
            Entry(["live_transcription", "deepgram", "model"],
                  localised("Deepgram live model", "Live-модель Deepgram"),
                  localised(
                      "Deepgram streaming model: nova-3 on /v1/listen or flux-general-multi on /v2/listen.",
                      "Потоковая модель Deepgram: nova-3 через /v1/listen или flux-general-multi через /v2/listen."),
                  .text, default: "nova-3"),
            Entry(["live_transcription", "deepgram", "api_key_path"],
                  localised("Deepgram key file", "Файл ключа Deepgram"),
                  localised(
                      "Where the Deepgram key is read from. DEEPGRAM_API_KEY wins over it.",
                      "Откуда читается ключ Deepgram. DEEPGRAM_API_KEY важнее."),
                  .text, describedAs: "~/.config/amanu/keys/deepgram"),
        ]),

        Section(title: localised("Summaries", "Саммари"), entries: [
            Entry(["summary", "enabled"],
                  localised("Write a summary", "Писать саммари"),
                  localised(
                      "Topic, key points, decisions, action items, open questions.",
                      "Тема, главное, решения, задачи, открытые вопросы."),
                  .toggle, default: true, askedInSetup: true),
            Entry(["summary", "backend"],
                  localised("Which model to ask", "У какой модели спрашивать"),
                  localised(
                      "auto walks the chain: claude CLI, Anthropic API, codex CLI, OpenAI API, ollama — subscriptions before metered keys. none skips summarizing without turning off the rest.",
                      "auto идёт по цепочке: claude CLI, Anthropic API, codex CLI, OpenAI API, "
                          + "ollama — сначала подписки, потом платные ключи. none пропускает саммари, "
                          + "не выключая всего остального."),
                  .choice(["auto", "claude-cli", "anthropic-api", "codex-cli", "openai-api", "ollama", "none"]),
                  default: "auto"),
            Entry(["summary", "model"],
                  localised("Anthropic model", "Модель Anthropic"),
                  localised(
                      "Used on the Anthropic API path, and as fallback for the claude CLI when Claude Code CLI model is empty.",
                      "Для пути через Anthropic API, а также как запасной вариант для claude CLI, если "
                          + "отдельная модель Claude Code CLI не задана."),
                  .text, default: "claude-opus-5"),
            Entry(["summary", "claude_cli_model"],
                  localised("Claude Code CLI model", "Модель Claude Code CLI"),
                  localised(
                      "Optional model override passed to claude --model. Empty lets Claude Code use its own default (or summary.model if set).",
                      "Необязательная модель для claude --model. Пусто — Claude Code использует свою "
                          + "модель по умолчанию (или summary.model, если она задана)."),
                  .text, describedAs: localised("Claude Code's own default", "выбор самого Claude Code")),
            Entry(["summary", "claude_cli_effort"],
                  localised("Claude Code reasoning effort", "Глубина рассуждений Claude Code"),
                  localised(
                      "Optional --effort level for Claude Code. default omits the flag; available levels depend on the model and CLI version.",
                      "Необязательный уровень --effort для Claude Code. default не передаёт флаг; "
                          + "доступные уровни зависят от модели и версии CLI."),
                  .choice(["default", "low", "medium", "high", "xhigh", "max"]),
                  default: "default"),
            Entry(["summary", "codex_cli_model"],
                  localised("Codex CLI model", "Модель Codex CLI"),
                  localised(
                      "Optional model override passed to codex exec --model. Empty lets Codex use its own configured model.",
                      "Необязательная модель для codex exec --model. Пусто — Codex использует модель "
                          + "из собственных настроек."),
                  .text, describedAs: localised("Codex's own default", "выбор самого Codex")),
            Entry(["summary", "codex_cli_effort"],
                  localised("Codex reasoning effort", "Глубина рассуждений Codex"),
                  localised(
                      "Optional model_reasoning_effort override for Codex. default omits the flag; available levels depend on the model and CLI version.",
                      "Необязательный уровень model_reasoning_effort для Codex. default не передаёт флаг; "
                          + "доступные уровни зависят от модели и версии CLI."),
                  .choice(["default", "minimal", "low", "medium", "high", "xhigh"]),
                  default: "default"),
            Entry(["summary", "openai_model"],
                  localised("OpenAI API model", "Модель OpenAI API"),
                  localised(
                      "Used by the OpenAI API. Codex uses Codex CLI model or its own configured model.",
                      "Для OpenAI API. Codex использует модель Codex CLI или собственные настройки."),
                  .text, default: "gpt-5"),
            Entry(["summary", "openai_base_url"],
                  localised("OpenAI-compatible Base URL", "Base URL OpenAI-compatible API"),
                  localised(
                      "The API root, including /v1. Leave the default for OpenAI itself. Anything not on this Mac must be https.",
                      "Корень API вместе с /v1. Для самого OpenAI оставьте значение по умолчанию. "
                          + "Всё, что не на этом маке, — только https."),
                  .text, default: "https://api.openai.com/v1"),
            Entry(["summary", "openai_compatible"],
                  localised("OpenAI-compatible service", "OpenAI-compatible сервис"),
                  localised("Use the custom server URL and its own key.",
                            "Использовать URL сервера и его собственный ключ."),
                  .toggle, default: false, askedInSetup: true),
            Entry(["summary", "ollama_model"],
                  localised("Local model", "Локальная модель"),
                  localised("The fully-offline fallback.", "Запасной вариант, целиком без сети."),
                  .text, default: "qwen3:8b"),
            Entry(["summary", "ollama_base_url"],
                  localised("Ollama Base URL", "Base URL Ollama"),
                  localised(
                      "Where Amanu reaches Ollama. Another machine sees the meeting, and must be reached over https — plain http is only accepted on this Mac.",
                      "Где Amanu находит Ollama. Другая машина увидит содержимое встречи, и адрес у неё "
                          + "должен быть https — простой http принимается только на этом маке."),
                  .text, default: "http://127.0.0.1:11434"),
            Entry(["summary", "language"],
                  localised("Summary language", "Язык саммари"),
                  localised(
                      "Leave empty to write in whichever language the meeting was held in.",
                      "Пусто — саммари пишется на языке самой встречи."),
                  .text, describedAs: localised("the language of the meeting", "язык встречи")),
            Entry(["summary", "template"],
                  localised("Summary template", "Шаблон саммари"),
                  localised(
                      "Instructions sent to the model. Clear the field to restore the built-in template.",
                      "Инструкции для модели. Очистите поле, чтобы вернуть встроенный шаблон."),
                  .multilineText, default: SummaryTemplate.default),
            Entry(["summary", "api_key_path"],
                  localised("Anthropic key file", "Файл ключа Anthropic"),
                  localised(
                      "Where the Anthropic key is read from. ANTHROPIC_API_KEY wins over it.",
                      "Откуда читается ключ Anthropic. ANTHROPIC_API_KEY важнее."),
                  .text, describedAs: "~/.config/amanu/keys/anthropic"),
            Entry(["summary", "openai_api_key_path"],
                  localised("OpenAI key file", "Файл ключа OpenAI"),
                  localised(
                      "Where the key for OpenAI's own API is read from. It is sent to "
                          + "api.openai.com and nowhere else. OPENAI_API_KEY wins over it.",
                      "Откуда читается ключ к API самой OpenAI. Он уходит только на "
                          + "api.openai.com. OPENAI_API_KEY важнее."),
                  .text, describedAs: "~/.config/amanu/keys/openai"),
            Entry(["summary", "openai_compatible_api_key_path"],
                  localised("Compatible server key file", "Файл ключа совместимого сервера"),
                  localised(
                      "Where the key for the OpenAI Base URL is read from when it is not "
                          + "OpenAI's own — OpenRouter, Groq, a server of your own.",
                      "Откуда читается ключ к OpenAI Base URL, когда это не сама OpenAI, — "
                          + "OpenRouter, Groq, свой сервер."),
                  .text, describedAs: "~/.config/amanu/keys/openai-compatible"),
        ]),

        Section(title: localised("Calendar and naming", "Календарь и имена"), entries: [
            Entry(["calendar"],
                  localised("Read the calendar", "Читать календарь"),
                  localised(
                      "Names sessions after the meeting and records attendees. Separate from starting recordings from events.",
                      "Называет встречу по событию и запоминает участников. Это не то же самое, что "
                          + "начинать запись по событию."),
                  .toggle, default: true, needsRestart: true),
            Entry(Config.Key.excludedCalendarIDs.path,
                  localised("Excluded calendars", "Исключённые календари"),
                  localised(
                      "Calendars skipped when matching meetings or starting recordings from events.",
                      "Календари, события которых пропускаются при подборе встреч и запуске записи."),
                  .list, describedAs: localised("Use all calendars", "Использовать все календари"),
                  askedInSetup: true),
            Entry(["speaker_names", "enabled"],
                  localised("Put names to speakers", "Подставлять имена говорящих"),
                  localised(
                      "Works out who \"them A\" was from the invitees and from people addressing each other, and applies it only when the transcript proves it.",
                      "Догадывается, кто такой «them A», по участникам события и по тому, как люди "
                          + "обращаются друг к другу, и подставляет имя, только когда расшифровка это "
                          + "подтверждает."),
                  .toggle, default: true),
            Entry(["user_name"],
                  localised("Your name", "Ваше имя"),
                  localised(
                      "Used instead of \"me\". Empty falls back to the account's full name, and to \"me\" if that isn't a person's name.",
                      "Ставится вместо «me». Пусто — берётся полное имя учётной записи, а если оно не "
                          + "похоже на имя человека, остаётся «me»."),
                  .text,
                  describedAs: localised(
                      "the account's full name", "полное имя учётной записи")),
            Entry(["speaker_names", "backend"],
                  localised("Which model to ask", "У какой модели спрашивать"),
                  localised(
                      "summary sends the transcript wherever summaries go, and nowhere when they are off — only your own name is filled in then. Anything else is a choice for naming alone; none asks no model.",
                      "summary отправляет расшифровку туда же, куда и саммари, а если саммари выключены — "
                          + "никуда, и подставляется только ваше имя. Любой другой вариант — выбор только "
                          + "для имён; none — не спрашивать никакую модель."),
                  .choice([
                      "summary", "auto", "claude-cli", "anthropic-api", "codex-cli", "openai-api",
                      "ollama", "none",
                  ]),
                  default: "summary"),
            Entry(["speaker_names", "model"],
                  localised("Anthropic model for naming", "Модель Anthropic для имён"),
                  localised(
                      "Naming is an easier job than summarizing; empty uses the summary's model.",
                      "Имена — работа проще саммари; пусто — та же модель, что у саммари."),
                  .text, describedAs: localised("the summary's model", "модель саммари")),
        ]),

        Section(title: localised("Interface", "Интерфейс"), entries: [
            // The one setting on this list that changes the words the rest of
            // it is written in. It is named at length because two other
            // settings are called language and mean other people's words —
            // see `InterfaceLanguage`.
            Entry(["interface_language"],
                  localised("Language of amanu's own windows", "Язык окон amanu"),
                  localised(
                      "auto follows the Mac. Not the language of your meetings, and not the one "
                          + "summaries are written in — those are settings of their own.",
                      "auto — как на маке. Это не язык встреч и не язык саммари: у тех есть "
                          + "собственные настройки."),
                  .choice(InterfaceLanguage.configuredValues),
                  default: InterfaceLanguage.automatic, needsRestart: true),
            Entry(["dock_icon"],
                  localised("Show in the Dock", "Показывать в доке"),
                  localised(
                      "Off makes amanu a menu-bar-only accessory — which the menu bar hides when it runs out of room.",
                      "Выключено — amanu живёт только в строке меню, а строка меню прячет значок, "
                          + "когда ей не хватает места."),
                  .toggle, default: true, askedInSetup: true),
            Entry(["menu_bar_icon"],
                  localised("Show in the menu bar", "Показывать в строке меню"),
                  localised(
                      "Off with the Dock icon too leaves amanu with no icon anywhere: open Amanu "
                          + "again to bring its window back.",
                      "Выключено вместе со значком в доке — amanu нигде не видно: чтобы вернуть "
                          + "окно, откройте Amanu ещё раз."),
                  .toggle, default: true, askedInSetup: true),
            Entry(["window"],
                  localised("Open the window at launch", "Открывать окно при запуске"),
                  localised(
                      "Opening Amanu again opens it either way.",
                      "Если открыть Amanu ещё раз, окно откроется в любом случае."),
                  .toggle, default: true, needsRestart: true),
            Entry(["on_stop"],
                  localised("Run after each session", "Запускать после каждой встречи"),
                  localised(
                      "A shell command, given the session folder as its argument, after the transcript and summary are written.",
                      "Команда оболочки; получает папку встречи аргументом после того, как записаны "
                          + "расшифровка и саммари."),
                  .text, describedAs: localised("nothing", "ничего")),
        ]),
        Section(title: localised("Statistics", "Статистика"), entries: [
            Entry(["analytics"],
                  localised(
                      "Send usage statistics",
                      "Отправлять статистику об использовании"),
                  localised(
                      "Feature usage with a random installation identifier; no meeting content.",
                      "Использование функций со случайным идентификатором установки; без содержимого встреч."),
                  .toggle, default: true, askedInSetup: true),
        ]),
    ] }

    /// Every entry, including the Apple Silicon ones on a Mac that does not
    /// show them: those settings are still read there — see
    /// `unrenderedLocalModelKeys` — and a read needs its default and its kind.
    static var everyEntry: [Entry] {
        let shown = sections.flatMap(\.entries)
        let paths = Set(shown.map(\.path))
        return shown + localModelEntries(supported: true).filter { !paths.contains($0.path) }
    }

    // MARK: - defaults as values

    /// A default as `Config` uses it.
    enum ValueDefault: Sendable, Equatable {
        case flag(Bool)
        case number(Double)
        case string(String)
    }

    /// What a setting is when the file does not say, for the entries whose
    /// default is a value — nil for the ones described in words, and for a
    /// key the schema does not have.
    static func valueDefault(for key: Config.Key) -> ValueDefault? {
        valueDefaults[key.rawValue]
    }

    /// Built once. Only the defaults that are values go in, and none of those
    /// is ever translated — a switch is on in every language — so the
    /// language in force when this is first asked for makes no difference.
    private static let valueDefaults: [String: ValueDefault] = {
        var defaults: [String: ValueDefault] = [:]
        for entry in everyEntry where entry.hasValueDefault {
            let key = entry.path.joined(separator: ".")
            switch (entry.kind, entry.defaultValue) {
            case (.toggle, let value as Bool): defaults[key] = .flag(value)
            case (.number, let value as Int): defaults[key] = .number(Double(value))
            case (.number, let value as Double): defaults[key] = .number(value)
            case (_, let value as String): defaults[key] = .string(value)
            default: assertionFailure("\(key) has a default of the wrong type")
            }
        }
        return defaults
    }()

    /// `sections` minus what setup already asks, which is what the Advanced
    /// tab draws. A section emptied by the filter is dropped with it rather
    /// than left as a heading over nothing.
    ///
    /// The filter lives here, beside the flag it reads, so that the window
    /// keeps holding no list of its own — the thing that stops the two from
    /// drifting. `sections` stays the whole list, and everything else that
    /// asks the schema a question about *settings* rather than about controls
    /// — `knownKeys`, the README test — goes on asking that one.
    static var advancedSections: [Section] {
        sections.compactMap { section in
            let entries = section.entries.filter { !$0.askedInSetup }
            return entries.isEmpty ? nil : Section(title: section.title, entries: entries)
        }
    }

    /// The default in words, for the grey of an empty field.
    ///
    /// Every setting has one and it is worth showing: a control says what it
    /// is set to and never what it would do if nobody had set it. Booleans
    /// read as the switch reads — on, off — and a number carries its unit,
    /// because "12" on its own is a question.
    static func describeDefault(_ entry: Entry) -> String {
        switch entry.kind {
        case .toggle:
            return entry.defaultValue as? Bool == true
                ? localised("on", "включено")
                : localised("off", "выключено")
        case .number(let unit):
            return "\(entry.defaultValue) \(unit)"
        default:
            return "\(entry.defaultValue)"
        }
    }

    // MARK: - what a control's contents mean

    /// What the user just did to a control, in terms the schema understands.
    /// Deliberately not AppKit types: the rule below is the fiddly part of the
    /// settings window and it should be testable without a window.
    enum Input {
        case flag(Bool)
        case choice(String)
        /// Whatever is in a text field, untrimmed.
        case text(String)
    }

    enum Resolution {
        case set(Any)
        /// Remove the key: the value is the default, or was emptied.
        case clear
        /// Unusable — letters in a number field. Change nothing and put the
        /// stored value back on screen.
        case invalid
    }

    /// Whether committing this resolution would change the file at all.
    ///
    /// A text field commits when it loses focus, and focus is lost for
    /// reasons that have nothing to do with typing: the tab changed, another
    /// window took over, the window closed. Each of those used to write the
    /// value back exactly as it already was — same bytes, new timestamp, and
    /// a redraw announced to every open window. The timestamp on that file is
    /// the only evidence anyone has that a setting was changed, so writing is
    /// for changes.
    static func changes(_ resolution: Resolution, from stored: Any?) -> Bool {
        switch resolution {
        case .invalid: return false
        case .clear: return stored != nil
        case .set(let value): return !same(value, stored)
        }
    }

    /// Two JSON values compared as the file would hold them. Anything this
    /// can't recognise counts as different, so an unknown shape is written
    /// rather than silently kept.
    private static func same(_ lhs: Any, _ rhs: Any?) -> Bool {
        guard let rhs else { return false }
        switch (lhs, rhs) {
        case let (a as Bool, b as Bool): return a == b
        case let (a as String, b as String): return a == b
        case let (a as [String], b as [String]): return a == b
        case let (a as NSNumber, b as NSNumber): return a == b
        default: return false
        }
    }

    /// Turn a control's contents into what should be in the config file.
    ///
    /// The one rule worth stating: a value equal to the default is *cleared*,
    /// not written. A config that only holds what you changed keeps reading as
    /// a list of your decisions, and a default that improves in a later
    /// version reaches you instead of being frozen into your file the first
    /// time you opened this window. An emptied field means "unset" for the
    /// same reason — the alternative is storing an empty string that no
    /// caller expects.
    static func resolve(_ input: Input, for entry: Entry) -> Resolution {
        switch (input, entry.kind) {
        case (.flag(let on), .toggle):
            return entry.defaultValue as? Bool == on ? .clear : .set(on)

        case (.choice(let title), .choice(let options)):
            guard options.contains(title) else { return .invalid }
            return entry.defaultValue as? String == title ? .clear : .set(title)

        case (.text(let raw), .number):
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return .clear }
            guard let number = Int(text), number > 0 else { return .invalid }
            return entry.defaultValue as? Int == number ? .clear : .set(number)

        case (.text(let raw), .text), (.text(let raw), .multilineText):
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty || (entry.hasValueDefault && entry.defaultValue as? String == text) {
                return .clear
            }
            return .set(text)

        case (.text(let raw), .list):
            let items = raw.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return items.isEmpty ? .clear : .set(items)

        default:
            return .invalid
        }
    }

    /// Settings the program reads but the window deliberately doesn't show.
    ///
    /// API keys pasted into the config file are secrets, and a text field
    /// would put them into screenshots; key-file paths are offered instead.
    /// The retired Whisper language key is read for compatibility only. Keys
    /// listed here still count as known — a setting amanu obeys must never be
    /// reported as one it ignores.
    static let unrenderedKeys = [
        "transcription.assemblyai.api_key", "transcription.elevenlabs.api_key",
        // Read-only compatibility for configurations written before the shared mode.
        "transcription.whisper.language",
    ]

    /// Older releases exposed these choices. Retained audio now always becomes
    /// one compact stereo M4A, but accepting the keys keeps an old config from
    /// being reported as misspelled until its owner next edits the file.
    static let deprecatedKeys = ["compress_tracks", "keep_uncompressed"]

    /// The settings above that this slice does not render, because there is no
    /// local model behind them. They stay *known*: a config carrying them on
    /// an Intel Mac is not misspelled, and reporting a working setting as
    /// unread is the one direction `strayKeys` must never fail in.
    static var unrenderedLocalModelKeys: [String] {
        Platform.supportsAppleSiliconModels
            ? []
            : ["transcription.model", "transcription.local_diarization"]
    }

    /// Every key the program understands, as `a.b` strings — used to spot
    /// settings in a config file that nothing reads (a typo, or a key from an
    /// older version).
    static var knownKeys: [String] {
        sections.flatMap { $0.entries }.map { $0.path.joined(separator: ".") }
            + unrenderedLocalModelKeys
            + unrenderedKeys
            + deprecatedKeys
    }

    /// Keys present in a config file that nothing reads.
    ///
    /// Here rather than in the window because it is the schema's own question
    /// — and because getting it wrong is invisible in the direction that
    /// matters: a *false* stray tells someone their working setting is
    /// ignored, which is worse than the silence this list was built to break.
    static func strayKeys(in config: [String: Any]) -> [String] {
        let known = Set(knownKeys)
        var stray: [String] = []

        func walk(_ object: [String: Any], prefix: [String]) {
            for (key, value) in object {
                let path = prefix + [key]
                let joined = path.joined(separator: ".")
                if known.contains(joined) { continue }
                if let nested = value as? [String: Any] {
                    // A branch on the way to known leaves is not itself stray.
                    if known.contains(where: { $0.hasPrefix(joined + ".") }) {
                        walk(nested, prefix: path)
                        continue
                    }
                }
                stray.append(joined)
            }
        }
        walk(config, prefix: [])
        return stray.sorted()
    }
}

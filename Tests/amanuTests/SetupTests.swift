import AppKit
import Foundation
import Testing
@testable import amanu

@Suite(.serialized)
struct SetupTests {
    @Test("Completing setup survives a later process and reset makes it pending again")
    func completionRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-setup-test-\(UUID().uuidString)")
        let state = root.appendingPathComponent("nested/setup.json")
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(SetupState.isPending(at: state))

        SetupState.markCompleted(at: state)
        #expect(SetupState.completedVersion(at: state) == 1)
        #expect(!SetupState.isPending(at: state))

        SetupState.reset(at: state)
        #expect(SetupState.isPending(at: state))
    }

    @Test("The setup subcommand routes to the setup launcher")
    func setupCommandIsRegistered() throws {
        let command = try Amanu.parseAsRoot(["setup"])
        #expect(command is Setup)
    }

    @Test("System-audio setup retries silence and refused taps, but not a heard tone")
    @MainActor
    func systemAudioRetryPolicy() {
        #expect(SetupPermissions.needsSystemAudioTest(nil))
        #expect(SetupPermissions.needsSystemAudioTest(.silent))
        #expect(SetupPermissions.needsSystemAudioTest(.refused("permission denied")))
        #expect(!SetupPermissions.needsSystemAudioTest(.heard))
    }

    @Test("A heard tone is believed for a month, and then measured again")
    @MainActor
    func systemAudioMemory() {
        let heard = Date(timeIntervalSince1970: 1_000_000)
        let week = heard.addingTimeInterval(7 * 24 * 60 * 60)
        let quarter = heard.addingTimeInterval(90 * 24 * 60 * 60)

        #expect(SetupPermissions.rememberedSystemAudio(heardAt: heard, now: week) == .heard)
        #expect(SetupPermissions.rememberedSystemAudio(heardAt: heard, now: quarter) == nil)
        #expect(SetupPermissions.rememberedSystemAudio(heardAt: nil, now: week) == nil)
        // A clock that went backwards is not evidence of anything.
        #expect(SetupPermissions.rememberedSystemAudio(
            heardAt: quarter, now: heard) == nil)
    }

    @Test("The remembered tone survives marking setup complete, and vice versa")
    func systemAudioMemoryRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = dir.appendingPathComponent("setup.json")

        let heard = Date(timeIntervalSince1970: 1_700_000_000)
        SetupState.rememberSystemAudioHeard(now: heard, at: state)
        SetupState.markCompleted(at: state)

        #expect(SetupState.systemAudioHeardAt(at: state) == heard)
        #expect(SetupState.isPending(at: state) == false)

        // `amanu setup` resets the window's own state; a measurement of the
        // machine is not part of that.
        SetupState.reset(at: state)
        #expect(SetupState.isPending(at: state))
        #expect(SetupState.systemAudioHeardAt(at: state) == heard)
    }

    @Test("Doctor reports when the system-audio path was last proven")
    func doctorReportsRememberedSystemAudioTest() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let check = DoctorReport.checkSystemAudio(
            isBundled: true,
            heardAt: now.addingTimeInterval(-8 * 24 * 60 * 60),
            now: now
        )

        guard case .ok = check.status else {
            Issue.record("A recent successful tone test should be reported as healthy.")
            return
        }
        #expect(check.remediation?.contains("8 days ago") == true)
    }

    /// The warning is for a conversation with one side missing: you have
    /// spoken lately and the far end has said nothing for five minutes. The
    /// scope is passed but decides nothing — both kinds of tap can lose their
    /// permission silently — so it is not what this varies; the timings are.
    @Test("Far-end silence warns only when you are talking and the far end has not for five minutes")
    func farEndSilenceWarning() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func warns(started: TimeInterval, spoke: TimeInterval?, heard: TimeInterval?) -> Bool {
            RecordingSession.shouldWarnAboutFarEndSilence(
                scope: .everything,
                recordingStartedAt: now.addingTimeInterval(-started),
                micLastSoundAt: spoke.map { now.addingTimeInterval(-$0) },
                systemLastSoundAt: heard.map { now.addingTimeInterval(-$0) },
                now: now)
        }

        #expect(warns(started: 601, spoke: 20, heard: nil))
        #expect(warns(started: 3600, spoke: 20, heard: 301))
        #expect(!warns(started: 299, spoke: 20, heard: nil), "too early to call it silence")
        #expect(!warns(started: 3600, spoke: 20, heard: 60), "the far end spoke a minute ago")
        #expect(!warns(started: 3600, spoke: 180, heard: nil), "nobody is talking at all")
        #expect(!warns(started: 3600, spoke: nil, heard: nil))
    }

    @Test("First-run setup bypasses a denied microphone, not a broken recordings folder")
    func doctorRepairBoundary() {
        let microphone = Check(name: "microphone", status: .fail("denied"), remediation: nil)
        let recordings = Check(
            name: "recordings folder", status: .fail("not writable"), remediation: nil)

        #expect(DoctorReport.canContinueIntoSetup([microphone]))
        #expect(!DoctorReport.canContinueIntoSetup([microphone, recordings]))
    }

    /// A recordings root holding one session that is being recorded right now,
    /// claimed by this process — which is the only pid a test can be sure is
    /// still alive when the check runs.
    private func rootWithLiveRecording(
        named name: String, startedSecondsAgo: TimeInterval
    ) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-doctor-\(UUID().uuidString)", isDirectory: true)
        let session = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "pid": ProcessInfo.processInfo.processIdentifier,
            "started": ISO8601DateFormatter().string(
                from: Date().addingTimeInterval(-startedSecondsAgo)),
            "files": ["mic": "mic.caf", "system": "system.caf"],
            "trigger": "manual",
        ]).write(to: session.appendingPathComponent(".recording.json"))
        return root
    }

    @Test("Doctor says nothing about a recording when there is none")
    func quietWhenNothingIsRecording() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-doctor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        if case .warn(let message) = DoctorReport.checkLiveRecording(root).status {
            Issue.record("An idle machine carries a warning nobody can act on: \(message)")
        }
    }

    @Test("Doctor names the recording in progress and how long it has run")
    func liveRecordingIsReported() throws {
        let root = try rootWithLiveRecording(named: "2026.08.20-1431 Standup",
                                             startedSecondsAgo: 252)
        defer { try? FileManager.default.removeItem(at: root) }

        let check = DoctorReport.checkLiveRecording(root)

        guard case .warn(let message) = check.status else {
            Issue.record("A live recording must be a warning, not silence.")
            return
        }
        // The folder, so it can be found, and the elapsed time, because
        // "recording" and "recording for forty minutes" are different news.
        #expect(message.contains("2026.08.20-1431 Standup"))
        #expect(message.contains("4:12"))
        #expect(check.remediation != nil)
    }

    @Test("A recording in progress never stops amanu from starting")
    func liveRecordingIsNeverAFailure() throws {
        let root = try rootWithLiveRecording(named: "2026.08.20-1431", startedSecondsAgo: 60)
        defer { try? FileManager.default.removeItem(at: root) }

        // allOK drives `throw ExitCode(1)` in `amanu doctor` and, at startup,
        // the refusal to launch. A second copy started during a meeting must
        // report the meeting and then carry on.
        #expect(DoctorReport.allOK([DoctorReport.checkLiveRecording(root)]))
    }

    @Test("A detected tool's status is visible inside its choice card")
    @MainActor
    func choiceCardShowsStatus() {
        let card = ChoiceCard(id: "tool", title: "Tool", detail: "A backend")
        card.report("answers · 1.0", good: true)

        let labels = card.allDescendants
            .filter { !$0.isHidden }
            .compactMap { ($0 as? NSTextField)?.stringValue }
        #expect(labels.contains("answers · 1.0"))
    }

    /// Catches the border looking clickable while only the small radio title
    /// actually responds.
    @Test("Clicking the body of a choice card selects it")
    @MainActor
    func choiceCardBodySelects() throws {
        let card = ChoiceCard(id: "tool", title: "Tool", detail: "A backend")
        var selected: String?
        card.onSelect = { selected = $0 }
        let event = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 150, y: 50),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1))

        card.mouseDown(with: event)

        #expect(selected == "tool")
    }

    /// Static labels must behave as part of the card, while controls placed
    /// inside it keep receiving their own clicks.
    /// The regression this catches made every card except the leftmost one
    /// inert: `hitTest` is asked in the superview's coordinates, and a test
    /// against `bounds` answers "not mine" for anything not at the origin.
    @Test("A card away from the origin of its row still takes the click")
    @MainActor
    func choiceCardAwayFromOriginIsHit() throws {
        let first = ChoiceCard(id: "first", title: "First", detail: "A backend")
        let second = ChoiceCard(id: "second", title: "Second", detail: "Another")
        let row = NSStackView(views: [first, second])
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.spacing = 12
        row.frame = NSRect(x: 0, y: 0, width: 400, height: 120)
        row.layoutSubtreeIfNeeded()

        #expect(second.frame.minX > 0, "the second card should not be at the origin")
        let insideSecond = NSPoint(x: second.frame.midX, y: second.frame.midY)
        #expect(row.hitTest(insideSecond) != nil)
        #expect(second.hitTest(insideSecond) != nil)
        // And the first card must not claim a point that belongs to its neighbour.
        #expect(first.hitTest(insideSecond) == nil)
    }

    @Test("Choice-card labels route clicks to the whole card")
    @MainActor
    func choiceCardLabelsArePartOfHitArea() throws {
        let accessory = NSButton(title: "Install", target: nil, action: nil)
        let card = ChoiceCard(
            id: "tool", title: "Tool", detail: "A backend", accessories: [accessory])
        card.frame = NSRect(x: 0, y: 0, width: 220, height: 120)
        card.layoutSubtreeIfNeeded()

        let detail = try #require(card.allDescendants.compactMap { $0 as? NSTextField }
            .first { $0.stringValue == "A backend" })
        let pointOnDetail = card.convert(
            NSPoint(x: detail.bounds.midX, y: detail.bounds.midY), from: detail)
        let pointOnAccessory = card.convert(
            NSPoint(x: accessory.bounds.midX, y: accessory.bounds.midY), from: accessory)

        #expect(card.hitTest(pointOnDetail) === card)
        #expect(card.hitTest(pointOnAccessory) === accessory)
    }

    /// It was the one checkbox in a window of switches, and a checkbox's
    /// title is part of the checkbox. A switch with a dead label beside it
    /// would be a smaller target than the thing it replaced, so the label
    /// still has to work.
    @Test("Keep Audio is a switch, and its label still toggles it and writes")
    @MainActor
    func keepAudioLabelTogglesItsSwitch() throws {
        try withFreshHome { home in
            let form = SetupForm()
            defer { form.stop() }
            let toggle = try Self.control(NSSwitch.self, "files.keep-audio", in: form.view)
            let label = try #require(form.view.allDescendants
                .compactMap { $0 as? NSTextField }
                .first { $0.stringValue == "Keep the audio after transcribing" })
            let words = try #require(label.superview)
            let recognizer = try #require(words.gestureRecognizers.first)
            #expect(recognizer.target === toggle)
            #expect(toggle.state == .off)

            toggle.toggleFromItsLabel()

            #expect(toggle.state == .on)
            #expect(Config.keepAudio(), "the label moved the switch and nothing was written")
            #expect(home.configText?.contains("\"keep_audio\" : true") == true)
        }
    }

    /// A row that still had a button came out taller than its neighbours, and
    /// since everything in a row is aligned to the top the extra height
    /// landed under the text — which is how the Calendar row came to look
    /// further from System audio than the rest of the list.
    @Test("Rows carrying one line are the same height, button or no button")
    @MainActor
    func accessRowsAreOneHeight() throws {
        let rows = [
            AccessRow(title: "Microphone", detail: "Your side of the call.", action: "Allow"),
            AccessRow(title: "System audio", detail: "", action: "Allow and test"),
            AccessRow(title: "Calendar", detail: "Names the folder.", action: "Allow"),
        ]
        let box = SetupLayout.box(rows)
        // Granted, as they are on a Mac that has been through setup: the
        // first and last lose their button, the middle one keeps "Test
        // again" because macOS will not report that grant.
        rows[0].update(.granted)
        rows[1].update(.granted, note: "heard the tone", action: "Test again")
        rows[2].update(.granted)
        box.frame = NSRect(x: 0, y: 0, width: 690, height: 300)
        box.layoutSubtreeIfNeeded()

        #expect(rows[0].frame.height >= SetupLayout.rowHeight)
        #expect(rows[1].frame.height == rows[0].frame.height)
        #expect(rows[2].frame.height == rows[0].frame.height)
    }

    /// AppKit leaves the far inset out of a stack's fitting height when the
    /// stack is aligned to one edge, so a row aligned to the top came out
    /// `insets.top + content` tall and nothing else: the last line of a
    /// wrapping detail sat flush with the bottom of the row, and the tails of
    /// its p's and q's touched the hairline under it — or, in the last row of
    /// a box, the border.
    @Test("A row whose detail wraps keeps the inset under its last line")
    @MainActor
    func wrappingRowKeepsItsBottomInset() throws {
        let words = SetupLayout.detail(
            "Nvidia parakeet, 460 MB download and disk usage. Nothing leaves the "
                + "machine, and it works with no network at all.", lines: 2, width: 520)
        let row = SetupLayout.row(
            leading: NSSwitch(),
            title: SetupLayout.title("On this Mac"),
            detail: words,
            trailing: [SetupLayout.status("downloaded")])
        let box = SetupLayout.box([row])
        box.frame = NSRect(x: 0, y: 0, width: 690, height: 200)
        box.layoutSubtreeIfNeeded()

        let content = try #require(words.superview)
        let placed = row.convert(content.bounds, from: content)
        #expect(placed.height > SetupLayout.rowHeight,
                "the detail has to have wrapped, or this measures nothing")
        #expect(placed.minY == SetupLayout.rowInsets.bottom)
        #expect(row.frame.height - placed.maxY == SetupLayout.rowInsets.top)
    }

    /// The same, for the hand-built row in the Access list: **Start at login**
    /// is the one that still explains itself on a Mac that has been through
    /// none of this.
    @Test("An Access row that is still explaining itself keeps its bottom inset")
    @MainActor
    func wrappingAccessRowKeepsItsBottomInset() throws {
        let row = AccessRow(
            title: "Start at login",
            detail: "So a meeting is never missed because nobody opened amanu, and "
                + "this sentence is long enough to need a second line.",
            action: "Install")
        let box = SetupLayout.box([row])
        row.update(.notAsked)
        box.frame = NSRect(x: 0, y: 0, width: 690, height: 200)
        box.layoutSubtreeIfNeeded()

        let stack = try #require(row.subviews.first)
        let text = try #require(stack.subviews.compactMap { $0 as? NSStackView }.first)
        let placed = row.convert(text.bounds, from: text)
        #expect(placed.height > SetupLayout.rowHeight,
                "the detail has to have wrapped, or this measures nothing")
        #expect(placed.minY == SetupLayout.rowInsets.bottom)
        #expect(row.frame.height - placed.maxY == SetupLayout.rowInsets.top)
    }

    /// Ollama is the one row in the window that `ChoiceCard` builds itself,
    /// and it had the same complaint as the wrapping rows in a milder form: a
    /// stack whose height nobody stated came out two points short of its own
    /// insets, and `.centerY` split the shortfall between top and bottom. It
    /// gets the same answer as every other row rather than a second one.
    @Test("The compact card is a row, and keeps a row's insets")
    @MainActor
    func compactCardKeepsRowInsets() throws {
        let card = ChoiceCard(
            id: "ollama", title: "Ollama", detail: "No account, no network.",
            accessories: [], compact: true)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 690, height: 100))
        host.addSubview(card)
        card.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            card.topAnchor.constraint(equalTo: host.topAnchor),
        ])
        host.layoutSubtreeIfNeeded()

        let stack = try #require(card.subviews.compactMap { $0 as? NSStackView }.first)
        let heading = try #require(stack.arrangedSubviews.first)
        let placed = card.convert(heading.bounds, from: heading)

        #expect(card.frame.height >= SetupLayout.rowHeight)
        #expect(placed.minY >= SetupLayout.rowInsets.bottom)
        #expect(card.frame.height - placed.maxY >= SetupLayout.rowInsets.top)
    }

    @Test("A chosen card reports bad news as a problem, an unchosen one as a note")
    @MainActor
    func chosenCardColoursItsBadNews() throws {
        let card = ChoiceCard(id: "claude-cli", title: "Claude Code", detail: "No key.")
        card.report("not here")
        let label = try #require(card.allDescendants
            .compactMap { $0 as? NSTextField }
            .first { $0.stringValue == "not here" })

        #expect(label.textColor == .secondaryLabelColor)
        card.isSelected = true
        #expect(label.textColor == .systemOrange)
        // Good news is what the caller says it is, rather than what the words
        // happen to start with — a card whose colour was read out of its own
        // text would go grey in the other language.
        card.report("answers · 1.0", good: true)
        #expect(label.textColor == .systemGreen)
    }

    /// The transcription section is two switches, and a switch nobody wired
    /// is the defect this file exists because of — the Summaries one shipped
    /// that way and silently summarised meetings that had been switched off.
    /// A target that is set is not evidence of anything being written, so
    /// the switches are thrown and the writes read back.
    @Test(
        "Both transcription switches write what they say",
        .enabled(if: Platform.supportsLocalModels))
    @MainActor
    func transcriptionSwitchesWrite() throws {
        let store = TranscriptionStore()
        let form = SetupForm()
        defer { form.stop() }
        form.storedTranscription = { store.choice }
        form.write = { store.write($0, $1) }
        form.refresh()

        let cloud = try Self.control(NSSwitch.self, "transcription.cloud", in: form.view)
        let local = try Self.control(NSSwitch.self, "transcription.local", in: form.view)
        #expect(cloud.state == .on && local.state == .on)

        cloud.performClick(nil)
        #expect(store.engine == "parakeet", "the cloud went off and \(store.engine ?? "nothing") was written")
        #expect(store.enabled)

        local.performClick(nil)
        #expect(!store.enabled, "both off is record-only, and that was not written")
    }

    /// Cloud providers are on screen whether or not the cloud is switched on,
    /// and each says what an hour of meeting costs: the price belongs where
    /// the choice is made.
    @Test("Cloud providers are offered with their price and key link")
    @MainActor
    func providerCardsCarryPriceAndLink() throws {
        let setup = SetupWindow()
        defer { withExtendedLifetime(setup) {} }
        let panel = try #require(NSApp.windows.last { $0.title == "amanu setup" })
        let cards = panel.contentView?.allDescendants.compactMap { $0 as? ChoiceCard } ?? []

        let assembly = try #require(cards.first { $0.id == "assemblyai" })
        let openai = try #require(cards.first { $0.id == "openai" })
        let elevenlabs = try #require(cards.first { $0.id == "elevenlabs" })

        for card in [assembly, openai, elevenlabs] {
            let detail = card.allDescendants
                .compactMap { $0 as? NSTextField }
                .map(\.stringValue)
                .joined(separator: " ")
            #expect(detail.contains("an hour"), "\(card.id) doesn't say what it costs")
        }

        let links = [assembly, openai, elevenlabs].compactMap { card in
            card.allDescendants
                .compactMap { $0 as? NSButton }
                .first { $0.title.hasPrefix("Get a key") }?
                .identifier?.rawValue
        }
        #expect(links.contains("https://www.assemblyai.com/dashboard/signup"))
        #expect(links.contains("https://platform.openai.com/api-keys"))
        #expect(links.contains("https://elevenlabs.io/app/developers/api-keys"))
    }

    /// Return in a key field must not reach the window's default button.
    ///
    /// It did, and Done closed the window on the keystroke that submitted the
    /// key — so the check finished into a window nobody could see, and the
    /// person who pasted a key never learned whether it was accepted. Found by
    /// pasting a deliberately wrong key into the built application.
    @Test("Return commits a key field instead of pressing Done")
    @MainActor
    func returnInAKeyFieldIsSwallowed() throws {
        let setup = SetupWindow()
        defer { withExtendedLifetime(setup) {} }
        let panel = try #require(NSApp.windows.last { $0.title == "amanu setup" })
        let keyFields = panel.contentView?.allDescendants
            .compactMap { $0 as? NSSecureTextField } ?? []
        // Both of them: the cloud key and the summary key sit under the same
        // default button and had the same problem.
        #expect(keyFields.count == 2)

        let editor = NSTextView()
        for field in keyFields {
            let delegate = try #require(field.delegate)
            let swallowed = delegate.control?(
                field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
            #expect(swallowed == true, "Return still reaches the default button")

            // Everything else is left alone — Tab still moves on, and Return
            // outside these fields still means Done.
            let tab = delegate.control?(
                field, textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:)))
            #expect(tab != true)
        }
    }

    @Test("The Summaries switch sits to the left of its heading")
    @MainActor
    func summariesSwitchIsFirst() throws {
        let setup = SetupWindow()
        defer { withExtendedLifetime(setup) {} }
        let panel = try #require(NSApp.windows.last { $0.title == "amanu setup" })
        let heading = try #require(panel.contentView?.allDescendants
            .compactMap { $0 as? NSTextField }
            .first { $0.stringValue == "Summaries" })
        let header = try #require(heading.superview as? NSStackView)

        #expect(header.arrangedSubviews.first is NSSwitch)
    }

    /// An NSSwitch slides under the finger whether or not anyone is
    /// listening, so "it moved" is not evidence that it did anything, and
    /// neither is a target. What it wrote is.
    @Test("The Summaries switch writes summary.enabled, and every card goes with it")
    @MainActor
    func summariesSwitchWrites() throws {
        try withFreshHome { _ in
            let form = SetupForm()
            defer { form.stop() }
            let toggle = try Self.control(NSSwitch.self, "summary.enabled", in: form.view)
            let cards = form.view.allDescendants.compactMap { $0 as? ChoiceCard }
                .filter { ["claude-cli", "codex-cli", "api-key", "ollama"].contains($0.id) }
            #expect(toggle.state == .on)

            toggle.performClick(nil)
            #expect(Config.summary().enabled == false)
            #expect(cards.allSatisfy { !$0.isEnabled }, "a card stayed live under a switch that is off")

            toggle.performClick(nil)
            #expect(Config.summary().enabled)
            #expect(Config.raw()["summary"] == nil, "switching back on left a key behind")
        }
    }

    /// Both icons are in the form, and both are switches somebody listens to.
    /// The pair is worth checking together: each is only safe to offer
    /// because the other exists, and a form that grew one of them without the
    /// other would be a form that can strand a running recorder.
    @Test("Setup offers the menu bar and the Dock as two switches, and each writes its own")
    @MainActor
    func iconSwitchesAreOffered() throws {
        try withFreshHome { _ in
            let form = SetupForm()
            defer { form.stop() }
            let menuBar = try Self.control(NSSwitch.self, "icons.menu-bar", in: form.view)
            let dock = try Self.control(NSSwitch.self, "icons.dock", in: form.view)
            #expect(menuBar.accessibilityLabel() == "In the menu bar")
            #expect(dock.accessibilityLabel() == "In the Dock")

            menuBar.performClick(nil)
            #expect(!Config.menuBarIcon())
            #expect(Config.dockIcon(), "the Dock went with the menu bar")

            dock.performClick(nil)
            #expect(!Config.dockIcon())

            menuBar.performClick(nil)
            dock.performClick(nil)
            #expect(Config.menuBarIcon() && Config.dockIcon())
            #expect(Config.raw()["menu_bar_icon"] == nil && Config.raw()["dock_icon"] == nil)
        }
    }

    /// The sentence that is the only way back into a program with no icon.
    /// It has to appear exactly when it is true, and to say the two things
    /// that matter in the order they matter: that recording carries on, and
    /// how the window is reached.
    @Test("Giving up both icons says how to get the window back")
    func bothIconsOffExplainsItself() {
        #expect(SetupForm.noIconsNote(menuBar: true, dock: true).isEmpty)
        #expect(SetupForm.noIconsNote(menuBar: false, dock: true).isEmpty)
        #expect(SetupForm.noIconsNote(menuBar: true, dock: false).isEmpty)

        let note = SetupForm.noIconsNote(menuBar: false, dock: false)
        #expect(note.contains("keeps recording"))
        #expect(note.contains("open Amanu"))
    }

    /// The window used to ask for a two-letter code in a text field, which
    /// nobody could answer from the window and which accepted anything typed
    /// into it. What replaced it has to keep the code out of sight and the
    /// five spoken languages within reach.
    /// The window used to ask for a two-letter code in a text field, which
    /// nobody could answer from the window and which accepted anything typed
    /// into it. What replaced it has to keep the code out of sight and the
    /// five spoken languages within reach — and choosing from it has to write
    /// the code, which a target alone does not prove.
    @Test("One recognition-language block selects Auto or a fixed named language")
    @MainActor
    func languageIsAMenuOfNames() throws {
        try withFreshHome { _ in
            let form = SetupForm()
            defer { form.stop() }
            let popup = try Self.control(NSPopUpButton.self, "transcription.language", in: form.view)
            let mode = try Self.control(NSPopUpButton.self, "transcription.language_mode", in: form.view)

            #expect(mode.selectedItem?.representedObject as? String == "auto")
            #expect(!popup.isEnabled)
            let codes =
                popup.menu?.items.compactMap { $0.representedObject as? String }
                .filter { $0 != "other" } ?? []
            #expect(Array(codes.prefix(5)) == MeetingLanguages.pinned)
            #expect(codes.count == MeetingLanguages.menu.count)

            mode.select(try #require(mode.menu?.items.first { $0.representedObject as? String == "fixed" }))
            mode.sendAction(mode.action, to: mode.target)
            #expect(popup.isEnabled)
            let russian = try #require(popup.menu?.items.first { $0.representedObject as? String == "ru" })
            popup.select(russian)
            popup.sendAction(popup.action, to: popup.target)
            #expect(Config.transcriptionLanguage() == "ru")
            #expect(Config.transcriptionLanguagePolicy() == .fixed("ru"))

            mode.select(try #require(mode.menu?.items.first { $0.representedObject as? String == "auto" }))
            mode.sendAction(mode.action, to: mode.target)
            #expect(Config.transcriptionLanguageMode() == "auto")
            #expect(Config.transcriptionLanguage() == "ru", "Auto may remember the last fixed language")
            #expect(Config.transcriptionLanguagePolicy() == .automatic)
            #expect(!popup.isEnabled)
        }
    }

    @Test("Opening old language settings is read-only until a mode is explicitly chosen")
    @MainActor
    func legacyLanguageRequiresAnExplicitDecision() throws {
        try withFreshHome { _ in
            Config.update(path: ["transcription", "language"], value: "ru")
            let before = try Data(contentsOf: Config.path)
            let form = SetupForm()
            defer { form.stop() }
            let mode = try Self.control(NSPopUpButton.self, "transcription.language_mode", in: form.view)
            #expect(mode.selectedItem?.representedObject as? String == "legacy")
            #expect(try Data(contentsOf: Config.path) == before)
            mode.select(try #require(mode.menu?.items.first { $0.representedObject as? String == "auto" }))
            mode.sendAction(mode.action, to: mode.target)
            #expect(Config.transcriptionLanguagePolicy() == .automatic)
            #expect(Config.transcriptionLanguageMode() == "auto")
        }
    }

    @Test("A retired Whisper pin is not labelled Auto when automatic engine selection may use it")
    @MainActor
    func oldWhisperPinRemainsVisibleUntilMigration() throws {
        try withFreshHome { _ in
            Config.update(path: ["transcription", "whisper", "language"], value: "ru")
            let before = try Data(contentsOf: Config.path)
            let form = SetupForm()
            defer { form.stop() }
            let mode = try Self.control(NSPopUpButton.self, "transcription.language_mode", in: form.view)
            let note = try Self.control(NSTextField.self, "transcription.language.note", in: form.view)
            #expect(mode.selectedItem?.representedObject as? String == "legacy")
            #expect(note.stringValue.contains("Whisper"))
            #expect(try Data(contentsOf: Config.path) == before)
            mode.select(try #require(mode.menu?.items.first { $0.representedObject as? String == "auto" }))
            mode.sendAction(mode.action, to: mode.target)
            #expect(WhisperEngine().language == nil)
        }
    }

    @Test("A language outside the named menu is editable in the same block")
    @MainActor
    func customRecognitionLanguageIsReachable() throws {
        try withFreshHome { _ in
            let form = SetupForm()
            defer { form.stop() }
            let mode = try Self.control(NSPopUpButton.self, "transcription.language_mode", in: form.view)
            mode.select(try #require(mode.menu?.items.first { $0.representedObject as? String == "fixed" }))
            mode.sendAction(mode.action, to: mode.target)
            let language = try Self.control(NSPopUpButton.self, "transcription.language", in: form.view)
            language.select(try #require(language.menu?.items.first { $0.representedObject as? String == "other" }))
            language.sendAction(language.action, to: language.target)
            let custom = try Self.control(NSTextField.self, "transcription.language.custom", in: form.view)
            #expect(!custom.isHidden)
            custom.stringValue = "ja"
            form.controlTextDidEndEditing(Notification(name: NSText.didEndEditingNotification, object: custom))
            #expect(Config.transcriptionLanguagePolicy() == .fixed("ja"))
            #expect(Config.transcriptionLanguage() == "ja")
        }
    }

    @Test("An unsupported fixed language mode is explained instead of silently becoming auto")
    @MainActor
    func unsupportedLanguageModeIsVisible() throws {
        try withFreshHome { _ in
            Config.update(path: ["transcription", "engine"], value: "parakeet")
            Config.update(path: ["transcription", "model"], value: "v3")
            Config.setTranscriptionLanguage(mode: "fixed", language: "ru")
            let form = SetupForm()
            defer { form.stop() }
            let note = try Self.control(NSTextField.self, "transcription.language.note", in: form.view)
            #expect(note.stringValue.contains("Parakeet"))
            #expect(note.textColor == .systemOrange)
            #expect(Config.transcriptionLanguagePolicy() == .fixed("ru"))
        }
    }

    @Test("Ollama is a full summary card with the official install link")
    @MainActor
    func ollamaIsInstallableChoiceCard() throws {
        let setup = SetupWindow()
        defer { withExtendedLifetime(setup) {} }
        let panel = try #require(NSApp.windows.last { $0.title == "amanu setup" })
        let ollama = try #require(panel.contentView?.allDescendants
            .compactMap { $0 as? ChoiceCard }
            .first { $0.id == "ollama" })
        // The visible label carries a link arrow; the destination is what
        // this test is actually about.
        let install = try #require(ollama.allDescendants
            .compactMap { $0 as? NSButton }
            .first { $0.title.hasPrefix("Install Ollama") })

        #expect(install.identifier?.rawValue == "https://ollama.com/download/mac")
        let copy = ollama.allDescendants.compactMap { ($0 as? NSTextField)?.stringValue }
        #expect(copy.contains { $0.contains("remote URL") })
    }

    @Test("OpenAI-compatible and Ollama endpoints are editable where they are chosen")
    @MainActor
    func summaryEndpointsAreVisibleInSetup() throws {
        let setup = SetupWindow()
        defer { withExtendedLifetime(setup) {} }
        let panel = try #require(NSApp.windows.last { $0.title == "amanu setup" })
        let fields = panel.contentView?.allDescendants
            .compactMap { $0 as? NSTextField }
        let byID = Dictionary(uniqueKeysWithValues: (fields ?? []).compactMap { field in
            field.identifier.map { ($0.rawValue, field) }
        })

        #expect(byID["summary.openai_base_url"]?.stringValue
            == "https://api.openai.com/v1")
        #expect(byID["summary.openai_model"]?.stringValue == "gpt-5")
        #expect(byID["summary.ollama_base_url"]?.stringValue
            == "http://127.0.0.1:11434")
        #expect(byID["summary.ollama_model"]?.stringValue == "qwen3:8b")

        panel.contentView?.layoutSubtreeIfNeeded()
        let ollama = try #require(panel.contentView?.allDescendants
            .compactMap { $0 as? ChoiceCard }
            .first { $0.id == "ollama" })
        for id in ["summary.ollama_base_url", "summary.ollama_model"] {
            let field = try #require(byID[id])
            let frame = field.convert(field.bounds, to: ollama)
            #expect(frame.maxX <= ollama.bounds.maxX + 1, "\(id) spills outside the Ollama card")
        }
    }

    @Test("CLI model and effort controls save independently and can restore the defaults", .freshHome)
    @MainActor
    func cliModelFieldsSaveIndependently() throws {
        try Home.current.writeConfig(["summary": ["model": "claude-sonnet-5"]])
        let form = SetupForm()
        defer { form.stop() }
        form.refresh()
        let claude = try Self.control(NSTextField.self, "summary.claude_cli_model", in: form.view)
        let codex = try Self.control(NSTextField.self, "summary.codex_cli_model", in: form.view)
        let endEditing = NSControl.textDidEndEditingNotification

        #expect(claude.stringValue == "claude-sonnet-5")
        #expect(codex.stringValue.isEmpty)
        form.controlTextDidEndEditing(Notification(name: endEditing, object: claude))
        #expect(Config.value(.legacySummaryModel, in: Config.raw()) as? String == "claude-sonnet-5")

        codex.stringValue = " codex-model "
        form.controlTextDidEndEditing(Notification(name: endEditing, object: codex))
        #expect(Config.summary().codexCLIModel == "codex-model")
        #expect(Config.summary().openAIModel == "gpt-5")

        claude.stringValue = ""
        form.controlTextDidEndEditing(Notification(name: endEditing, object: claude))
        #expect(Config.summary().claudeCLIModel == nil)
        #expect(Config.summary().model == "claude-sonnet-5")
        #expect(Config.value(.legacySummaryModel, in: Config.raw()) == nil)

        let claudeEffort = try Self.control(NSPopUpButton.self, "summary.claude_cli_effort", in: form.view)
        let codexEffort = try Self.control(NSPopUpButton.self, "summary.codex_cli_effort", in: form.view)
        #expect(claudeEffort.indexOfSelectedItem == 0)
        #expect(codexEffort.indexOfSelectedItem == 0)
        claudeEffort.selectItem(withTitle: "max")
        claudeEffort.sendAction(claudeEffort.action, to: claudeEffort.target)
        codexEffort.selectItem(withTitle: "ultra")
        codexEffort.sendAction(codexEffort.action, to: codexEffort.target)
        #expect(Config.summary().claudeCLIEffort == "max")
        #expect(Config.summary().codexCLIEffort == "ultra")
        #expect(Config.summary().codexCLIModel == "codex-model")

        claudeEffort.selectItem(at: 0)
        claudeEffort.sendAction(claudeEffort.action, to: claudeEffort.target)
        #expect(Config.value(.summaryClaudeCLIEffort, in: Config.raw()) == nil)
        #expect(Config.summary().codexCLIEffort == "ultra")
    }

    @Test("Local engines are separate cards with their download sizes")
    @MainActor
    func localEngineCards() throws {
        let setup = SetupWindow()
        defer { withExtendedLifetime(setup) {} }
        let panel = try #require(NSApp.windows.last { $0.title == "amanu setup" })
        let cards = panel.contentView?.allDescendants.compactMap { $0 as? ChoiceCard } ?? []

        let parakeet = try #require(cards.first { $0.id == "parakeet" })
        let whisper = try #require(cards.first { $0.id == "whisper" })
        let gigaAM = try #require(cards.first { $0.id == "gigaam" })
        let copy = { (card: ChoiceCard) in
            card.allDescendants.compactMap { ($0 as? NSTextField)?.stringValue }
        }

        #expect(copy(parakeet).contains { $0.contains("Fastest") && $0.contains("460 MB") })
        #expect(copy(whisper).contains {
            $0.contains("Best multilingual accuracy") && $0.contains("550 MB")
        })
        #expect(copy(gigaAM).contains {
            $0.contains("Alternative for Russian") && $0.contains("260 MB")
        })
        for id in ["parakeet", "whisper", "gigaam"] {
            let card = try #require(cards.first { $0.id == id })
            #expect(card.allDescendants.compactMap { $0 as? NSButton }.contains {
                $0.identifier?.rawValue == "transcription.download.\(id)"
            })
        }
        #expect(panel.contentView?.allDescendants.compactMap { $0 as? NSPopUpButton }
            .contains { $0.identifier?.rawValue == "transcription.local_engine" } == false)
    }

    @Test("Choosing a local-engine card remembers it without turning the switch on")
    @MainActor
    func localEngineCardChoosesWithoutEnabling() throws {
        let store = TranscriptionStore(engine: "assemblyai")
        let form = SetupForm()
        defer { form.stop() }
        form.storedTranscription = { store.choice }
        form.write = { store.write($0, $1) }
        form.refresh()

        let gigaAM = try #require(form.view.allDescendants
            .compactMap { $0 as? ChoiceCard }
            .first { $0.id == "gigaam" })
        let event = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 120, y: 40),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1))

        gigaAM.mouseDown(with: event)

        #expect(store.localEngine == "gigaam")
        #expect(store.engine == "assemblyai")
    }

    /// The settings window is not allowed a second, poorer copy of the setup
    /// form: two hand-written forms over one set of settings drift the moment
    /// either is edited. This is the cheapest way to notice — the provider
    /// cards only exist in `SetupForm`, so finding one inside the settings
    /// window is evidence that the window shows the form rather than
    /// imitating it.
    @Test("The settings window shows the setup form itself")
    @MainActor
    func settingsReusesTheSetupForm() throws {
        let settings = SettingsWindow()
        defer { withExtendedLifetime(settings) {} }
        let panel = try #require(NSApp.windows.last { $0.title == "amanu settings" })
        let tabs = try #require(panel.contentView?.allDescendants
            .compactMap { $0 as? NSTabView }.first)

        #expect(tabs.tabViewItems.map(\.label) == ["Setup", "Advanced"])
        // Only the selected tab is in the hierarchy, and setup is the one a
        // person opening settings should land on.
        let cards = panel.contentView?.allDescendants.compactMap { $0 as? ChoiceCard } ?? []
        #expect(cards.contains { $0.id == "assemblyai" })
        #expect(cards.contains { $0.id == "claude-cli" })
    }

    @Test("Usage statistics is the last setup choice and starts on")
    @MainActor
    func analyticsIsLastAndOnByDefault() throws {
        let form = SetupForm()
        defer { form.stop() }
        let last = try #require(form.view.arrangedSubviews.last)
        let title = last.allDescendants.compactMap { $0 as? NSTextField }
            .first { $0.stringValue == "Send usage statistics" }
        #expect(title != nil)
        #expect(last.allDescendants.contains { $0 is NSSwitch })
        let setting = try #require(SettingsSchema.sections.flatMap(\.entries)
            .first { $0.path == ["analytics"] })
        #expect(setting.defaultValue as? Bool == true)
    }

    /// Setup is a window and also the first tab of Settings, and nothing
    /// stops both being open: the menu opens either, `amanu setup` rings the
    /// doorbell for the window, and the first run opens it by itself.
    ///
    /// Whichever one is used, the other has to agree. It did not: the file
    /// was written correctly and the window nobody had touched kept the old
    /// answer until it was closed and reopened — which reads as the change
    /// not having been saved, and is the reason to look at the file to find
    /// out what a program thinks.
    ///
    /// This is the listening half; the writing half is the test after it.
    @Test("A config change redraws every open copy of the form")
    @MainActor
    func everyOpenFormRedrawsOnAChange() throws {
        let setup = SetupWindow()
        let settings = SettingsWindow()
        defer { withExtendedLifetime((setup, settings)) {} }

        let panels = [
            try #require(NSApp.windows.last { $0.title == "amanu setup" }),
            try #require(NSApp.windows.last { $0.title == "amanu settings" }),
        ]
        // One switch, in two windows: the settings copy is on its Setup tab,
        // which is the tab a person lands on.
        let switches = try panels.map { panel in
            try Self.control(NSSwitch.self, "files.keep-audio", in: panel.contentView)
        }

        // Both are made to lie, by hand: setting the state fires no action,
        // so nothing is written and the config file is only read here.
        let stored: NSControl.StateValue = Config.keepAudio() ? .on : .off
        for toggle in switches { toggle.state = stored == .on ? .off : .on }

        NotificationCenter.default.post(name: Config.didChange, object: nil)

        for (panel, toggle) in zip(panels, switches) {
            #expect(toggle.state == stored, "\(panel.title) kept the stale answer")
        }
    }

    /// The half that could not be tested while the suite wrote to the config
    /// file of whoever ran it: a click in one window writes the file, the
    /// write announces itself, and the other window follows.
    @Test("A switch thrown in one window is written, and the other window follows")
    @MainActor
    func aClickIsWrittenAndFollowed() throws {
        try withFreshHome { home in
            let setup = SetupWindow()
            let settings = SettingsWindow()
            defer { withExtendedLifetime((setup, settings)) {} }

            let panels = [
                try #require(NSApp.windows.last { $0.title == "amanu setup" }),
                try #require(NSApp.windows.last { $0.title == "amanu settings" }),
            ]
            let switches = try panels.map { panel in
                try Self.control(NSSwitch.self, "files.keep-audio", in: panel.contentView)
            }
            #expect(switches.allSatisfy { $0.state == .off })

            switches[0].performClick(nil)

            #expect(home.configText?.contains("\"keep_audio\" : true") == true)
            #expect(switches[1].state == .on, "the settings window kept the old answer")
        }
    }

    /// The rule these windows now live by: drawing is not deciding.
    ///
    /// It is not tidiness. Every write announces itself so that each open copy
    /// of the form redraws, so a write from inside a redraw is a loop, not a
    /// wasted syscall — and short of that, the file's timestamp is the only
    /// evidence anybody has that a setting was changed. It was moving on its
    /// own: switching to the Setup tab rewrote the file byte for byte.
    ///
    /// Redrawing is what a config change causes, so posting the change is how
    /// a redraw is asked for here. The count is of the posts this test made
    /// itself; anything above that came from a redraw that wrote.
    @Test("Redrawing every open form leaves the config file alone")
    @MainActor
    func redrawingWritesNothing() throws {
        let setup = SetupWindow()
        let settings = SettingsWindow()
        defer { withExtendedLifetime((setup, settings)) {} }

        let path = Config.path
        let before = try? Data(contentsOf: path)
        let stamped = { (try? FileManager.default.attributesOfItem(atPath: path.path))?
            .first { $0.key == .modificationDate }?.value as? Date }
        let stamp = stamped()

        let posts = PostCount()
        let observer = NotificationCenter.default.addObserver(
            forName: Config.didChange, object: nil, queue: nil
        ) { _ in posts.value += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        for _ in 0..<5 {
            NotificationCenter.default.post(name: Config.didChange, object: nil)
        }

        #expect(posts.value == 5, "a redraw wrote the config, and the write announced itself")
        #expect((try? Data(contentsOf: path)) == before, "a redraw changed the config file")
        #expect(stamped() == stamp, "a redraw rewrote the config file with the same bytes")
    }

    /// The click that shipped broken for four releases: turning the local
    /// engine on downloaded the model and chose nothing.
    ///
    /// The download was started first, so that the footer could say what was
    /// happening from the first second, and starting it redraws the form —
    /// from a config that still said cloud, which put the switch back off.
    /// The write that followed read the switch it had just been handed back
    /// and saved cloud-only: 460 megabytes fetched to serve a setting that
    /// had been re-chosen against.
    ///
    /// It is the case with no model on the disk and no download already
    /// running, because both of the other cases return before the redraw —
    /// which is why the second click appeared to work and why nobody with
    /// the model already downloaded could reproduce it.
    @Test(
        "Turning the local engine on chooses it, and then downloads it",
        .enabled(if: Platform.supportsLocalModels))
    @MainActor
    func localSwitchChoosesBeforeItDownloads() throws {
        let store = TranscriptionStore(engine: "assemblyai")
        let form = SetupForm()
        defer { form.stop() }
        form.storedTranscription = { store.choice }
        form.write = { store.write($0, $1) }
        form.parakeetIsHere = { false }
        form.fetchParakeet = {}
        form.refresh()

        let local = try Self.control(NSSwitch.self, "transcription.local", in: form.view)
        #expect(local.state == .off, "the form did not start from the cloud-only config")

        local.performClick(nil)

        #expect(local.state == .on, "the switch was put back by the redraw its own click caused")
        #expect(store.engine == nil, "the click wrote \(store.engine ?? "nothing")")
        #expect(store.enabled)
        #expect(form.isDownloading, "the model was chosen but never fetched")
    }

    /// And the second attempt is no longer the one that works. That it did
    /// was the symptom people described — click, nothing, click again, fine —
    /// and the reason was only that a download already in flight returns
    /// before the redraw that undid the first click.
    @Test(
        "A click made while the download is running writes what the first one did",
        .enabled(if: Platform.supportsLocalModels))
    @MainActor
    func clickingAgainDuringTheDownloadWritesTheSame() throws {
        let store = TranscriptionStore(engine: "assemblyai")
        let form = SetupForm()
        defer { form.stop() }
        form.storedTranscription = { store.choice }
        form.write = { store.write($0, $1) }
        form.parakeetIsHere = { false }
        form.fetchParakeet = {}
        form.refresh()

        let local = try Self.control(NSSwitch.self, "transcription.local", in: form.view)
        local.performClick(nil)
        let first = store.log
        #expect(form.isDownloading)

        local.performClick(nil)
        #expect(local.state == .off)
        store.log = []
        local.performClick(nil)

        #expect(local.state == .on)
        #expect(form.isDownloading, "the download stopped when the switch went off and on")
        #expect(store.log == first, "the same click wrote something different the second time")
    }

    /// The worse half of the same bug, which nobody reported because the
    /// window said nothing was wrong: with transcription switched off
    /// altogether, the redraw handed back two switches that were both off,
    /// and "neither engine" is written as `enabled: false`. Turning the local
    /// engine on left transcription off, and the footer went on saying
    /// everything amanu needs is granted.
    @Test(
        "Turning the local engine on from record-only turns transcription back on",
        .enabled(if: Platform.supportsLocalModels))
    @MainActor
    func localSwitchLeavesRecordOnly() throws {
        let store = TranscriptionStore(enabled: false)
        let form = SetupForm()
        defer { form.stop() }
        form.storedTranscription = { store.choice }
        form.write = { store.write($0, $1) }
        form.parakeetIsHere = { false }
        form.fetchParakeet = {}
        form.refresh()

        let local = try Self.control(NSSwitch.self, "transcription.local", in: form.view)
        #expect(local.state == .off)

        local.performClick(nil)

        #expect(local.state == .on)
        #expect(store.enabled, "the click rewrote the record-only setting it was leaving")
        #expect(store.engine == "parakeet")
    }

    /// A control by the name the form gives it, rather than by walking up
    /// from its label through however many stacks the layout has today.
    @MainActor
    private static func control<Control: NSView>(
        _ type: Control.Type, _ id: String, in view: NSView?
    ) throws -> Control {
        try #require(
            view?.allDescendants.first { $0.identifier?.rawValue == id } as? Control,
            "no \(type) named \(id)")
    }

    /// The bug itself, in the shape it actually happened in.
    ///
    /// Editing ends when a field loses focus, and a field loses focus for
    /// reasons that are nobody's decision — the tab changed, another window
    /// came forward, the window closed. Every one of those committed the row,
    /// which wrote the file back exactly as it already was: `diff` said the
    /// bytes were identical and the timestamp said somebody had just changed
    /// a setting.
    @Test("Leaving an untouched Advanced field writes nothing")
    @MainActor
    func endingEditingOnAnUntouchedRowWritesNothing() throws {
        let settings = SettingsWindow()
        defer { withExtendedLifetime(settings) {} }
        let panel = try #require(NSApp.windows.last { $0.title == "amanu settings" })

        // The Advanced tab is built with the window but only installed in the
        // hierarchy while it is the one on screen, so it is reached through
        // the tab item rather than from the content view.
        let tabs = try #require(panel.contentView?.allDescendants
            .compactMap { $0 as? NSTabView }.first)
        let advanced = try #require(tabs.tabViewItems
            .first { $0.identifier as? String == "Advanced" }?.view)
        let fields = advanced.allDescendants
            .compactMap { $0 as? NSTextField }
            .filter { $0.isEditable }
        #expect(!fields.isEmpty, "no editable rows found under Advanced")

        let path = Config.path
        let before = try? Data(contentsOf: path)
        let stamped = { (try? FileManager.default.attributesOfItem(atPath: path.path))?
            .first { $0.key == .modificationDate }?.value as? Date }
        let stamp = stamped()

        for field in fields {
            settings.controlTextDidEndEditing(
                Notification(name: NSControl.textDidEndEditingNotification, object: field))
        }

        #expect((try? Data(contentsOf: path)) == before, "leaving a field changed the config")
        #expect(stamped() == stamp, "leaving a field rewrote the config with the same bytes")
    }

    /// The wizard answers "what is left?" in one line above its buttons. The
    /// settings tab shows the same form and used to answer it only by being
    /// read row by row — so the line moved to where the form is, both times.
    @Test("The Setup tab says what is outstanding, in the wizard's own words")
    @MainActor
    func setupTabCarriesTheOutstandingLine() throws {
        let settings = SettingsWindow()
        defer { withExtendedLifetime(settings) {} }

        #expect(settings.outstandingLine == SetupForm().outstandingSentence)
        #expect(!settings.outstandingLine.isEmpty)
    }

    /// And it has to follow. A grant given in this very window, a switch
    /// thrown in the other one, a model that finished downloading — the form
    /// redraws for all of them, and a line that does not redraw with it is
    /// the same defect one level up.
    @Test("The outstanding line is redrawn whenever the form is")
    @MainActor
    func outstandingLineFollowsTheForm() throws {
        let settings = SettingsWindow()
        defer { withExtendedLifetime(settings) {} }
        let panel = try #require(NSApp.windows.last { $0.title == "amanu settings" })

        let truth = settings.outstandingLine
        let label = try #require(panel.contentView?.allDescendants
            .compactMap { $0 as? NSTextField }
            .first { $0.stringValue == truth })
        label.stringValue = "something that is not true"

        NotificationCenter.default.post(name: Config.didChange, object: nil)

        #expect(settings.outstandingLine == truth)
    }

    /// Both halves of the sentence matter. Somebody opens that tab to be
    /// reassured at least as often as to repair something, and a line that
    /// only appears when something is wrong leaves them counting green ticks.
    @Test("The sentence says the good news as well as the bad")
    func outstandingSentenceShapes() {
        #expect(SetupForm.sentence(for: []) == "Everything amanu needs is granted.")
        #expect(SetupForm.sentence(for: [.microphone]) == "One thing left: microphone")
        #expect(SetupForm.sentence(for: [.microphone, .systemAudio])
            == "Left: microphone, system audio")
    }

    @Test("The Claude card keeps the automatic fallback chain")
    func summaryChoiceMapping() {
        #expect(SetupSelection.summaryBackend(
            choice: "claude-cli", keyBackend: "anthropic-api") == nil)
        #expect(SetupSelection.summaryBackend(
            choice: "codex-cli", keyBackend: "anthropic-api") == "codex-cli")
        #expect(SetupSelection.summaryBackend(
            choice: "api-key", keyBackend: "openai-api") == "openai-api")
        #expect(SetupSelection.summaryChoice(backend: "auto") == "claude-cli")
    }

    @Test("Summary key probes use each provider's authenticated models endpoint")
    func summaryKeyProbeRequests() {
        let anthropic = SummaryKeyProbe.request(provider: .anthropic, key: "anthropic-secret")
        #expect(anthropic.url?.absoluteString == "https://api.anthropic.com/v1/models?limit=1")
        #expect(anthropic.httpMethod == "GET")
        #expect(anthropic.value(forHTTPHeaderField: "x-api-key") == "anthropic-secret")
        #expect(anthropic.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")

        let openAI = SummaryKeyProbe.request(provider: .openAI, key: "openai-secret")
        #expect(openAI.url?.absoluteString == "https://api.openai.com/v1/models")
        #expect(openAI.httpMethod == "GET")
        #expect(openAI.value(forHTTPHeaderField: "authorization") == "Bearer openai-secret")

        let compatible = SummaryKeyProbe.request(
            provider: .openAI,
            key: "compatible-secret",
            openAIBaseURL: "https://llm.example/v1/")
        #expect(compatible.url?.absoluteString == "https://llm.example/v1/models")
        #expect(compatible.value(forHTTPHeaderField: "authorization")
            == "Bearer compatible-secret")
    }

    @Test("OpenAI-compatible endpoints require TLS away from this Mac")
    func compatibleEndpointTransport() {
        #expect(OpenAICompatible.endpoint(
            baseURL: "http://localhost:8080/v1", path: "models")?.absoluteString
            == "http://localhost:8080/v1/models")
        #expect(OpenAICompatible.endpoint(
            baseURL: "http://127.0.0.1:8080/v1", path: "models") != nil)
        #expect(OpenAICompatible.endpoint(
            baseURL: "http://llm.example/v1", path: "models") == nil)
        #expect(OpenAICompatible.endpoint(
            baseURL: "https://llm.example/v1", path: "models") != nil)
    }

    @Test("Ollama is ready only when the selected model exists")
    func selectedOllamaModel() {
        let models = [
            OllamaClient.Model(
                name: "qwen3.5:4b", bytes: 3_400_000_000,
                remoteModel: nil, remoteHost: nil),
            OllamaClient.Model(
                name: "gpt-oss:cloud", bytes: 0,
                remoteModel: "gpt-oss", remoteHost: "https://ollama.com"),
        ]
        #expect(SetupSelection.ollamaModel(named: "qwen3.5:4b", in: models)?.isRemote == false)
        #expect(SetupSelection.ollamaModel(named: "gpt-oss:cloud", in: models)?.isRemote == true)
        #expect(SetupSelection.ollamaModel(named: "missing:latest", in: models) == nil)
    }

    @Test("Ordinary links start visible; availability detection may hide install links")
    @MainActor
    func choiceCardLinkVisibility() {
        let link = NSButton(title: "Get a key", target: nil, action: nil)
        link.bezelStyle = .inline
        let card = ChoiceCard(
            id: "key", title: "My key", detail: "API", accessories: [link])

        #expect(!link.isHidden)
        card.showLink(false)
        #expect(link.isHidden)
        card.showLink(true)
        #expect(!link.isHidden)
    }

    @Test("Change key is separate from the signup link")
    @MainActor
    func choiceCardChangeKeyIsIndependentOfTheLink() {
        let link = NSButton(title: "Get a key", target: nil, action: nil)
        link.bezelStyle = .inline
        let change = NSButton(title: "Change key", target: nil, action: nil)
        change.bezelStyle = .inline
        change.identifier = NSUserInterfaceItemIdentifier("change-key.openai")
        let card = ChoiceCard(
            id: "openai", title: "OpenAI", detail: "API",
            accessories: [link, change])

        #expect(!link.isHidden)
        #expect(change.isHidden)
        card.showChangeKey(true)
        card.showLink(false)
        #expect(link.isHidden)
        #expect(!change.isHidden)
        card.showChangeKey(false)
        #expect(change.isHidden)
        #expect(link.isHidden)
    }

    @Test("A card's border is re-read when the Mac changes appearance")
    @MainActor
    func cardBorderFollowsAppearance() throws {
        // The bug this is about: a CGColor is a number, so a border read from
        // `separatorColor` under one appearance stays that number under the
        // other, where it is invisible. The window lost every border and
        // hairline the first time someone switched their Mac while it was
        // open.
        let card = ChoiceCard(id: "one", title: "One", detail: "The first")

        card.appearance = NSAppearance(named: .darkAqua)
        #expect(card.layer?.borderColor == separator(0.6, in: .darkAqua))
        card.appearance = NSAppearance(named: .aqua)
        #expect(card.layer?.borderColor == separator(0.6, in: .aqua))

        // The chosen card is the accent colour instead, and follows too.
        card.isSelected = true
        #expect(card.layer?.borderColor != separator(0.6, in: .aqua))
        card.appearance = NSAppearance(named: .darkAqua)
        card.isSelected = false
        #expect(card.layer?.borderColor == separator(0.6, in: .darkAqua))
    }

    @Test("A box and its hairlines are re-read when the Mac changes appearance")
    @MainActor
    func boxBorderFollowsAppearance() throws {
        let box = SetupLayout.box([SetupLayout.title("First"), SetupLayout.title("Second")])
        let hairline = try #require(box.subviews.compactMap { $0 as? Hairline }.first)

        box.appearance = NSAppearance(named: .darkAqua)
        #expect(box.layer?.borderColor == separator(in: .darkAqua))
        #expect(hairline.layer?.backgroundColor == separator(in: .darkAqua))

        box.appearance = NSAppearance(named: .aqua)
        #expect(box.layer?.borderColor == separator(in: .aqua))
        #expect(hairline.layer?.backgroundColor == separator(in: .aqua))
    }

    /// What `separatorColor` comes to under a named appearance — the value a
    /// correctly tinted layer should be holding.
    @MainActor
    private func separator(_ alpha: CGFloat? = nil, in name: NSAppearance.Name) -> CGColor? {
        var resolved: CGColor?
        NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
            let colour = NSColor.separatorColor
            resolved = (alpha.map(colour.withAlphaComponent) ?? colour).cgColor
        }
        return resolved
    }
}

/// The transcription section's three settings, in memory.
///
/// `Config.update` used to write the config file of whoever was running the
/// suite, so the form's writes went untested — and the ordering bug that made
/// a click on the local switch save the arrangement it was leaving lived in
/// exactly that gap. It has to be a store rather than a list of writes because
/// the section is a loop: a click writes the choice and then redraws the
/// switches from what it wrote, and a fake that only remembered the writing
/// would have the form redrawing from a config file the test does not own.
@MainActor
private final class TranscriptionStore {
    /// nil is the setting absent from the file, which reads as `auto`.
    var engine: String?
    var cloud = "assemblyai"
    var localEngine = "parakeet"
    var enabled = true
    /// Every write, in order, for comparing one click against another.
    var log: [String] = []

    init(engine: String? = nil, enabled: Bool = true) {
        self.engine = engine
        self.enabled = enabled
    }

    var choice: TranscriptionChoice {
        TranscriptionChoice.read(
            engine: engine ?? "auto",
            cloudProvider: cloud,
            enabled: enabled,
            localModels: Platform.supportsLocalModels,
            localEngine: localEngine)
    }

    /// nil removes the setting, exactly as it does in the file.
    func write(_ path: [String], _ value: Any?) {
        log.append(path.joined(separator: ".") + " = " + (value.map { "\($0)" } ?? "nil"))
        switch path {
        case ["transcription", "enabled"]: enabled = value as? Bool ?? true
        case ["transcription", "engine"]: engine = value as? String
        case ["transcription", "cloud"]: cloud = value as? String ?? "assemblyai"
        case ["transcription", "local_engine"]:
            localEngine = value as? String ?? "parakeet"
        default: Issue.record("the form wrote \(path.joined(separator: ".")), which is not ours")
        }
    }
}

/// A counter the notification centre can reach from inside its closure. Posts
/// are delivered synchronously on the thread that made them, so there is no
/// race here to protect against — the box is for the compiler.
private final class PostCount: @unchecked Sendable {
    var value = 0
}

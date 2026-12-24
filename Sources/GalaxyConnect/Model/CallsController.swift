import AppKit
import CoreWLAN
import GalaxyCore

/// Calls on this Mac. Nothing happens without an explicit click: calls are turned on from the Calls page
/// (and then stay on across launches, until turned off), a call is answered only with the Answer button, and this Mac never dials.
/// - On: registers this Mac as a calling device and stays registered. Incoming calls ring here too.
/// - Check: registers for a few seconds, reports what Samsung grants, then cleans up.
/// Turning calls off (or stopping the check) hangs up, unregisters and takes calls off this Mac's device on the
/// line (`CMCEnrollment`), which removes the device unless texts still use it.
@MainActor @Observable
final class CallsController {
    enum Phase: Equatable {
        case idle
        case running
        case succeeded
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    /// The switch, as the user left it. It stays on through errors and while there is no network.
    private(set) var isWanted: Bool
    /// True while calls are on (registered and waiting for calls).
    private(set) var isOn = false
    /// Short progress and result lines. Statuses and counts only: never tokens, numbers or URIs.
    private(set) var lines: [String] = []
    /// Calls the network announces on the phone line (direction and state only).
    private(set) var lineCalls: [LineCall] = []
    /// The call on this Mac: ringing, being answered, or in progress.
    private(set) var call: IncomingCall?
    /// Bumped on every change of `call`, which is not itself observable.
    private(set) var callRevision = 0
    private(set) var muted = false
    private(set) var callError: String?
    /// What the server has sent while calls are on, as counts (for example "INVITE 1 · NOTIFY dialog 2").
    private(set) var activity = ""
    /// Since when calls ring here (registered with Samsung), while on.
    private(set) var readySince: Date?
    /// The connection to the calls server dropped while on and this Mac is registering again by itself.
    private(set) var reconnecting = false

    /// A call that rang on this Mac, for the list on the Calls page.
    struct RecentCall: Identifiable {
        let id = UUID()
        /// As the network gave it. The user's own name for them is looked up when shown, so the list follows them.
        let caller: CallerID
        let endedAt: Date
        /// How long it lasted when answered on this Mac; nil if it wasn't.
        let duration: TimeInterval?
    }

    /// Calls that rang on this Mac since the app opened, newest first. Kept in
    /// memory only: names and numbers are never written to disk.
    private(set) var recentCalls: [RecentCall] = []

    /// How a call ringing here is announced (Calls page).
    enum Alert: String, CaseIterable, Identifiable {
        /// The app's own banner, drawn like a macOS notification, with Accept and Decline always on show.
        case popup
        /// A macOS notification; macOS keeps Accept and Decline under Options.
        case notification
        /// Neither: the window comes forward instead.
        case window

        var id: Self { self }

        static var saved: Alert {
            UserDefaults.standard.string(forKey: Prefs.callAlert).flatMap(Alert.init(rawValue:)) ?? .popup
        }
    }

    /// Brings the main window forward on the Calls page: when a call rings with no other alert,
    /// or from the alert (answered, or clicked to see the call).
    @ObservationIgnored var onShowCall: (() -> Void)?

    /// Who the numbers belong to: the phone's contacts first, then the Mac's.
    let phoneBook = PhoneBook()
    let contacts = CallerContacts()

    /// The caller with the name the user gave them, else as the network gave it.
    func identify(_ caller: CallerID) -> CallerID {
        ContactDirectory.identify(caller, in: phoneBook.directory, contacts.directory)
    }

    /// The contacts with this name and a number.
    func search(_ name: String) -> [ContactDirectory.Match] {
        ContactDirectory.search(name, in: phoneBook.directory, contacts.directory, limit: 8)
    }

    var hasContacts: Bool { !phoneBook.directory.isEmpty || !contacts.directory.isEmpty }

    @ObservationIgnored private let account: SamsungAccount
    @ObservationIgnored private let enrollment: CMCEnrollment
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Cleanup of a leftover enrollment, started when the Calls page opens.
    @ObservationIgnored private var recovery: Task<Void, Never>?
    @ObservationIgnored private var connectionLost = false
    /// Ends the wait of `waitForLostConnection`.
    @ObservationIgnored private var lossSignal: AsyncStream<Void>.Continuation?
    @ObservationIgnored private weak var transport: SIPTLSTransport?
    /// How long a connection may take to recover once the Mac has a network again.
    private static let networkGrace: Duration = .seconds(3)
    @ObservationIgnored private let mediaQueue = DispatchQueue(label: "calls.media", qos: .userInteractive)
    @ObservationIgnored private var socket: UDPSocket?
    @ObservationIgnored private var media: CallMediaControl?
    @ObservationIgnored private var ringer: Timer?
    @ObservationIgnored private let popup = IncomingCallPanel()
    /// Pauses what plays on this Mac while there is a call.
    @ObservationIgnored private let mediaHold = CallMediaHold(
        player: MacMediaPlayer(),
        shouldPause: { UserDefaults.standard.object(forKey: Prefs.callPauseMedia) as? Bool ?? true },
        shouldResume: { UserDefaults.standard.object(forKey: Prefs.callResumeMedia) as? Bool ?? true })
    /// The call whose notification is on screen, to take it away once it stops ringing.
    @ObservationIgnored private var notifiedCallID: String?
    /// Who that notification names.
    @ObservationIgnored private var notifiedCaller: CallerID?

    init(account: SamsungAccount, enrollment: CMCEnrollment) {
        self.account = account
        self.enrollment = enrollment
        isWanted = enrollment.switches[.calls]
        contacts.onChange = { [weak self] in self?.updateAlert() }
        phoneBook.onChange = { [weak self] in self?.updateAlert() }
        phoneBook.isCalling = { [weak self] in self?.call != nil }
        Notifier.onCallAction = { [weak self] id, action in
            guard let self else { return }
            let ringing = self.call.map { $0.callID == id && $0.isRinging } ?? false
            switch action {
            case .accept where ringing:
                self.onShowCall?()
                self.answer()
            case .decline where ringing:
                self.decline()
            case .open, .accept:
                self.onShowCall?()
            case .decline:
                break
            }
        }
    }

    var isRunning: Bool { phase == .running }

    /// Removes an enrollment left by a run that was interrupted. Does nothing without a journal entry.
    /// Runs in the background without touching `phase`: calls are off, and the switch must show that.
    func recoverLeftover() {
        guard !isDemo, !isWanted, !isRunning, recovery == nil, enrollment.hasLeftover else { return }
        recovery = Task {
            defer { recovery = nil }
            note(String(localized: "Rimuovo una registrazione rimasta da un'esecuzione precedente…"))
            do {
                if try await enrollment.recoverLeftover() { note(String(localized: "Registrazione rimossa.")) }
            } catch {
                Log.calls.error("Leftover cleanup failed: \(LoggableError.describe(error), privacy: .public)")
                // Turned on meanwhile: that run removes the leftover itself and reports its own outcome.
                if !isRunning { phase = .failed(String(describing: error)) }
            }
        }
    }

    /// Turns calls off for good: the user did, signed out or reset the preferences. Hangs up and cleans up.
    func cancel() {
        setWanted(false)
        guard !isDemo else {
            isOn = false
            readySince = nil
            return
        }
        isOn = false
        readySince = nil
        if isRunning { task?.cancel() } else { phase = .idle }
    }

    private func setWanted(_ on: Bool) {
        isWanted = on
        enrollment.switches[.calls] = on
    }

    /// At launch: on again if they were. Asks for no permission, nobody clicked.
    func resume() {
        guard !isDemo, isWanted else { return }
        start()
    }

    func turnOn() {
        setWanted(true)
        guard !isDemo else {
            isOn = true
            readySince = .now
            return
        }
        if Alert.saved == .notification { Notifier.requestPermission() }
        contacts.start()
        start()
    }

    // MARK: Call controls

    /// Answers the ringing call on this Mac: microphone, local audio port, then the 200 OK.
    func answer() {
        guard let call, call.isRinging else { return }
        callError = nil
        Task {
            guard await CallAudioEngine.requestMicrophone() else {
                callError = String(localized: "Consenti l'uso del microfono a Galaxy Connect in Impostazioni di Sistema > Privacy e sicurezza > Microfono.")
                return
            }
            guard call.isRinging else { return } // answered elsewhere while the permission prompt was open
            do {
                guard CallMedia.isAvailable else { throw GalaxyError.rejected(String(localized: "Questa copia dell'app non ha l'audio delle chiamate.")) }
                guard let ip = Self.localIPv4() else { throw GalaxyError.rejected(String(localized: "Nessuna rete locale per l'audio della chiamata.")) }
                let socket = try UDPSocket(queue: mediaQueue)
                self.socket = socket
                muted = false
                _ = try call.accept(localIP: ip, port: Int(socket.port)) // media starts from onMedia(.start)
            } catch {
                callError = String(describing: error)
                Log.calls.error("Answer failed: \(LoggableError.describe(error), privacy: .public)")
                endMedia()
            }
        }
    }

    func decline() { call?.decline() }

    func hangUp() { call?.hangUp() }

    func toggleMute() {
        muted.toggle()
        media?.setMuted(muted)
    }

    // MARK: Registration

    private func start() {
        // Still turning off: `start` runs again at the end of that.
        guard !isRunning else { return }
        phase = .running
        isOn = true
        connectionLost = false
        lines = []
        lineCalls = []
        activity = ""
        readySince = nil
        reconnecting = false
        callError = nil
        task = Task {
            var failure: Error?
            let pacer = ReconnectPacer()
            let network = watchNetwork { [weak self] in
                Log.calls.info("Network available or changed")
                pacer.networkReturned()
                self?.dropStaleConnection()
            }
            defer { network.cancel() }
            // CMCEnrollment runs changes in order: a leftover cleanup queued before finishes first,
            // so it cannot remove the enrollment made here.
            do {
                let ctx = try await enrollment.connect(.calls, pacer: pacer, onRetry: { [weak self] error in
                    Log.calls.error("Enrollment failed, trying again: \(LoggableError.describe(error), privacy: .public)")
                    self?.note(String(localized: "Connessione non riuscita: \(LoggableError.describe(error))"))
                }) { [weak self] text in
                    Task { @MainActor in self?.note(text) }
                }
                note(String(localized: "Autorizzazione Samsung ottenuta. Linea trovata, \(ctx.servers.count) server."))
                try await register(ctx, pacer: pacer)
            } catch {
                failure = error
            }
            // The task may have been cancelled to stop it: cleanup must run in a context that is not.
            await Task { @MainActor in await self.cleanUp() }.value
            isOn = false
            readySince = nil
            reconnecting = false
            lineCalls = []
            setCall(nil)
            mediaHold.abandon()
            endMedia()
            if Task.isCancelled {
                phase = .idle
                if isWanted { start() } // turned on again meanwhile
            } else if let failure, !(failure is CancellationError) {
                Log.calls.error("Registration failed: \(LoggableError.describe(failure), privacy: .public)")
                phase = .failed(String(describing: failure))
            } else {
                phase = .succeeded
            }
        }
    }

    private func register(_ context: CallingAccountContext, pacer: ReconnectPacer) async throws {
        let account = self.account, enrollment = self.enrollment
        let registrar = SIPRegistrar(context: context, wlanNodeID: Self.wifiNodeID(), connector: { [weak self] server in
                                         let transport = try await SIPTLSTransport.connect(server)
                                         await self?.opened(transport)
                                         return transport
                                     },
                                     contextProvider: {
                                         let fresh = try await account.callingContext()
                                         await enrollment.adopt(fresh) // turning calls off later needs a valid token
                                         return fresh
                                     })
        registrar.onClosed = { [weak self] error in
            Task { @MainActor in
                self?.connectionLost = true
                self?.lossSignal?.finish()
                self?.note(String(localized: "Connessione al server chiamate persa."))
                Log.calls.error("Registration connection lost: \(LoggableError.describe(error), privacy: .public)")
            }
        }
        registrar.ringsIncoming = true
        registrar.onNotify = { [weak self, weak registrar] _ in
            guard let self, let registrar else { return }
            if self.lineCalls != registrar.lineCalls { self.lineCalls = registrar.lineCalls }
            self.updateMediaHold()
            self.activity = Self.describe(registrar)
        }
        registrar.onIncomingCall = { [weak self, weak registrar] call in self?.incoming(call, next: { registrar?.nextRingingCall }) }
        do {
            do {
                try await registrar.connectAndRegister { [weak self] text in self?.note(text) }
            } catch {
                try Task.checkCancellation()
                if ServiceFailure.isPermanentRegistration(error) { throw error }
                Log.calls.error("First registration failed, trying again: \(LoggableError.describe(error), privacy: .public)")
                try await reconnect(registrar, pacer: pacer, isFirst: true)
            }
            try Task.checkCancellation()
            note(String(localized: "Registrazione SIP riuscita (scadenza \(registrar.expires) s, GRUU: \(registrar.publicGruu != nil ? "sì" : "no"))."))
            note(String(localized: "Pronto: le chiamate in arrivo squillano anche su questo Mac."))
            readySince = .now
            // Calls stay on until turned off: a lost connection (sleep, a new network, a failed refresh or
            // keepalive) is followed by a new registration, retried with a growing pause until it works.
            while !Task.isCancelled {
                await waitForLostConnection()
                guard !Task.isCancelled else { break }
                pacer.connectionLost(after: readySince.map { Date.now.timeIntervalSince($0) } ?? 0)
                readySince = nil
                lineCalls = []
                mediaHold.abandon()
                reconnecting = true
                try await reconnect(registrar, pacer: pacer)
                reconnecting = false
            }
            report(registrar)
            await Task { @MainActor in
                let code = await registrar.stop()
                self.note(String(localized: "Annullamento registrazione SIP: \(code.map(String.init) ?? "nessuna risposta")."))
            }.value
        } catch {
            await Task { @MainActor in _ = await registrar.stop() }.value
            throw error
        }
        registrar.onNotify = nil
        registrar.onIncomingCall = nil
    }

    /// Returns once the connection is lost, or the task is cancelled. Calls can stay on for days: this
    /// sleeps until then instead of looking several times a second.
    private func waitForLostConnection() async {
        guard !connectionLost else { return }
        let (loss, signal) = AsyncStream<Void>.makeStream()
        lossSignal = signal
        for await _ in loss {}
    }

    private func opened(_ transport: SIPTLSTransport) { self.transport = transport }

    /// A connection left on the network the Mac moved from is given up soon. Not during a call, which ends
    /// with the connection and may still recover if that network comes back.
    private func dropStaleConnection() {
        Task { [weak self] in
            try? await Task.sleep(for: Self.networkGrace)
            guard let self, self.call == nil else { return }
            self.transport?.closeIfUnviable()
        }
    }

    /// Registers again after a lost connection, waiting longer after each failed attempt until the network
    /// comes back. Returns once registered or when calls are turned off. A token the server still refuses
    /// after a refresh ends calls with that error: retrying it would never work. So does any refusal of the
    /// first registration.
    private func reconnect(_ registrar: SIPRegistrar, pacer: ReconnectPacer, isFirst: Bool = false) async throws {
        while !Task.isCancelled {
            await pacer.wait { note(String(localized: "Nuovo tentativo di connessione tra \(Int($0)) s…")) }
            guard !Task.isCancelled else { return }
            connectionLost = false
            do {
                try await registrar.reconnect { [weak self] text in self?.note(text) }
                if !isFirst { note(String(localized: "Di nuovo connesso: le chiamate in arrivo squillano anche su questo Mac.")) }
                readySince = .now
                return
            } catch SIPRegistrar.RegistrarError.tokenRejected {
                throw SIPRegistrar.RegistrarError.tokenRejected
            } catch {
                if isFirst, ServiceFailure.isPermanentRegistration(error) { throw error }
                Log.calls.error("Reconnect failed: \(LoggableError.describe(error), privacy: .public)")
                note(String(localized: "Connessione non riuscita: \(LoggableError.describe(error))"))
            }
        }
    }

    // MARK: Incoming calls

    /// `next` gives the call still ringing here that should take the place of the one on screen once it is over.
    private func incoming(_ changed: IncomingCall, next: () -> IncomingCall?) {
        if changed.onMedia == nil {
            changed.onMedia = { [weak self] event in self?.mediaEvent(event) }
        }
        if changed.isOver {
            if call === changed {
                if case .ended(let reason) = changed.state {
                    note(Self.describe(reason))
                    notifyIfMissed(changed, reason: reason)
                    remember(changed)
                }
                setCall(nil)
                // Another call that started ringing meanwhile is still ringing: it is shown and rings now,
                // or it could not be answered and would give up unseen.
                if let waiting = next() { show(waiting) }
            }
            return
        }
        if call == nil {
            show(changed)
        } else if call === changed {
            setCall(changed)
        }
    }

    /// Makes `call` the one on screen and, while it rings, announces it.
    private func show(_ call: IncomingCall) {
        setCall(call)
        if call.isRinging {
            phoneBook.callRinging()
            note(String(localized: "Chiamata in arrivo."))
            alert(for: call)
        }
    }

    /// A call that rang here and ended without being answered on this Mac. The network
    /// doesn't say whether it was picked up on the phone instead, so the text says only
    /// what is certain.
    private func notifyIfMissed(_ call: IncomingCall, reason: IncomingCall.EndReason) {
        guard call.connectedAt == nil, reason == .cancelled || reason == .unanswered,
              UserDefaults.standard.bool(forKey: Prefs.notifyMissedCalls) else { return }
        let caller = identify(call.caller).label
        Notifier.post(title: caller.isEmpty ? String(localized: "Chiamata non risposta") : String(localized: "Chiamata da \(caller)"),
                      body: String(localized: "Non hai risposto su questo Mac."))
    }

    private func remember(_ call: IncomingCall) {
        let now = Date.now
        recentCalls.insert(RecentCall(caller: call.caller, endedAt: now,
                                      duration: call.connectedAt.map { now.timeIntervalSince($0) }), at: 0)
        if recentCalls.count > 10 { recentCalls.removeLast(recentCalls.count - 10) }
    }

    func clearRecentCalls() { recentCalls = [] }

    func removeRecentCall(_ call: RecentCall) { recentCalls.removeAll { $0.id == call.id } }

    /// Demo mode: the switch only pretends. Turning calls on, off or cleaning up never reaches
    /// Samsung, so it can't remove this Mac from the real line or add it.
    @ObservationIgnored private var isDemo = false

    /// Example state for screenshots only (GALAXY_CONNECT_DEMO=1); nothing is registered.
    func loadDemo(phone: Device?) {
        isDemo = true
        isWanted = true
        phoneBook.loadDemo(phone: phone)
        contacts.loadDemo()
        isOn = true
        readySince = .now.addingTimeInterval(-2 * 3600)
        recentCalls = [
            // Fictional 555 numbers, neutral in every language; the first is in the demo contacts.
            RecentCall(caller: CallerID(number: "+1 202 555 0143", name: ""), endedAt: .now.addingTimeInterval(-25 * 60), duration: 192),
            RecentCall(caller: CallerID(number: "+1 202 555 0178", name: ""), endedAt: .now.addingTimeInterval(-3 * 3600), duration: nil),
        ]
    }

    private func setCall(_ value: IncomingCall?) {
        call = value
        callRevision &+= 1
        updateMediaHold()
        if value?.isRinging == true {
            startRinging()
        } else {
            stopRinging()
            popup.dismiss()
            if let id = notifiedCallID {
                Notifier.removeIncomingCall(id: id)
                notifiedCallID = nil
            }
        }
    }

    /// Counts the calls on the phone too: one answered there keeps the Mac's media paused until it ends.
    private func updateMediaHold() {
        let ringing = call?.isRinging == true || lineCalls.contains { $0.direction == .incoming && $0.isRinging }
        mediaHold.update(ringing: ringing, busy: call != nil || !lineCalls.isEmpty)
    }

    /// Announces a call that started ringing here, as chosen on the Calls page. The notification
    /// or pop-up goes away by itself once the call stops ringing here (`setCall`).
    private func alert(for call: IncomingCall) {
        switch Alert.saved {
        case .window:
            onShowCall?()
        case .popup:
            showPopup(for: call)
        case .notification:
            Task {
                let allowed = await Notifier.canAlert()
                guard self.call === call, call.isRinging else { return }
                guard allowed else {
                    // Notifications are off for the app in System Settings: a call must not go unseen.
                    showPopup(for: call)
                    return
                }
                notifiedCallID = call.callID
                announce(identify(call.caller), id: call.callID)
            }
        }
    }

    private func announce(_ caller: CallerID, id: String) {
        notifiedCaller = caller
        Notifier.postIncomingCall(id: id, name: caller.name, number: caller.number)
    }

    /// Contacts were read while a call rings: its pop-up or notification gets the name.
    private func updateAlert() {
        guard let call, call.isRinging else { return }
        let caller = identify(call.caller)
        if notifiedCallID == call.callID, caller != notifiedCaller { announce(caller, id: call.callID) }
        popup.update(.init(name: caller.name, number: caller.number))
        addPhoto(to: caller, for: call)
    }

    /// The picture in the Mac's Contacts joins the pop-up as soon as it is read: the call doesn't wait for it.
    private func addPhoto(to caller: CallerID, for call: IncomingCall) {
        Task {
            guard let photo = await contacts.photo(for: caller.number), self.call === call, call.isRinging else { return }
            popup.update(.init(name: caller.name, number: caller.number, photo: photo))
        }
    }

    /// The card with the caller and Accept / Decline.
    private func showPopup(for call: IncomingCall) {
        let caller = identify(call.caller)
        popup.show(.init(name: caller.name, number: caller.number),
                   accept: { [weak self] in
                       // The window shows the call's controls (mute, hang up) and any answer error.
                       self?.onShowCall?()
                       self?.answer()
                   },
                   decline: { [weak self] in self?.decline() },
                   open: { [weak self] in self?.onShowCall?() })
        addPhoto(to: caller, for: call)
    }

    #if DEBUG
    /// Shows the pop-up with an example caller, without a call (debug hook `callPopup`).
    /// Its buttons only close it. `photo` is a picture's path.
    func previewPopup(name: String, number: String, photo: String?) {
        let caller = identify(CallerID(number: number, name: name))
        popup.show(.init(name: name, number: number),
                   accept: { [weak self] in self?.popup.dismiss() },
                   decline: { [weak self] in self?.popup.dismiss() },
                   open: { [weak self] in self?.popup.dismiss() })
        popup.update(.init(name: caller.name, number: caller.number, photo: photo.flatMap(NSImage.init(contentsOfFile:))))
    }
    #endif

    private func mediaEvent(_ event: IncomingCall.MediaEvent) {
        switch event {
        case .start(let plan):
            startMedia(plan)
        case .replace(let plan):
            guard let media else { startMedia(plan); return }
            // Never a new session here: it would restart the inbound SRTP context at rollover counter 0.
            do {
                try media.update(plan) // the direction is part of the plan
                Log.calls.info("Call audio updated (mode \(plan.encoderMode, privacy: .public), \(plan.suite, privacy: .public))")
            } catch {
                callError = String(localized: "L'audio della chiamata non è partito: \(String(describing: error))")
                Log.calls.error("Call audio update failed: \(LoggableError.describe(error), privacy: .public)")
                call?.hangUp()
            }
        case .direction(let direction):
            media?.setDirection(direction)
            callRevision &+= 1
        case .stop:
            endMedia()
        }
    }

    private func startMedia(_ plan: CallMediaPlan) {
        guard let socket else { return }
        do {
            let session = try CallMedia.session(plan: plan, socket: socket, audio: CallAudioEngine(), queue: mediaQueue)
            session.setMuted(muted)
            try session.start()
            session.setSendEnabled(true) // answered: the plan's direction decides what flows, and re-INVITEs change it
            media = session
            Log.calls.info("Call audio started (mode \(plan.encoderMode, privacy: .public), \(plan.suite, privacy: .public))")
        } catch {
            callError = String(localized: "L'audio della chiamata non è partito: \(String(describing: error))")
            Log.calls.error("Call audio failed: \(LoggableError.describe(error), privacy: .public)")
            call?.hangUp()
        }
    }

    private func endMedia() {
        media?.stop(closeSocket: true)
        media = nil
        socket?.close()
        socket = nil
        muted = false
    }

    /// A short system sound every few seconds while a call rings here.
    private func startRinging() {
        guard ringer == nil else { return }
        NSSound(named: "Submarine")?.play()
        ringer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { _ in
            NSSound(named: "Submarine")?.play()
        }
    }

    private func stopRinging() {
        ringer?.invalidate()
        ringer = nil
    }

    // MARK: Reporting

    static func describe(_ registrar: SIPRegistrar) -> String {
        var parts = registrar.requestCounts.filter { $0.key != "NOTIFY" }.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        parts += registrar.notifyCounts.sorted { $0.key < $1.key }.map { "NOTIFY \($0.key) \($0.value)" }
        return parts.joined(separator: " · ")
    }

    static func describe(_ reason: IncomingCall.EndReason) -> String {
        switch reason {
        case .cancelled: String(localized: "Chiamata terminata prima di una risposta qui (risposta altrove o chiamante che ha riattaccato).")
        case .declined: String(localized: "Chiamata rifiutata.")
        case .remoteHangup: String(localized: "L'altra persona ha riattaccato.")
        case .localHangup: String(localized: "Chiamata terminata.")
        case .unanswered: String(localized: "Nessuna risposta su questo Mac.")
        case .transportLost: String(localized: "Chiamata persa insieme alla connessione.")
        case .failed(let message): String(localized: "Chiamata non riuscita: \(message)")
        }
    }

    private func report(_ registrar: SIPRegistrar) {
        let subscribed = registrar.subscribeStatus.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
        note(String(localized: "Sottoscrizioni: \(subscribed.isEmpty ? "nessuna" : subscribed)."))
        let received = Self.describe(registrar)
        note(String(localized: "Ricevuto dal server: \(received.isEmpty ? "niente" : received)."))
    }

    private func cleanUp() async {
        guard enrollment.services.contains(.calls) else { return }
        let keepsDevice = enrollment.services.count > 1
        note(keepsDevice ? String(localized: "Tolgo le chiamate dalla registrazione di questo Mac (resta per i messaggi)…")
                         : String(localized: "Rimuovo solo questo Mac dai dispositivi per le chiamate…"))
        do {
            try await enrollment.disable(.calls)
            note(keepsDevice ? String(localized: "Fatto: le chiamate non arrivano più su questo Mac.")
                             : String(localized: "Fatto: nessun dispositivo è stato lasciato sul tuo account."))
        } catch {
            note(String(localized: "Non sono riuscito a confermare la rimozione. Il Mac riprova tra poco e alla prossima apertura."))
            Log.calls.error("Lease release failed: \(LoggableError.describe(error), privacy: .public)")
        }
    }

    /// `text` goes to the log as public: errors in it pass through `LoggableError`, or a failed request
    /// would write its whole address there, with the account's sign-in name.
    private func note(_ text: String) {
        lines.append(text)
        // Calls can stay on for days, and offline every reconnect attempt adds a few lines.
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        Log.calls.info("\(text, privacy: .public)")
    }

    /// The Mac's IPv4 address for call audio: Wi-Fi first, then any other active en* interface.
    static func localIPv4() -> String? {
        let networks = LocalNetworks.current()
        return (networks.first { $0.isWiFi } ?? networks.first)?.ip
    }

    /// Wi-Fi BSSID without separators. All zeros when Wi-Fi or Location permission is unavailable.
    static func wifiNodeID() -> String {
        (CWWiFiClient.shared().interface()?.bssid() ?? "00:00:00:00:00:00").replacingOccurrences(of: ":", with: "")
    }
}

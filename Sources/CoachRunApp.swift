//
//  CoachRun — Coach vocal de course à pied pour iPhone (sideload)
//
//  Structure du dépôt :
//    Sources/CoachRunApp.swift        <- CE fichier
//    project.yml
//    .github/workflows/build.yml
//

import SwiftUI
import CoreLocation
import CoreBluetooth
import AVFoundation

// MARK: - App

@main
struct CoachRunApp: App {
    @StateObject private var coach = RunningCoach()
    var body: some Scene {
        WindowGroup { ContentView().environmentObject(coach) }
    }
}

// MARK: - Modèle principal

final class RunningCoach: NSObject, ObservableObject, CLLocationManagerDelegate,
                          CBCentralManagerDelegate, CBPeripheralDelegate, AVSpeechSynthesizerDelegate {

    enum State { case idle, running, paused }

    // ---- Réglages persistés ----
    @AppStorage("targetPaceMin") var targetPaceMin = 5
    @AppStorage("targetPaceSec") var targetPaceSecSet = 30
    @AppStorage("goalDist")      var goalDist = 21.1
    @AppStorage("maxHR")         var maxHR = 185.0
    @AppStorage("hrTargetPct")   var hrTargetPct = 80.0
    @AppStorage("annMin")        var annMin = 5.0
    @AppStorage("drinkMin")      var drinkMin = 15.0
    @AppStorage("fuelStart")     var fuelStart = 45.0
    @AppStorage("fuelEvery")     var fuelEvery = 30.0

    // ---- Données live ----
    @Published var state: State = .idle
    @Published var elapsed: TimeInterval = 0
    @Published var distance: Double = 0            // mètres
    @Published var hr: Int = 0
    @Published var statusLine = "Prêt."
    @Published var logLines: [String] = []
    @Published var gpsAccuracy: Double = -1

    private struct Point { let t: TimeInterval; let d: Double }
    private var trace: [Point] = []
    private var lastFix: CLLocation?
    private var startTimestamp: Date?
    private var accumulatedBeforePause: TimeInterval = 0

    private var lastKmAnnounced = 0
    private var lastAnnMinute = -1.0
    private var lastDrinkMinute = -1.0
    private var lastFuelMinute = -1.0
    private var driftSince: TimeInterval?
    private var hrHighSince: TimeInterval?

    private let loc = CLLocationManager()
    private var bleCentral: CBCentralManager?
    private var hrPeripheral: CBPeripheral?
    private let synth = AVSpeechSynthesizer()

    override init() {
        super.init()
        loc.delegate = self
        loc.activityType = .fitness
        loc.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        loc.pausesLocationUpdatesAutomatically = false
        loc.allowsBackgroundLocationUpdates = true          // GPS écran verrouillé
        loc.showsBackgroundLocationIndicator = true
        synth.delegate = self
    }

    // MARK: Contrôles

    func start() {
        switch loc.authorizationStatus {
        case .notDetermined:
            loc.requestWhenInUseAuthorization()
            statusLine = "Autorise la position pour démarrer le GPS."
        default: break
        }
        state = .running
        startTimestamp = Date()
        lastKmAnnounced = 0
        lastAnnMinute = -1; lastDrinkMinute = -1; lastFuelMinute = -1
        driftSince = nil; hrHighSince = nil
        trace.removeAll(); distance = 0; elapsed = 0
        lastFix = nil
        loc.startUpdatingLocation()
        connectHR()
        speak("Coach démarré. Objectif \(targetPaceMin) minutes \(targetPaceSecSet) secondes au kilomètre sur \(fmt(goalDist, 1)) kilomètres. C'est parti, bonne sortie !")
    }

    func pause() {
        guard state == .running else { return }
        accumulatedBeforePause = elapsed
        state = .paused
        speak("Sortie en pause.")
    }

    func resume() {
        guard state == .paused else { return }
        state = .running
        startTimestamp = Date()   // elapsed repart de accumulatedBeforePause
        speak("On repart !")
    }

    func stop() {
        state = .idle
        loc.stopUpdatingLocation()
        bleCentral?.stopScan()
        let avg = distance > 30 ? elapsed / distance * 1000 : Double.infinity
        speak("Sortie terminée. Distance \(fmt(distance / 1000, 2)) kilomètres en \(timeString). Allure moyenne \(paceString(avg)). Bravo !")
        accumulatedBeforePause = 0
        elapsed = 0
        trace.removeAll()
        lastFix = nil
    }

    // MARK: GPS

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedWhenInUse, state == .running {
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard state == .running else { return }
        for fix in locations {
            gpsAccuracy = fix.horizontalAccuracy
            guard fix.horizontalAccuracy >= 0, fix.horizontalAccuracy < 25 else { continue }
            if let prev = lastFix {
                let d = fix.distance(from: prev)
                if d > 1 && d < 200 { distance += d }
            }
            lastFix = fix
            trace.append(Point(t: elapsedNow(), d: distance))
            if trace.count > 4000 { trace.removeFirst(trace.count - 4000) }
        }
        tick()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        statusLine = "GPS : \(error.localizedDescription)"
    }

    private func elapsedNow() -> TimeInterval {
        accumulatedBeforePause + (startTimestamp.map { Date().timeIntervalSince($0) } ?? 0)
    }

    // MARK: Boucle de coaching (déclenchée par le GPS : fonctionne écran verrouillé)

    private func tick() {
        guard state == .running else { return }
        elapsed = elapsedNow()
        let km = Int(distance / 1000)
        if km > lastKmAnnounced && km > 0 {
            lastKmAnnounced = km
            announceKm(km)
        }
        let minute = floor(elapsed / 60)
        // Point périodique
        if minute > 0, annMin > 0, minute.truncatingRemainder(dividingBy: annMin) == 0, minute != lastAnnMinute {
            lastAnnMinute = minute
            var msg = "\(Int(minute)) minutes. "
            let p = rollingPace()
            msg += p.isFinite ? "Allure \(paceString(p)). " : "Distance \(fmt(distance / 1000, 2)) kilomètres. "
            if hr > 0 { msg += "FC \(hr). " }
            msg += "Projection \(projectionString)."
            speak(msg)
        }
        // Hydratation
        if drinkMin > 0, minute > 0, minute.truncatingRemainder(dividingBy: drinkMin) == 0, minute != lastDrinkMinute {
            lastDrinkMinute = minute
            speak("Pense à boire quelques gorgées maintenant.")
        }
        // Ravitaillement
        if fuelStart > 0, minute >= fuelStart, fuelEvery > 0,
           (minute - fuelStart).truncatingRemainder(dividingBy: fuelEvery) == 0, minute != lastFuelMinute {
            lastFuelMinute = minute
            speak("\(Int(minute)) minutes d'effort : prends un gel ou une source de glucides avec un peu d'eau.")
        }
        // Dérive d'allure
        let p = rollingPace()
        let target = Double(targetPaceMin * 60 + targetPaceSecSet)
        if p.isFinite {
            let diff = p - target
            if abs(diff) > 18 {
                if driftSince == nil { driftSince = elapsed }
                else if elapsed - driftSince! > 45 {
                    driftSince = elapsed
                    if diff > 0 {
                        speak("Attention, tu ralentis : \(Int(diff)) secondes de plus que l'allure cible. Raccourcis la foulée et relance progressivement.")
                    } else {
                        speak("Tu es en avance de \(Int(-diff)) secondes au kilomètre. Relâche légèrement si tu veux tenir jusqu'au bout.")
                    }
                }
            } else { driftSince = nil }
        }
        // Sécurité FC
        if hr > 0 {
            let limit = maxHR * min(hrTargetPct / 100 + 0.08, 0.97)
            if Double(hr) > limit {
                if hrHighSince == nil { hrHighSince = elapsed }
                else if elapsed - hrHighSince! > 60 {
                    hrHighSince = elapsed
                    speak("Fréquence cardiaque élevée : \(hr) battements. Ralentis un peu et respire profondément.")
                }
            } else { hrHighSince = nil }
        }
    }

    private func announceKm(_ km: Int) {
        let p = rollingPace()
        let target = Double(targetPaceMin * 60 + targetPaceSecSet)
        var msg = "Kilomètre \(km). "
        if p.isFinite {
            let diff = Int(p - target)
            if abs(diff) <= 10 { msg += "Allure parfaite, \(paceString(p)). " }
            else if diff > 0 { msg += "Allure \(paceString(p)), soit \(diff) secondes de retard au kilomètre. Relance progressivement. " }
            else { msg += "Allure \(paceString(p)), \(-diff) secondes en avance sur l'objectif. Garde ce rythme. " }
        }
        if hr > 0 { msg += "Fréquence cardiaque \(hr). " }
        if goalDist > distance / 1000 { msg += "Projection \(projectionString) sur \(fmt(goalDist, 1)) kilomètres." }
        speak(msg)
    }

    // MARK: Calculs allure

    private func rollingPace() -> Double {
        guard let last = trace.last, trace.count >= 2 else { return .infinity }
        let cutoff = last.t - 90
        guard let firstIdx = trace.firstIndex(where: { $0.t >= cutoff }),
              firstIdx < trace.count - 1 else { return .infinity }
        let first = trace[firstIdx]
        let dt = last.t - first.t, dd = last.d - first.d
        return (dt > 15 && dd > 15) ? dt / dd * 1000 : .infinity
    }

    var avgPace: Double { distance > 30 ? elapsed / distance * 1000 : .infinity }
    var currentPace: Double { rollingPace() }

    var projectionString: String {
        guard goalDist > 0, distance > 200 else { return "indisponible" }
        return time(from: elapsed / distance * 1000 * goalDist)
    }

    // MARK: Voix (ducking sur Spotify / podcasts)

    private func activateAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                AVAudioSession.Category.playback,
                mode: AVAudioSession.Mode.spokenAudio,
                options: [
                    AVAudioSession.CategoryOptions.mixWithOthers,
                    AVAudioSession.CategoryOptions.duckOthers,
                    AVAudioSession.CategoryOptions.interruptSpokenAudioAndMixWithOthers
                ]
            )
            try session.setActive(true)
        } catch {
            log("Audio session : \(error.localizedDescription)")
        }
    }

    func speakTest() {
        activateAudioSession()
        let texte = "Test de la voix. Je serai ton coach : allure, coeur, projection et ravitaillement."
        let utterance = AVSpeechSynthesisUtterance(string: texte)
        utterance.voice = AVSpeechSynthesisVoice(language: "fr-FR")
        utterance.rate = 0.52
        synth.speak(utterance)
        log("🗣 " + texte)
    }

    private func speak(_ text: String) {
        activateAudioSession()
        let utterance = AVSpeechSynthesisUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "fr-FR")
        utterance.rate = 0.52
        synth.speak(utterance)
        log("🗣 " + text)
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechSynthesisUtterance
    ) {
        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: AVAudioSession.ActivationOptions.notifyOthersOnDeactivation
        )
    }


    // MARK: Fréquence cardiaque (Bluetooth LE, service Heart Rate 0x180D)

    func connectHR() {
        if let central = bleCentral, central.state == .poweredOn {
            central.scanForPeripherals(withServices: [CBUUID(string: "180D")])
        } else {
            bleCentral = CBCentralManager(delegate: self, queue: nil)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            central.scanForPeripherals(withServices: [CBUUID(string: "180D")])
        } else if central.state == .unauthorized {
            statusLine = "Bluetooth non autorisé (réglages iOS)."
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        hrPeripheral = peripheral
        peripheral.delegate = self
        central.stopScan()
        central.connect(peripheral)
        statusLine = "Capteur FC trouvé : \(peripheral.name ?? "capteur")"
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([CBUUID(string: "180D")])
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        peripheral.services?.forEach { peripheral.discoverCharacteristics([CBUUID(string: "2A37")], for: $0) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        service.characteristics?.forEach { peripheral.setNotifyValue(true, for: $0) }
        statusLine = "FC connectée ✅"
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, !data.isEmpty else { return }
        let flags = data[data.startIndex]
        if flags & 0x01 == 0 {
            hr = Int(data[data.index(after: data.startIndex)])
        } else if data.count >= 3 {
            hr = Int(data[data.index(after: data.startIndex)]) | (Int(data[data.index(data.startIndex, offsetBy: 2)]) << 8)
        }
    }

    // MARK: Utilitaires

    func log(_ line: String) {
        logLines.insert("[" + timeString + "] " + line, at: 0)
        if logLines.count > 200 { logLines.removeLast() }
    }

    var timeString: String { time(from: elapsed) }

    func time(from s: TimeInterval) -> String {
        let s = max(0, Int(s))
        return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }

    func paceString(_ paceSecPerKm: Double) -> String {
        guard paceSecPerKm.isFinite, paceSecPerKm > 0, paceSecPerKm < 3600 else { return "--:--" }
        return String(format: "%d:%02d", Int(paceSecPerKm) / 60, Int(paceSecPerKm) % 60)
    }

    func fmt(_ v: Double, _ decimals: Int) -> String {
        String(format: "%.\(decimals)f", v)
    }
}

// MARK: - Interface

struct ContentView: View {
    @EnvironmentObject var coach: RunningCoach

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    statsCard
                    controls
                    settingsCard
                    logCard
                }
                .padding()
            }
            .navigationTitle("Coach Run")
        }
        .navigationViewStyle(.stack)
    }

    private var statsCard: some View {
        VStack(spacing: 8) {
            HStack {
                stat(coach.timeString, "Temps")
                stat(coach.fmt(coach.distance / 1000, 2), "km")
                stat(coach.paceString(coach.currentPace), "/km")
            }
            let target = Double(coach.targetPaceMin * 60 + coach.targetPaceSecSet)
            let diff = coach.currentPace - target
            Text(diff.isFinite ?
                 (abs(diff) <= 10 ? "✔ Sur l'objectif"
                  : diff > 0 ? String(format: "▲ +%.0f s/km de retard", diff)
                  : String(format: "▼ %.0f s/km d'avance", -diff))
                 : "GPS en recherche…")
                .font(.headline)
                .foregroundColor(diff.isFinite ? (abs(diff) <= 10 ? .green : (diff > 0 ? .orange : .yellow)) : .secondary)
            HStack {
                stat(coach.paceString(coach.avgPace), "Moyenne", small: true)
                stat(coach.projectionString, "Proj. \(coach.fmt(coach.goalDist, 1)) km", small: true)
                stat(coach.hr > 0 ? "\(coach.hr)" : "—", "FC bpm", small: true)
            }
            Text(coach.statusLine).font(.caption).foregroundStyle(.secondary)
            if coach.gpsAccuracy >= 0 {
                Text("GPS ±\(Int(coach.gpsAccuracy)) m").font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding().background(RoundedRectangle(cornerRadius: 16).fill(Color(uiColor: .secondarySystemGroupedBackground)))
    }

    private func stat(_ value: String, _ label: String, small: Bool = false) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.system(size: small ? 20 : 28, weight: .bold, design: .rounded)).monospacedDigit()
            Text(label).font(.caption2).foregroundStyle(.secondary).textCase(.uppercase)
        }.frame(maxWidth: .infinity)
    }

    private var controls: some View {
        HStack(spacing: 12) {
            switch coach.state {
            case .idle:
                Button { coach.start() } label: { Text("▶ Démarrer").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(.green).controlSize(.large)
            case .running:
                Button { coach.pause() } label: { Text("⏸ Pause").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(.orange).controlSize(.large)
                Button { coach.stop() } label: { Text("■ Arrêter").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
            case .paused:
                Button { coach.resume() } label: { Text("▶ Reprendre").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(.green).controlSize(.large)
                Button { coach.stop() } label: { Text("■ Arrêter").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
            }
        }
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Réglages").font(.headline)
            Grid(horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow { Stepper(value: $coach.targetPaceMin, in: 2...12) { Text("Allure cible : \(coach.targetPaceMin)'\(String(format: "%02d", coach.targetPaceSecSet))/km") } }
                GridRow { Stepper(value: $coach.goalDist, in: 1...100, step: 0.1) { Text("Distance : \(coach.fmt(coach.goalDist, 1)) km") } }
                GridRow { Stepper(value: $coach.maxHR, in: 100...220) { Text("FC max : \(Int(coach.maxHR)) bpm") } }
                GridRow { Stepper(value: $coach.hrTargetPct, in: 50...95) { Text("FC cible : \(Int(coach.hrTargetPct)) %") } }
                GridRow { Stepper(value: $coach.annMin, in: 1...20) { Text("Annonce : toutes les \(Int(coach.annMin)) min") } }
                GridRow { Stepper(value: $coach.drinkMin, in: 5...60, step: 5) { Text("Boisson : toutes les \(Int(coach.drinkMin)) min") } }
                GridRow { Stepper(value: $coach.fuelStart, in: 0...120, step: 5) { Text("1er gel : à \(Int(coach.fuelStart)) min") } }
                GridRow { Stepper(value: $coach.fuelEvery, in: 10...60, step: 5) { Text("Puis gels : toutes les \(Int(coach.fuelEvery)) min") } }
            }.font(.subheadline)
            Button("🔊 Tester la voix") { coach.speakTest() }
                .font(.subheadline)
        }
        .padding().background(RoundedRectangle(cornerRadius: 16).fill(Color(uiColor: .secondarySystemGroupedBackground)))
    }

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Journal du coach").font(.headline)
            ForEach(coach.logLines.prefix(30), id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding().background(RoundedRectangle(cornerRadius: 16).fill(Color(uiColor: .secondarySystemGroupedBackground)))
    }
}

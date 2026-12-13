//
//  CoachRun — Coach vocal de course à pied pour iPhone (sideload)
//  v3 : icône · FC via HealthKit (montre Withings) en plus du capteur BLE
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
import HealthKit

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
    @AppStorage("targetPaceStr") var targetPaceStr = "5:30"   // "m:ss", saisie libre au clavier
    @AppStorage("goalDist")      var goalDist = 21.1
    @AppStorage("maxHR")         var maxHR = 185.0
    @AppStorage("hrTargetPct")   var hrTargetPct = 80.0
    @AppStorage("annMin")        var annMin = 5.0
    @AppStorage("drinkMin")      var drinkMin = 15.0
    @AppStorage("fuelStart")     var fuelStart = 45.0
    @AppStorage("fuelEvery")     var fuelEvery = 30.0
    @AppStorage("tipsEnabled")   var tipsEnabled = true

    // ---- Données live ----
    @Published var state: State = .idle
    @Published var elapsed: TimeInterval = 0
    @Published var distance: Double = 0            // mètres
    @Published var hr: Int = 0
    @Published var hrSource = ""                   // "BLE" ou "Montre (HealthKit)"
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
    private var tipIndex = 0

    private let loc = CLLocationManager()
    private var bleCentral: CBCentralManager?
    private var hrPeripheral: CBPeripheral?
    private let synth = AVSpeechSynthesizer()
    private let healthStore = HKHealthStore()
    private var hkQuery: HKAnchoredObjectQuery?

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

    // MARK: Allure cible (saisie clavier "m:ss")

    /// Allure cible en secondes/km. Tolère "5:30", "5,5", "5.5" (minutes décimales) ou "330".
    var targetPaceSeconds: Double {
        let cleaned = targetPaceStr
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ",", with: ".")
        if let total = Double(cleaned), !cleaned.contains(":") {
            if cleaned.contains(".") && total < 100 { return total * 60 }
            return total
        }
        let parts = cleaned.split(separator: ":").compactMap { Double($0) }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        if parts.count == 1 { return parts[0] }
        return 330 // 5:30 par défaut si entrée invalide
    }

    var targetPaceLabel: String {
        paceString(targetPaceSeconds)
    }

    // MARK: Voix — sélection de la meilleure voix française disponible
    //
    // Priorité : 1) Voix Personnalisée (iOS 17+, settings > Accessibilité > Voix personnelle)
    //            2) Voix Premium téléchargée
    //            3) Voix Améliorée téléchargée
    //            4) Voix française système par défaut

    func requestVoiceSetup() {
        if #available(iOS 17.0, *) {
            AVSpeechSynthesizer.requestPersonalVoiceAuthorization { status in
                DispatchQueue.main.async {
                    switch status {
                    case .authorized:
                        self.statusLine = "Voix personnelle autorisée ✅"
                    case .denied, .unsupported:
                        break
                    @unknown default:
                        break
                    }
                }
            }
        }
    }

    private func bestFrenchVoice() -> AVSpeechSynthesisVoice? {
        let fr = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("fr") }
        if #available(iOS 17.0, *) {
            if let pv = fr.first(where: { $0.voiceTraits.contains(.isPersonalVoice) }) { return pv }
        }
        if let prem = fr.first(where: { $0.quality == .premium }) { return prem }
        if let enh = fr.first(where: { $0.quality == .enhanced }) { return enh }
        return fr.first
    }

    // MARK: Conseils scientifiques (rotatifs)
    //
    // Sources des repères cités :
    //  - Position stand conjoint ACSM / Academy of Nutrition and Dietetics /
    //    Dietitians of Canada (2016) et Jeukendrup (2014) :
    //    glucides 30-60 g/h pour 1-2,5 h d'effort ; 60-90 g/h au-delà de 2,5 h
    //    avec mélange glucose-fructose (2:1) ; pas de glucides nécessaires < 45 min.
    //  - Hydratation : 400-800 ml/h selon la météo et la sudation (ACSM),
    //    boissons ~6 % de glucides (~30 g/600 ml) si apport hydrique + énergétique combiné.
    //  - Cadence : 170-180 pas/min réduit la surextension et le freinage
    //    (Heiderscheit et al., 2011, Medicine & Science in Sports & Exercise).
    //  - Stratégie : départ prudent / négative split = meilleures performances
    //    documentées sur marathon (analyses de courses réelles).

    private let scienceTips: [String] = [
        "Repère scientifique : sous 45 minutes d'effort, pas besoin de glucides. Au-delà, vise 30 à 60 grammes par heure, soit environ un gel de 25 grammes toutes les 30 à 40 minutes.",
        "Au-delà de 2 heures 30 d'effort, la cible monte à 60 à 90 grammes de glucides par heure, avec un mélange glucose-fructose, car l'intestin absorbe mieux avec deux transporteurs différents.",
        "Hydratation : 400 à 800 millilitres par heure selon la chaleur et ta sudation. Par temps frais et effort court, boire à la soif suffit.",
        "Cadence : viser 170 à 180 pas par minute réduit la foulée excessive, l'impact au sol et le freinage. Petits pas rapides en côte.",
        "Statistiquement, un départ prudent avec seconde moitié légèrement plus rapide donne les meilleurs chronos. Ne joue jamais un chrono sur les 3 premiers kilomètres.",
        "En montée, raccourcis la foulée et augmente la cadence. En descente, penche légèrement le buste en avant plutôt que de freiner talon-avant.",
        "La respiration nasale en échauffement aide au relâchement, mais en effort soutenu, respire par la bouche, librement. La règle : parler en phrases complètes à l'allure facile.",
        "Si ta fréquence cardiaque dérive à allure constante, c'est le signe de fatigue ou de chaleur : privilégie boire, ralentis légèrement plutôt que de forcer.",
        "Pour une boisson d'effort utile : environ 6 pour cent de glucides, soit 30 grammes pour 600 millilitres, plus du sodium si l'effort dépasse 2 heures.",
        "Rappel course : rien de nouveau le jour J. Tout gel, boisson ou intervalle testé aujourd'hui doit avoir été répété à l'entraînement."
    ]

    private func nextTip() -> String {
        guard tipsEnabled else { return "" }
        let tip = scienceTips[tipIndex % scienceTips.count]
        tipIndex += 1
        return " " + tip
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
        requestVoiceSetup()
        speak("Coach démarré. Objectif \(targetPaceLabel) au kilomètre sur \(fmt(goalDist, 1)) kilomètres. C'est parti, bonne sortie !")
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
        startTimestamp = Date()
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
        // Point périodique + conseil rotatif
        if minute > 0, annMin > 0, minute.truncatingRemainder(dividingBy: annMin) == 0, minute != lastAnnMinute {
            lastAnnMinute = minute
            var msg = "\(Int(minute)) minutes. "
            let p = rollingPace()
            msg += p.isFinite ? "Allure \(paceString(p)). " : "Distance \(fmt(distance / 1000, 2)) kilomètres. "
            if hr > 0 { msg += "FC \(hr). " }
            msg += "Projection \(projectionString)."
            msg += nextTip()
            speak(msg)
        }
        // Hydratation — repère ACSM : 400-800 ml/h
        if drinkMin > 0, minute > 0, minute.truncatingRemainder(dividingBy: drinkMin) == 0, minute != lastDrinkMinute {
            lastDrinkMinute = minute
            speak("Bois 2 à 3 gorgées maintenant : environ 400 à 800 millilitres par heure d'effort selon la chaleur.")
        }
        // Ravitaillement — repères ACSM/AND/DC 2016 : 30-60 g/h jusqu'à 2h30, 60-90 g/h au-delà
        if fuelStart > 0, minute >= fuelStart, fuelEvery > 0,
           (minute - fuelStart).truncatingRemainder(dividingBy: fuelEvery) == 0, minute != lastFuelMinute {
            lastFuelMinute = minute
            if elapsed >= 150 * 60 {
                speak("Effort long : cible 60 à 90 grammes de glucides par heure, en mélange glucose-fructose. Gel ou boisson sucrée avec un peu d'eau.")
            } else {
                speak("Prends un gel maintenant : environ 25 grammes de glucides, ce qui te met sur une cible de 30 à 60 grammes par heure.")
            }
        }
        // Dérive d'allure
        let p = rollingPace()
        let target = targetPaceSeconds
        if p.isFinite {
            let diff = p - target
            if abs(diff) > 18 {
                if driftSince == nil { driftSince = elapsed }
                else if elapsed - driftSince! > 45 {
                    driftSince = elapsed
                    if diff > 0 {
                        speak("Attention, tu ralentis : \(Int(diff)) secondes de plus que l'allure cible. Raccourcis la foulée, augmentes légèrement la cadence, relance progressivement.")
                    } else {
                        speak("Tu es en avance de \(Int(-diff)) secondes au kilomètre. Les meilleurs chronos se construisent avec une seconde moitié plus rapide : garde la marge, ne consomme pas ton avance maintenant.")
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
                    speak("Fréquence cardiaque élevée : \(hr) battements. Si elle dérive à allure constante, c'est fatigue ou chaleur : ralentis un peu et respire profondément.")
                }
            } else { hrHighSince = nil }
        }
    }

    private func announceKm(_ km: Int) {
        let p = rollingPace()
        let target = targetPaceSeconds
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
            try AVAudioSession.sharedInstance().setCategory(
                .playback,
                mode: .spokenAudio,
                options: [.mixWithOthers, .duckOthers, .interruptSpokenAudioAndMixWithOthers]
            )
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            log("Audio session : \(error.localizedDescription)")
        }
    }

    private func makeUtterance(_ text: String) -> AVSpeechUtterance {
        let u = AVSpeechUtterance(string: text)
        u.voice = bestFrenchVoice()
        u.rate = 0.5
        u.pitchMultiplier = 1.0
        return u
    }

    func speakTest() {
        activateAudioSession()
        requestVoiceSetup()
        let texte = "Test de la voix. Je serai ton coach : allure, coeur, projection, ravitaillement et conseils."
        synth.speak(makeUtterance(texte))
        log("🗣 " + texte)
        log("Voix utilisée : \(bestFrenchVoice()?.name ?? "système") (qualité \(bestFrenchVoice()?.quality.rawValue ?? 0))")
    }

    private func speak(_ text: String) {
        activateAudioSession()
        synth.speak(makeUtterance(text))
        log("🗣 " + text)
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: .notifyOthersOnDeactivation
        )
    }

    // MARK: Fréquence cardiaque — canal 1 : capteur Bluetooth LE (service Heart Rate 0x180D)

    func connectHR() {
        if let central = bleCentral, central.state == .poweredOn {
            central.scanForPeripherals(withServices: [CBUUID(string: "180D")])
        } else {
            bleCentral = CBCentralManager(delegate: self, queue: nil)
        }
        startHealthKitHR()   // canal 2 en parallèle ; le BLE prendra la priorité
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
        var value = 0
        if flags & 0x01 == 0 {
            value = Int(data[data.index(after: data.startIndex)])
        } else if data.count >= 3 {
            value = Int(data[data.index(after: data.startIndex)]) | (Int(data[data.index(data.startIndex, offsetBy: 2)]) << 8)
        }
        guard value > 0 else { return }
        DispatchQueue.main.async {
            self.hr = value
            self.hrSource = "BLE"
        }
    }

    // MARK: Fréquence cardiaque — canal 2 : HealthKit (montre Withings via l'app Withings → Santé)
    //
    // La montre Withings ne diffuse pas sa FC en Bluetooth standard : elle passe par
    // l'app Withings, qui écrit la FC dans Santé (HealthKit). On lit ici les nouveaux
    // échantillons en continu. Les échantillons de plus de 90 secondes sont ignorés
    // (données synchronisées en retard) pour ne jamais afficher une FC périmée.
    // Le capteur BLE, s'il est connecté, a la priorité.

    private func startHealthKitHR() {
        guard HKHealthStore.isHealthDataAvailable() else {
            log("HealthKit indisponible sur cet appareil.")
            return
        }
        let hrType = HKQuantityType(.heartRate)
        healthStore.requestAuthorization(toShare: nil, read: [hrType]) { [weak self] success, error in
            guard let self = self, success else {
                DispatchQueue.main.async {
                    self?.log("HealthKit : autorisation refusée\(error != nil ? " (\(error!.localizedDescription))" : "").")
                }
                return
            }
            DispatchQueue.main.async { self.log("HealthKit FC : autorisé, à l'écoute de ta montre…") }
            let recentOnly = HKQuery.predicateForSamples(
                withStart: Date(timeIntervalSinceNow: -90),
                end: nil,
                options: .strictStartDate
            )
            let query = HKAnchoredObjectQuery(
                type: hrType,
                predicate: recentOnly,
                anchor: nil,
                limit: HKObjectQueryNoLimit
            ) { [weak self] _, samples, _, _, _ in
                self?.handleHKSamples(samples)
            }
            query.updateHandler = { [weak self] _, samples, _, _, _ in
                self?.handleHKSamples(samples)
            }
            self.hkQuery = query
            self.healthStore.execute(query)
        }
    }

    private func handleHKSamples(_ samples: [HKSample]?) {
        guard let sample = samples?.compactMap({ $0 as? HKQuantitySample }).last else { return }
        // Fraîcheur : ignorer tout échantillon de plus de 90 s (synchro retardée)
        guard Date().timeIntervalSince(sample.endDate) < 90 else { return }
        // Priorité au capteur BLE s'il est connecté
        guard hrPeripheral == nil else { return }
        let bpm = sample.quantity.doubleValue(
            for: HKUnit.count().unitDivided(by: .minute())
        )
        guard bpm > 30, bpm < 250 else { return }
        DispatchQueue.main.async {
            self.hr = Int(bpm.rounded())
            self.hrSource = "Montre (HealthKit)"
            if self.statusLine.hasPrefix("FC") == false {
                self.statusLine = "FC via ta montre (HealthKit) ✅"
            }
        }
    }

    // MARK: Utilitaires

    func log(_ line: String) {
        DispatchQueue.main.async {
            self.logLines.insert("[" + self.timeString + "] " + line, at: 0)
            if self.logLines.count > 200 { self.logLines.removeLast() }
        }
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
            let target = coach.targetPaceSeconds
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
            if !coach.hrSource.isEmpty && coach.hr > 0 {
                Text("FC : \(coach.hrSource)").font(.caption2).foregroundStyle(.secondary)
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

            HStack {
                Text("Allure cible").font(.subheadline)
                Spacer()
                TextField("5:30", text: $coach.targetPaceStr)
                    .keyboardType(.numbersAndPunctuation)
                    .multilineTextAlignment(.center)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                Text("/km").font(.subheadline).foregroundStyle(.secondary)
            }
            Text("Format libre : 5:30, ou 4:58… (minutes:secondes)").font(.caption2).foregroundStyle(.tertiary)

            Grid(horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow { Stepper(value: $coach.goalDist, in: 1...100, step: 0.1) { Text("Distance : \(coach.fmt(coach.goalDist, 1)) km") } }
                GridRow { Stepper(value: $coach.maxHR, in: 100...220) { Text("FC max : \(Int(coach.maxHR)) bpm") } }
                GridRow { Stepper(value: $coach.hrTargetPct, in: 50...95) { Text("FC cible : \(Int(coach.hrTargetPct)) %") } }
                GridRow { Stepper(value: $coach.annMin, in: 1...20) { Text("Annonce : toutes les \(Int(coach.annMin)) min") } }
                GridRow { Stepper(value: $coach.drinkMin, in: 5...60, step: 5) { Text("Boisson : toutes les \(Int(coach.drinkMin)) min") } }
                GridRow { Stepper(value: $coach.fuelStart, in: 0...120, step: 5) { Text("1er gel : à \(Int(coach.fuelStart)) min") } }
                GridRow { Stepper(value: $coach.fuelEvery, in: 10...60, step: 5) { Text("Puis gels : toutes les \(Int(coach.fuelEvery)) min") } }
                GridRow { Toggle("Conseils scientifiques", isOn: $coach.tipsEnabled).font(.subheadline) }
            }

            Button("🔊 Tester la voix") { coach.speakTest() }
                .font(.subheadline)
            Text("Voix naturelle : Réglages > Accessibilité > Contenu énoncé > Voix > Français > télécharge une voix Améliorée ou Premium. iOS 17+ : ta Voix Personnelle (enregistrée dans Réglages) est utilisée automatiquement. FC : capteur Bluetooth prioritaire, sinon FC de ta montre via Santé.")
                .font(.caption2).foregroundStyle(.tertiary)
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

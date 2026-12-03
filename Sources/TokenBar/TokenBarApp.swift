import AppKit
import Combine
import Darwin
import SwiftUI

@main
enum TokenBarMain {
    static func main() {
        // A short-lived CLI process may close its input while a request is in flight.
        // Treat that as an ordinary I/O error instead of terminating the menu bar app.
        signal(SIGPIPE, SIG_IGN)
        if PreviewScenario.current() == nil {
            migrateLegacyStorage()
        }

        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        application.run()
    }

    private static func migrateLegacyStorage() {
        let legacyDomain = "com.local.quotabarlite"
        let currentDomain = "com.local.tokenbar"
        let defaults = UserDefaults.standard
        let legacyValues = defaults.persistentDomain(forName: legacyDomain) ?? [:]
        var currentValues = defaults.persistentDomain(forName: currentDomain) ?? [:]

        if currentValues[StorageKeys.snapshot] == nil {
            currentValues[StorageKeys.snapshot] = currentValues["quotabar-lite.snapshot.v1"]
                ?? legacyValues["quotabar-lite.snapshot.v1"]
        }
        if currentValues[StorageKeys.priceCache] == nil,
           let data = currentValues["tokenbar.price-cache.v4"] as? Data,
           var cache = try? JSONDecoder().decode(PriceCache.self, from: data) {
            cache.openAI.fetchedAt = .distantPast
            cache.claude.fetchedAt = .distantPast
            cache.openAI.etag = nil
            cache.openAI.lastAttemptAt = nil
            cache.claude.etag = nil
            cache.claude.lastAttemptAt = nil
            if let migrated = try? JSONEncoder().encode(cache) {
                currentValues[StorageKeys.priceCache] = migrated
            }
        }
        for key in currentValues.keys where StorageKeys.isObsolete(key) {
            currentValues.removeValue(forKey: key)
        }
        defaults.setPersistentDomain(currentValues, forName: currentDomain)
        TranscriptCache.removeObsolete()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = TokenBarStore()
    private var statusPanel: StatusPanelController?
    private var usageItem: NSStatusItem?
    private var refreshScheduler: NSBackgroundActivityScheduler?
    private var activityWatcher: LocalActivityWatcher?
    private var localRefreshTimer: Timer?
    private var resetTimer: Timer?
    // Keyed by configuration directory, so each account refreshes on its own activity.
    private var pendingLocalAccounts: Set<String> = []
    private var lastLocalScanAt: [String: Date] = [:]
    // Quota moves slowly; opening the menu still reads anything older than the store's freshness limit.
    private let localScanInterval: TimeInterval = 10 * 60
    private var cancellables: Set<AnyCancellable> = []
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusPanel = StatusPanelController(
            contentViewController: NSHostingController(
                rootView: RootView(
                    onWeeklyReset: { [weak self] provider, source, name, fable in
                        self?.statusPanel?.hide()
                        // Leave the menu tracking loop before entering an alert's modal loop.
                        DispatchQueue.main.async { [weak self] in
                            self?.store.confirmWeeklyReset(provider: provider, source: source, name: name, fable: fable)
                        }
                    },
                    onSettings: { [weak self] in
                        self?.statusPanel?.hide()
                        DispatchQueue.main.async { [weak self] in self?.showSettings() }
                    }
                ).environmentObject(store)
            ),
            contentSize: TokenBarLayout.panelSize(for: store.snapshot)
        )
        statusPanel?.onOpen = { [weak self] in self?.store.refreshIfStale() }

        usageItem = makeStatusItem()

        store.$snapshot
            .sink { [weak self] snapshot in
                // The publisher fires before the store holds the new value, so draw from the value it sends.
                self?.updateStatusItems(snapshot)
                self?.scheduleNextResetRefresh(for: snapshot)
            }
            .store(in: &cancellables)

        // The window takes the same height as the panel inside it, estimate plus measured correction.
        store.$snapshot.combineLatest(store.$panelHeightCorrection)
            .sink { [weak self] snapshot, correction in
                self?.statusPanel?.updateContentSize(TokenBarLayout.panelSize(for: snapshot, correction: correction))
            }
            .store(in: &cancellables)

        // Timers pause during sleep, so a reset passed while asleep is caught after wake.
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .delay(for: .seconds(15), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.store.refreshIfStale() }
            .store(in: &cancellables)

        updateStatusItems(store.snapshot)
        store.start()

        if PreviewScenario.current() == nil {
            activityWatcher = LocalActivityWatcher(
                onChange: { [weak self] accounts in self?.localActivityChanged(accounts) },
                claimant: { [weak self] path, provider in self?.store.activityOwner(of: path, provider: provider) }
            )
            // Account folders change with the snapshot's account rows.
            store.$snapshot
                .map { [weak self] _ in self?.store.activitySources ?? [:] }
                .removeDuplicates()
                .sink { [weak self] sources in
                    guard let self, let watcher = activityWatcher else { return }
                    watcher.start(sources: sources)
                    // A forgotten account's activity would otherwise be retried forever.
                    pendingLocalAccounts.formIntersection(watcher.watchedAccounts)
                }
                .store(in: &cancellables)
        }

        store.$isRefreshing
            .filter { !$0 }
            .prefix(1)
            .delay(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.showStatusPanel() }
            .store(in: &cancellables)

        let scheduler = NSBackgroundActivityScheduler(
            identifier: "com.local.tokenbar.usage-refresh"
        )
        scheduler.repeats = true
        scheduler.interval = 30 * 60
        scheduler.tolerance = 60
        scheduler.qualityOfService = .background
        scheduler.schedule { [weak self] completion in
            Task { @MainActor in
                self?.store.refreshIfStale()
            }
            completion(.finished)
        }
        refreshScheduler = scheduler
        // Started after setup, so a slow launch is not taken for a hang and ended on every start.
        MainThreadWatchdog.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshScheduler?.invalidate()
        localRefreshTimer?.invalidate()
        resetTimer?.invalidate()
        activityWatcher?.stop()
        statusPanel?.hide()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        DispatchQueue.main.async { [weak self] in self?.showStatusPanel() }
        return false
    }

    private func showStatusPanel() {
        guard let usageItem else { return }
        statusPanel?.show(relativeTo: usageItem)
    }

    private func localActivityChanged(_ accounts: Set<String>) {
        pendingLocalAccounts.formUnion(accounts)
        let now = Date()
        let next = accounts.map {
            max(now.addingTimeInterval(20),
                lastLocalScanAt[$0]?.addingTimeInterval(localScanInterval) ?? .distantPast)
        }.min() ?? now
        scheduleLocalRefresh(after: max(0, next.timeIntervalSince(now)))
    }

    private func scheduleLocalRefresh(after seconds: TimeInterval) {
        let date = Date().addingTimeInterval(seconds)
        if let timer = localRefreshTimer {
            guard timer.fireDate > date else { return }
            timer.invalidate()
        }
        localRefreshTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) {
            [weak self] _ in
            Task { @MainActor in self?.runLocalRefresh() }
        }
    }

    private func runLocalRefresh() {
        localRefreshTimer = nil
        guard !pendingLocalAccounts.isEmpty else { return }
        // A refresh or a reset in progress would reject this one.
        guard !store.isRefreshing, !store.isResettingQuota else {
            scheduleLocalRefresh(after: 5)
            return
        }
        let now = Date()
        let ready = Set(pendingLocalAccounts.filter {
            now >= (lastLocalScanAt[$0]?.addingTimeInterval(localScanInterval) ?? .distantPast)
        })
        guard !ready.isEmpty else {
            scheduleNextPendingLocalRefresh()
            return
        }
        let attempted = store.refresh(
            force: false,
            accounts: ready,
            scanLocal: true
        )
        for account in ready { lastLocalScanAt[account] = now }
        pendingLocalAccounts.subtract(attempted)
        // A turned-off folder is never read, so its scan just now is all its activity needs.
        pendingLocalAccounts.subtract(ready.filter { store.snapshot.isHidden($0) })
        scheduleNextPendingLocalRefresh()
    }

    private func scheduleNextPendingLocalRefresh() {
        guard !pendingLocalAccounts.isEmpty else { return }
        let next = pendingLocalAccounts.map {
            max(store.nextAttemptDate(forAccount: $0),
                lastLocalScanAt[$0]?.addingTimeInterval(localScanInterval) ?? .distantPast)
        }.min() ?? Date()
        scheduleLocalRefresh(after: max(5, next.timeIntervalSinceNow))
    }

    /// Every quota row's account, keyed by the folder or ID a refresh takes.
    private func quotaAccounts(_ snapshot: AppSnapshot) -> [(String, ProviderSnapshot)] {
        [(AccountSource.primaryDirectory(for: .claude).path, snapshot.claude),
         (AccountSource.primaryDirectory(for: .codex).path, snapshot.codex)]
            + (snapshot.additionalClaudeAccounts ?? []).map { ($0.sourceDirectory, $0.quota) }
            + (snapshot.additionalCodexAccounts ?? []).map { ($0.sourceDirectory, $0.quota) }
            + (snapshot.kiroAccounts ?? []).map { ($0.id, $0.quota) }
    }

    /// A minute after each of the account's windows resets, when its provider reports the new window.
    private func resetRefreshTimes(_ quota: ProviderSnapshot) -> [Date] {
        quota.displayWindows.compactMap { $0.resetsAt?.addingTimeInterval(60) }
    }

    private func scheduleNextResetRefresh(for snapshot: AppSnapshot) {
        // Refreshing after any reset reads the new window, and after a 5-hour one lets the store start the next.
        let now = Date()
        guard let date = quotaAccounts(snapshot).flatMap({ resetRefreshTimes($0.1) }).filter({ $0 > now }).min()
        else { return }
        scheduleResetRefresh(at: date)
    }

    private func scheduleResetRefresh(at date: Date) {
        if let timer = resetTimer {
            guard timer.fireDate > date else { return }
            timer.invalidate()
        }
        // Common modes keep the timer firing while the menu is tracking.
        let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.runResetRefresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        resetTimer = timer
    }

    private func runResetRefresh() {
        resetTimer = nil
        // A window past its reset reads 0% even when a cooldown holds the refresh back, so the gauge redraws now.
        updateStatusItems(store.snapshot)
        guard !store.isRefreshing, !store.isResettingQuota else {
            scheduleResetRefresh(at: Date().addingTimeInterval(5))
            return
        }
        let now = Date()
        // Only accounts with a reset since their last attempt need a reading, so a lapsed sign-in is tried once.
        let due = quotaAccounts(store.snapshot).filter { _, quota in
            resetRefreshTimes(quota).contains { $0 <= now && $0 > (quota.lastAttemptAt ?? .distantPast) }
        }
        let attempted = store.refresh(accounts: Set(due.map(\.0)))
        // A rate-limit cooldown skips an account, so retry once it ends.
        if let retry = due.filter({ !attempted.contains($0.0) })
            .compactMap({ $0.1.nextAllowedRefreshAt }).filter({ $0 > now }).min() {
            scheduleResetRefresh(at: retry)
        }
        // A refresh that sends no snapshot leaves no one else to schedule the next account's reset.
        scheduleNextResetRefresh(for: store.snapshot)
    }

    private func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView().environmentObject(store)))
            window.title = "Token Bar Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        // A menu bar app is not active, so its window would open behind the current app.
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // No tooltip: an auto-hiding menu bar can leave it stranded mid-screen after the bar hides.
    private func makeStatusItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.menu = statusPanel?.menu
        item.button?.imagePosition = .imageOnly
        return item
    }

    private func updateStatusItems(_ snapshot: AppSnapshot) {
        let claudePercent = averagePercent(snapshot.accountRows(for: .claude).map(\.quota))
        let codexPercent = averagePercent(snapshot.accountRows(for: .codex).map(\.quota))
        switch snapshot.presentation {
        case .claudeOnly:
            usageItem?.button?.image = singleGaugeImage(percent: claudePercent, color: QuotaBarColor.claude)
            usageItem?.button?.setAccessibilityLabel(
                "Claude usage gauge, \(accessibilityPercent(claudePercent))."
            )
        case .codexOnly:
            usageItem?.button?.image = singleGaugeImage(percent: codexPercent, color: QuotaBarColor.codex)
            usageItem?.button?.setAccessibilityLabel(
                "Codex usage gauge, \(accessibilityPercent(codexPercent))."
            )
        case .both, .none:
            usageItem?.button?.image = splitGaugeImage(
                leftPercent: claudePercent,
                rightPercent: codexPercent
            )
            usageItem?.button?.setAccessibilityLabel(
                "Split usage gauge. Red, \(accessibilityPercent(claudePercent)) Claude. "
                    + "Blue, \(accessibilityPercent(codexPercent)) Codex. White shows available quota."
            )
        }
    }

    // Accounts count equally because plan sizes are unknown, so one full account of two reads as half used.
    private func averagePercent(_ accounts: [ProviderSnapshot]) -> Double? {
        let percents = accounts.compactMap(mostConstrainedPercent)
        return percents.isEmpty ? nil : percents.reduce(0, +) / Double(percents.count)
    }

    private func mostConstrainedPercent(_ snapshot: ProviderSnapshot) -> Double? {
        // Extra usage is a spending pool, not a rate-limit window.
        snapshot.displayWindows
            .filter { $0.limitID != "claude:extra_usage" }
            .map(\.usedPercent)
            .max()
    }

    private func accessibilityPercent(_ percent: Double?) -> String {
        percent.map { "\(Int($0.rounded())) percent used" } ?? "unavailable"
    }

    private func splitGaugeImage(leftPercent: Double?, rightPercent: Double?) -> NSImage {
        let size = NSSize(width: 22, height: 22)
        let image = NSImage(size: size, flipped: false) { [weak self] rect in
            guard let self else { return false }
            let center = NSPoint(x: rect.midX, y: rect.midY)
            let rotationAngle: CGFloat = 35

            drawGaugeCenter(at: center)

            drawGaugeArc(
                center: center,
                startAngle: 110 + rotationAngle,
                endAngle: 250 + rotationAngle,
                percent: leftPercent,
                baseColor: QuotaBarColor.claude
            )
            drawGaugeArc(
                center: center,
                startAngle: -70 + rotationAngle,
                endAngle: 70 + rotationAngle,
                percent: rightPercent,
                baseColor: QuotaBarColor.codex
            )
            return true
        }

        image.isTemplate = false
        return image
    }

    private func singleGaugeImage(percent: Double?, color: NSColor) -> NSImage {
        let size = NSSize(width: 22, height: 22)
        let image = NSImage(size: size, flipped: false) { [weak self] rect in
            guard let self else { return false }
            let center = NSPoint(x: rect.midX, y: rect.midY)
            drawGaugeCenter(at: center)
            drawGaugeArc(
                center: center,
                startAngle: 75,
                endAngle: 355,
                percent: percent,
                baseColor: color
            )
            return true
        }
        image.isTemplate = false
        return image
    }

    private func drawGaugeCenter(at center: NSPoint) {
        let centerCircle = NSBezierPath(
            ovalIn: NSRect(x: center.x - 4.5, y: center.y - 4.5, width: 9, height: 9)
        )
        NSColor(srgbRed: 0xFF / 255, green: 0xD2 / 255, blue: 0x1F / 255, alpha: 1)
            .setFill()
        centerCircle.fill()
    }

    private func drawGaugeArc(
        center: NSPoint,
        startAngle: CGFloat,
        endAngle: CGFloat,
        percent: Double?,
        baseColor: NSColor
    ) {
        let track = gaugeArcPath(
            center: center,
            radius: 8,
            startAngle: startAngle,
            endAngle: endAngle
        )
        track.lineWidth = 3
        track.lineCapStyle = .round
        NSColor(
            srgbRed: 0xEE / 255,
            green: 0xEE / 255,
            blue: 0xEE / 255,
            alpha: 1
        ).setStroke()
        track.stroke()

        guard let percent else { return }
        let clampedPercent = min(100, max(0, percent))
        guard clampedPercent > 0 else { return }
        let progressEnd = startAngle
            + (endAngle - startAngle) * CGFloat(clampedPercent) / 100
        let progress = gaugeArcPath(
            center: center,
            radius: 8,
            startAngle: startAngle,
            endAngle: progressEnd
        )
        progress.lineWidth = 3
        progress.lineCapStyle = .round
        QuotaBarColor.at(clampedPercent, base: baseColor).setStroke()
        progress.stroke()
    }

    private func gaugeArcPath(
        center: NSPoint,
        radius: CGFloat,
        startAngle: CGFloat,
        endAngle: CGFloat
    ) -> NSBezierPath {
        let path = NSBezierPath()
        let span = endAngle - startAngle
        let segmentCount = max(1, Int(ceil(abs(span) / 4)))
        for segment in 0...segmentCount {
            let progress = CGFloat(segment) / CGFloat(segmentCount)
            let radians = (startAngle + span * progress) * .pi / 180
            let point = NSPoint(
                x: center.x + cos(radians) * radius,
                y: center.y + sin(radians) * radius
            )
            if segment == 0 {
                path.move(to: point)
            } else {
                path.line(to: point)
            }
        }
        return path
    }
}

@MainActor
private final class StatusPanelController: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    var onOpen: (() -> Void)?
    private let contentItem = NSMenuItem()
    private let contentViewController: NSViewController
    private(set) var isShown = false

    init(contentViewController: NSViewController, contentSize: NSSize) {
        self.contentViewController = contentViewController
        super.init()
        contentViewController.view.setFrameSize(contentSize)
        contentItem.view = contentViewController.view
        menu.addItem(contentItem)
        menu.autoenablesItems = false
        menu.delegate = self
    }

    func show(relativeTo item: NSStatusItem) {
        guard !isShown, let button = item.button else { return }
        button.performClick(nil)
    }

    func hide() {
        menu.cancelTracking()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isShown = true
        onOpen?()
    }

    func menuDidClose(_ menu: NSMenu) {
        isShown = false
        HoverTip.shared.hide()
    }

    func updateContentSize(_ size: NSSize) {
        guard contentViewController.view.frame.size != size else { return }
        contentViewController.view.setFrameSize(size)
    }
}

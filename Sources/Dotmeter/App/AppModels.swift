import SwiftUI

/// Everything the views share, made once.
@MainActor
final class AppModels {
    // The slow parts of a launch, started here on other threads while macOS sets the app up on this one. The models
    // made from them are made when first asked for, and wait then for whatever is not there yet: none of them is
    // ever seen, or saved, without its data. The monitor starts its collectors the same way.
    private var timelineFile: Early<TimelineStore.Saved>! = Early { TimelineStore.read() }
    private var startupDisk: Early<StorageVolume>! = Early { StorageModel.standardBackend().volume() }

    let monitor = SystemMonitor()
    let analysis = AnalysisSession()
    let quit = QuitModel()
    let explainer = Explainer()
    let loginItems = LoginItemsModel()
    let cables = CableStore()
    let uninstallHelper = UninstallHelper()
    let publicAddress = PublicAddress()
    let updates = UpdateModel()
    let runners = RunnersModel()
    let macs = MacsModel()
    let watch = ActivityWatch()

    private(set) lazy var timeline: TimelineStore = LaunchLog.time("the timeline") {
        defer { timelineFile = nil }
        return TimelineStore(timelineFile.get())
    }
    private(set) lazy var storage: StorageModel = LaunchLog.time("the storage model") {
        defer { startupDisk = nil }
        let storage = StorageModel(volume: startupDisk.get())
        storage.helper = uninstallHelper
        return storage
    }
    private(set) lazy var speed: SpeedTestModel = {
        let speed = SpeedTestModel()
        speed.store = timeline
        speed.load(timeline.speedTests)
        return speed
    }()

    init() {
        analysis.storageSummary = { [weak self] in self?.storage.claudeSummary }
        explainer.storageSummary = { [weak self] in self?.storage.claudeSummary }
        explainer.timelineSummary = { [weak self] in self?.timeline.weekSummary() }
        monitor.addObserver { [weak quit] snapshot in quit?.reconcile(with: snapshot.apps) }
        // The disk is read on every tick; the storage figures, in the menu bar and everywhere else, follow it.
        monitor.addObserver { [weak self] snapshot in
            if snapshot.disk.total > 0 { self?.storage.follow(free: snapshot.disk.free) }
        }
        // A followed cable's record builds whether or not the USB area is open: the ports are read when something
        // is plugged in or pulled out, and once a minute besides, for as long as any cable is being followed.
        // A connection that comes up slower than it could is written to the Timeline, so the ports are read when
        // something is plugged in, with a slow clock behind that in case the registry says nothing.
        monitor.setUSBBackground("timeline", every: 120)
        monitor.setUSBBackground("following", every: cables.cables.isEmpty ? nil : 60)
        cables.followingChanged = { [weak monitor] following in monitor?.setUSBBackground("following", every: following ? 60 : nil) }
        monitor.addObserver { [weak cables] snapshot in
            if let usb = snapshot.usb { cables?.record(usb, at: snapshot.timestamp) }
        }
    }
}

extension View {
    func dotmeterModels(_ models: AppModels) -> some View {
        environment(models.monitor)
            .environment(models.analysis)
            .environment(models.storage)
            .environment(models.quit)
            .environment(models.explainer)
            .environment(models.timeline)
            .environment(models.speed)
            .environment(models.cables)
            .environment(models.uninstallHelper)
            .environment(models.publicAddress)
            .environment(models.updates)
            .environment(models.runners)
            .environment(models.macs)
            .environment(models.watch)
            .environment(models.loginItems)
            .environment(AppSettings.shared)
    }
}

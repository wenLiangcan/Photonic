import AppKit
import Darwin
import Foundation
import UniformTypeIdentifiers

struct ViewerItem: Identifiable, Hashable, Sendable {
    let url: URL
    let id: String
    let isNetworkFile: Bool
    let thumbnailVersion: String?
    var fileName: String { url.lastPathComponent }
    var thumbnailKey: String { thumbnailVersion ?? id }
    var isNetworkJPEG: Bool {
        isNetworkFile && ["jpg", "jpeg"].contains(url.pathExtension.lowercased())
    }

    init(url: URL, networkVolume: String? = nil) {
        self.url = url
        id = url.standardizedFileURL.path
        isNetworkFile = networkVolume != nil
        if let networkVolume,
           let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
           let size = values.fileSize, let date = values.contentModificationDate {
            thumbnailVersion = "\(networkVolume)\u{0}\(id)\u{0}\(size)\u{0}\(date.timeIntervalSinceReferenceDate.bitPattern)"
        } else {
            thumbnailVersion = nil
        }
    }
}

enum ComparisonSide: String, Sendable {
    case primary = "A"
    case secondary = "B"
}

enum PagingDirection: Equatable, Sendable {
    case forward, backward
}

struct PagingTransition: Equatable, Sendable {
    let id = UUID()
    let direction: PagingDirection
    let releaseVelocityPagesPerSecond: Double?
}

@MainActor
final class SinglePhotoSwipeController: ObservableObject {
    struct CancelEvent: Equatable, Sendable {
        let id = UUID()
        let velocityPagesPerSecond: Double
    }

    @Published private(set) var dragPages: CGFloat = 0
    @Published private(set) var isDragging = false
    @Published private(set) var cancelEvent: CancelEvent?

    func updateDrag(offsetPoints: Double, viewportWidth: Double) {
        let stride = max(viewportWidth, 1) + Double(SinglePhotoCarouselState.pageSpacing)
        isDragging = true
        dragPages = CGFloat(-offsetPoints / stride)
    }

    func endDragForCommit() {
        isDragging = false
        dragPages = 0
    }

    func endDragWithCancel(velocityPagesPerSecond: Double) {
        isDragging = false
        dragPages = 0
        cancelEvent = CancelEvent(velocityPagesPerSecond: velocityPagesPerSecond)
    }

    func clearImmediately() {
        isDragging = false
        dragPages = 0
        cancelEvent = nil
    }
}

enum ViewerMode: String, Sendable {
    case single
    case waterfall
}

enum WaterfallNavigationDirection: Equatable, Sendable {
    case left
    case down
    case up
    case right
}

struct WaterfallNavigationCommand: Equatable, Sendable {
    let id = UUID()
    let direction: WaterfallNavigationDirection

    static func == (lhs: WaterfallNavigationCommand, rhs: WaterfallNavigationCommand) -> Bool {
        lhs.id == rhs.id
    }
}

struct NavigationLoopFeedback: Equatable, Identifiable, Sendable {
    enum Destination: Equatable, Sendable {
        case first
        case last
    }

    let id = UUID()
    let destination: Destination
}

struct SlideshowFeedback: Equatable, Identifiable, Sendable {
    enum State: Equatable, Sendable {
        case started
        case stopped
    }

    let id = UUID()
    let state: State
}

enum ZoomAction: Sendable {
    case zoomIn
    case zoomOut
    case fit
    case reset
    case continuous(delta: Double, anchor: CGPoint)
}

struct ZoomCommand: Equatable, Sendable {
    let id = UUID()
    let action: ZoomAction

    static func == (lhs: ZoomCommand, rhs: ZoomCommand) -> Bool { lhs.id == rhs.id }
}

@MainActor
final class ViewerStore: ObservableObject {
    private struct WeakViewerStore {
        weak var store: ViewerStore?
    }

    private static var activeStores: [ObjectIdentifier: WeakViewerStore] = [:]
    private static var memoryReclaimTask: Task<Void, Never>?

    weak var window: NSWindow?
    let swipeController = SinglePhotoSwipeController()
    @Published private(set) var items: [ViewerItem] = []
    private(set) var pagingEpoch = 0
    private(set) var pagingStep = 0
    private(set) var pagingAnchorIndex = 0
    private(set) var pagingTransition: PagingTransition?
    var pagingDirection: PagingDirection? { pagingTransition?.direction }
    @Published var currentIndex = 0
    @Published var comparisonItem: ViewerItem?
    @Published var isComparing = false
    @Published private(set) var isComparisonSwapped = false
    @Published var isSlideshowRunning = false
    @Published var rotationQuarterTurns = 0
    @Published var zoomCommand: ZoomCommand?
    @Published var viewMode: ViewerMode = .single
    @Published var waterfallImageSize = 220.0
    @Published var waterfallNavigationCommand: WaterfallNavigationCommand?
    @Published var isShortcutReferenceVisible = false
    @Published var navigationLoopFeedback: NavigationLoopFeedback?
    @Published var slideshowFeedback: SlideshowFeedback?

    private let imageCache: ImageCache
    private let waterfallLoader: WaterfallImageLoader
    private let metadataLoader: ImageMetadataLoader
    private let releasesCachesWithoutWindow: Bool
    private var slideshowTask: Task<Void, Never>?
    private var openPanel: NSOpenPanel?
    static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "hif", "gif", "tif", "tiff", "bmp", "webp", "avif", "avifs", "jxl", "exr"
    ]

    static func allowedOpenPanelContentTypes(selectingComparison: Bool) -> [UTType] {
        var allowedContentTypes: [UTType] = [.image]
        let explicitTypes: [UTType?] = [
            UTType("public.avif"),
            UTType("public.avis"),
            UTType(filenameExtension: "hif"),
            UTType(filenameExtension: "avif"),
            UTType(filenameExtension: "avifs")
        ]
        for type in explicitTypes.compactMap({ $0 }) where !allowedContentTypes.contains(type) {
            allowedContentTypes.append(type)
        }
        if !selectingComparison {
            allowedContentTypes.append(.folder)
        }
        return allowedContentTypes
    }

    init(
        imageCache: ImageCache = .shared,
        waterfallLoader: WaterfallImageLoader = .shared,
        metadataLoader: ImageMetadataLoader = .shared,
        releasesCachesWithoutWindow: Bool = false
    ) {
        self.imageCache = imageCache
        self.waterfallLoader = waterfallLoader
        self.metadataLoader = metadataLoader
        self.releasesCachesWithoutWindow = releasesCachesWithoutWindow
        Self.activeStores[ObjectIdentifier(self)] = WeakViewerStore(store: self)
    }

    deinit {
        slideshowTask?.cancel()
    }

    var currentItem: ViewerItem? {
        items.indices.contains(currentIndex) ? items[currentIndex] : nil
    }

    var positionText: String {
        guard !items.isEmpty else { return "" }
        return "\(currentIndex + 1) of \(items.count)"
    }

    func presentOpenPanel(
        selectingComparison: Bool = false,
        comparisonSide: ComparisonSide = .secondary
    ) {
        if let openPanel {
            openPanel.makeKeyAndOrderFront(nil)
            return
        }

        let panel = NSOpenPanel()
        panel.title = selectingComparison
            ? "Choose an image for side \(comparisonSide.rawValue)"
            : "Open an image or folder"
        panel.prompt = selectingComparison ? "Choose" : "Open"
        panel.allowedContentTypes = Self.allowedOpenPanelContentTypes(selectingComparison: selectingComparison)
        panel.canChooseFiles = true
        panel.canChooseDirectories = !selectingComparison
        panel.allowsMultipleSelection = !selectingComparison
        panel.resolvesAliases = true
        if selectingComparison {
            let referenceItem = comparisonSide == .primary ? currentItem : comparisonItem ?? currentItem
            panel.directoryURL = referenceItem?.url.deletingLastPathComponent()
        }

        openPanel = panel
        NotificationCenter.default.post(name: .photonicFilePickerWillOpen, object: window)
        panel.begin { [weak self, weak panel] response in
            guard let self else { return }
            defer {
                if self.openPanel === panel { self.openPanel = nil }
                NotificationCenter.default.post(name: .photonicFilePickerDidClose, object: self.window)
            }
            guard response == .OK, let panel else { return }

            if selectingComparison, let url = panel.url {
                let selected = url.standardizedFileURL
                if comparisonSide == .primary {
                    self.replacePrimaryComparisonItem(with: selected)
                } else {
                    self.comparisonItem = ViewerItem(url: selected)
                }
                self.isComparing = true
                self.stopSlideshow()
                self.focusViewerWindow()
            } else {
                self.open(urls: panel.urls)
            }
        }
    }

    func open(urls: [URL]) {
        Self.memoryReclaimTask?.cancel()
        Self.memoryReclaimTask = nil
        dismissOpenPanel()
        let inputs = urls.map(\.standardizedFileURL)
        var selectedFile: URL?
        var containsFolder = false
        var expanded: [URL] = []
        for url in inputs {
            if isDirectory(url) {
                containsFolder = true
                expanded.append(contentsOf: images(in: url))
            } else if isSupportedImage(url) {
                selectedFile = selectedFile ?? url
                expanded.append(url)
            }
        }
        let valid = uniqueSorted(expanded)
        guard let selected = selectedFile ?? valid.first else { return }

        if containsFolder || valid.count > 1 {
            items = makeItems(from: valid)
        } else {
            items = makeItems(from: siblingImages(around: selected))
        }
        currentIndex = items.firstIndex { $0.url == selected } ?? 0
        resetPagingCoordinate()
        comparisonItem = nil
        isComparing = false
        isComparisonSwapped = false
        isShortcutReferenceVisible = false
        navigationLoopFeedback = nil
        slideshowFeedback = nil
        resetViewState()
        focusViewerWindow()
    }

    func open(url: URL) {
        open(urls: [url])
    }

    func closeImage() {
        stopSlideshow()
        items = []
        currentIndex = 0
        resetPagingCoordinate()
        comparisonItem = nil
        isComparing = false
        isComparisonSwapped = false
        viewMode = .single
        isShortcutReferenceVisible = false
        navigationLoopFeedback = nil
        slideshowFeedback = nil
        releaseUnusedMemoryIfIdle()
    }

    private func releaseUnusedMemoryIfIdle() {
        guard window != nil || releasesCachesWithoutWindow else { return }
        Self.activeStores = Self.activeStores.filter { $0.value.store != nil }
        let hasOpenPeer = Self.activeStores.values.contains {
            guard let store = $0.store, store !== self else { return false }
            return store.imageCache === imageCache && store.currentItem != nil
        }
        guard !hasOpenPeer else { return }

        imageCache.clear()
        waterfallLoader.clearThumbnailCache()
        metadataLoader.clear()

        let cache = imageCache
        let loader = waterfallLoader
        let metadata = metadataLoader
        Self.memoryReclaimTask?.cancel()
        Self.memoryReclaimTask = Task { @MainActor [weak self] in
            await loader.clearMemory()
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            if let overlayWindow = self?.window as? ViewerOverlayWindow,
               self?.currentItem == nil,
               overlayWindow.isVisible,
               overlayWindow.attachedSheet == nil {
                overlayWindow.installHostingView()
            }
            // Allow the replaced NSHostingView, its AttributeGraph, and Core Animation
            // layers to finish deallocating before returning free pages to the OS.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            Self.activeStores = Self.activeStores.filter { $0.value.store != nil }
            let peerReopened = Self.activeStores.values.contains {
                guard let store = $0.store else { return false }
                return store.imageCache === cache && store.currentItem != nil
            }
            guard !peerReopened else { return }
            cache.clear()
            loader.clearThumbnailCache()
            metadata.clear()
            Self.relieveMallocZones()

            // ImageIO / MediaToolbox (AVIF, HEIC) retains decoded IOSurface pools
            // for ~1.5–2s after the last image releases. Run a second lightweight
            // relief pass once those pools expire so freed pages return promptly.
            try? await Task.sleep(for: .milliseconds(2200))
            guard !Task.isCancelled else { return }
            Self.activeStores = Self.activeStores.filter { $0.value.store != nil }
            let stillActive = Self.activeStores.values.contains {
                guard let store = $0.store else { return false }
                return store.imageCache === cache && store.currentItem != nil
            }
            guard !stillActive else { return }
            Self.relieveMallocZones()
        }
    }

    private static func relieveMallocZones() {
        malloc_zone_pressure_relief(nil, 0)
        if let purgeable = malloc_default_purgeable_zone() {
            malloc_zone_pressure_relief(purgeable, 0)
        }
    }

    func next() {
        swipeController.endDragForCommit()
        step(direction: .forward, releaseVelocityPagesPerSecond: nil)
    }

    func previous() {
        swipeController.endDragForCommit()
        step(direction: .backward, releaseVelocityPagesPerSecond: nil)
    }

    func commitSwipe(_ outcome: HorizontalSwipeOutcome) {
        switch outcome {
        case .next(let velocity):
            swipeController.endDragForCommit()
            step(direction: .forward, releaseVelocityPagesPerSecond: velocity)
        case .previous(let velocity):
            swipeController.endDragForCommit()
            step(direction: .backward, releaseVelocityPagesPerSecond: velocity)
        case .cancel(let velocity):
            swipeController.endDragWithCancel(velocityPagesPerSecond: velocity)
        }
    }

    private func step(direction: PagingDirection, releaseVelocityPagesPerSecond: Double?) {
        guard !items.isEmpty else { return }
        if items.count == 1 {
            pagingTransition = nil
            resetViewState()
            return
        }
        let wrapsToFirst = direction == .forward && viewMode == .single && currentIndex == items.count - 1
        let wrapsToLast = direction == .backward && viewMode == .single && currentIndex == 0
        let delta = direction == .forward ? 1 : -1
        pagingStep += delta
        pagingTransition = PagingTransition(
            direction: direction,
            releaseVelocityPagesPerSecond: releaseVelocityPagesPerSecond
        )
        currentIndex = ((pagingAnchorIndex + pagingStep) % items.count + items.count) % items.count
        if wrapsToFirst {
            navigationLoopFeedback = NavigationLoopFeedback(destination: .first)
        } else if wrapsToLast {
            navigationLoopFeedback = NavigationLoopFeedback(destination: .last)
        } else {
            navigationLoopFeedback = nil
        }
        resetViewState()
    }

    func rotateClockwise() {
        rotationQuarterTurns = (rotationQuarterTurns + 1) % 4
    }

    func resetRotation() {
        rotationQuarterTurns = 0
    }

    func increaseImageSize() {
        if viewMode == .waterfall {
            waterfallImageSize = min(waterfallImageSize + 24, 420)
        } else {
            requestZoom(.zoomIn)
        }
    }

    func decreaseImageSize() {
        if viewMode == .waterfall {
            waterfallImageSize = max(waterfallImageSize - 24, 120)
        } else {
            requestZoom(.zoomOut)
        }
    }

    func setViewMode(_ mode: ViewerMode) {
        guard viewMode != mode else { return }
        resetPagingCoordinate()
        viewMode = mode
        navigationLoopFeedback = nil
        slideshowFeedback = nil
        if mode == .waterfall {
            stopSlideshow()
            isComparing = false
            // Another window may still be showing (and loading) a single photo
            // from the same cache; only trim detail bitmaps when none is.
            Self.activeStores = Self.activeStores.filter { $0.value.store != nil }
            let peerShowsSinglePhoto = Self.activeStores.values.contains {
                guard let store = $0.store, store !== self else { return false }
                return store.imageCache === imageCache
                    && store.viewMode == .single
                    && store.currentItem != nil
            }
            if !peerShowsSinglePhoto {
                imageCache.trimFullResolution()
            }
        } else {
            resetViewState()
            Self.activeStores = Self.activeStores.filter { $0.value.store != nil }
            let peerShowsWaterfall = Self.activeStores.values.contains {
                guard let store = $0.store, store !== self else { return false }
                return store.waterfallLoader === waterfallLoader
                    && store.viewMode == .waterfall
                    && store.currentItem != nil
            }
            if !peerShowsWaterfall {
                waterfallLoader.clearThumbnailCache()
                let loader = waterfallLoader
                Task { await loader.releaseThumbnails() }
            }
        }
    }

    func toggleViewMode() {
        setViewMode(viewMode == .single ? .waterfall : .single)
    }

    func showInSingleView(_ item: ViewerItem) {
        guard let index = items.firstIndex(of: item) else { return }
        currentIndex = index
        resetPagingCoordinate()
        viewMode = .single
        resetViewState()
    }

    func selectInWaterfall(_ item: ViewerItem) {
        guard viewMode == .waterfall, let index = items.firstIndex(of: item) else { return }
        currentIndex = index
        resetPagingCoordinate()
    }

    func navigateWaterfall(_ direction: WaterfallNavigationDirection) {
        guard viewMode == .waterfall, currentItem != nil else { return }
        waterfallNavigationCommand = WaterfallNavigationCommand(direction: direction)
    }

    func openWaterfallSelection() {
        guard let currentItem else { return }
        showInSingleView(currentItem)
    }

    func toggleShortcutReference() {
        guard currentItem != nil else { return }
        isShortcutReferenceVisible.toggle()
    }

    func toggleSlideshow() {
        if isSlideshowRunning {
            stopSlideshow()
            slideshowFeedback = SlideshowFeedback(state: .stopped)
        } else {
            startSlideshow()
            if isSlideshowRunning {
                slideshowFeedback = SlideshowFeedback(state: .started)
            }
        }
    }

    func startSlideshow() {
        guard viewMode == .single, items.count > 1 else { return }
        isSlideshowRunning = true
        isComparing = false
        slideshowTask?.cancel()
        slideshowTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3.5))
                guard !Task.isCancelled, let self, self.isSlideshowRunning else { return }
                self.next()
            }
        }
    }

    func stopSlideshow() {
        isSlideshowRunning = false
        slideshowTask?.cancel()
        slideshowTask = nil
    }

    func toggleComparison() {
        resetPagingCoordinate()
        if viewMode == .waterfall {
            setViewMode(.single)
        }
        if isComparing {
            isComparing = false
        } else if comparisonItem != nil {
            isComparing = true
            stopSlideshow()
        } else {
            presentOpenPanel(selectingComparison: true)
        }
    }

    func swapComparisonSides() {
        guard isComparing, comparisonItem != nil else { return }
        isComparisonSwapped.toggle()
    }

    func requestZoom(_ action: ZoomAction) {
        zoomCommand = ZoomCommand(action: action)
    }

    func revealInFinder() {
        guard let currentItem else { return }
        NSWorkspace.shared.activateFileViewerSelecting([currentItem.url])
    }

    private func resetPagingCoordinate() {
        pagingEpoch &+= 1
        pagingStep = 0
        pagingAnchorIndex = currentIndex
        pagingTransition = nil
        swipeController.clearImmediately()
    }

    private func resetViewState() {
        rotationQuarterTurns = 0
        zoomCommand = ZoomCommand(action: .reset)
    }

    private func replacePrimaryComparisonItem(with selected: URL) {
        let availableItems = makeItems(from: siblingImages(around: selected))
        items = availableItems
        currentIndex = availableItems.firstIndex { $0.url == selected } ?? 0
        resetPagingCoordinate()
        resetViewState()
    }

    private func dismissOpenPanel() {
        openPanel?.cancel(nil)
        openPanel = nil
    }

    private func focusViewerWindow() {
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.window else { return }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func siblingImages(around selected: URL) -> [URL] {
        let directory = selected.deletingLastPathComponent()
        let siblings = images(in: directory)
        return siblings.isEmpty ? [selected] : uniqueSorted(siblings)
    }

    private func makeItems(from urls: [URL]) -> [ViewerItem] {
        let directories = Set(urls.map { $0.deletingLastPathComponent() })
        var networkVolumes: [URL: String] = [:]
        for directory in directories {
            let volume = try? directory.resourceValues(forKeys: [.volumeIsLocalKey, .volumeURLForRemountingKey])
            if volume?.volumeIsLocal == false {
                networkVolumes[directory] = volume?.volumeURLForRemounting?.absoluteString ?? directory.path
            }
        }
        return urls.map { ViewerItem(url: $0, networkVolume: networkVolumes[$0.deletingLastPathComponent()]) }
    }

    private func images(in directory: URL) -> [URL] {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return contents.filter(isSupportedImage)
    }

    private func isSupportedImage(_ url: URL) -> Bool {
        Self.supportedExtensions.contains(url.pathExtension.lowercased())
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private func uniqueSorted(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls
            .filter { seen.insert($0.standardizedFileURL.path).inserted }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

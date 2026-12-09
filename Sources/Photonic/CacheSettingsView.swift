import SwiftUI

struct CacheSettingsView: View {
    let cache: NetworkThumbnailDiskCache
    @ObservedObject var hdrSettings: HDRDisplaySettings
    let dismiss: () -> Void

    @State private var hdrEnabled: Bool
    @State private var limitText: String
    @State private var usage: Int
    @State private var isClearing = false
    @State private var didClear = false

    init(
        cache: NetworkThumbnailDiskCache,
        hdrSettings: HDRDisplaySettings = .shared,
        dismiss: @escaping () -> Void
    ) {
        self.cache = cache
        self.hdrSettings = hdrSettings
        self.dismiss = dismiss
        _hdrEnabled = State(initialValue: hdrSettings.isPreferredEnabled)
        _limitText = State(initialValue: String(cache.limitMiB))
        _usage = State(initialValue: cache.diskUsage)
    }

    private var limit: Int? {
        guard let value = Int(limitText.trimmingCharacters(in: .whitespaces)),
              NetworkThumbnailDiskCache.limitRange.contains(value) else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Display")
                    .font(.headline)
                Toggle("Enable HDR display", isOn: $hdrEnabled)
                Text(hdrSettings.isDisplayReportingHDR
                     ? "Display HDR photos with extended brightness on supported displays."
                     : "Display HDR photos with extended brightness when supported by the display. macOS currently reports standard dynamic range; if your display supports HDR, make sure HDR is enabled in System Settings ▸ Displays.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Text("Network photo cache")
                .font(.headline)
            Text("Photonic saves waterfall thumbnails and layouts on this Mac for faster browsing.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                GridRow {
                    Text("Size limit")
                    HStack {
                        TextField("Size limit", text: $limitText)
                            .labelsHidden()
                            .accessibilityLabel("Cache size limit in mebibytes")
                            .frame(width: 90)
                        Text("MiB")
                    }
                }
                GridRow {
                    Text("Disk usage")
                    Text(ByteCountFormatter.string(fromByteCount: Int64(usage), countStyle: .binary))
                        .monospacedDigit()
                }
            }

            Text(limitText.isEmpty || limit != nil
                 ? "Enter 0 to disable disk caching. A limit below current usage clears the cache."
                 : "Enter a whole number of MiB greater than or equal to zero.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
            HStack {
                Button("Clear Cache") {
                    isClearing = true
                    Task {
                        ImageCache.shared.clear()
                        await WaterfallImageLoader.shared.clearMemory()
                        await Task.detached(priority: .userInitiated) { [cache] in cache.clear() }.value
                        usage = cache.diskUsage
                        didClear = true
                        isClearing = false
                    }
                }
                .disabled(isClearing)
                if didClear {
                    Text("Cache cleared").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", action: dismiss)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    guard let limit else { return }
                    hdrSettings.setPreferredEnabled(hdrEnabled)
                    cache.setLimitMiB(limit)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(limit == nil || isClearing)
            }
        }
        .padding(24)
        .frame(width: 440)
        .task {
            while !Task.isCancelled {
                usage = cache.diskUsage
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
    }
}

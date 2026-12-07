import SwiftUI

struct CacheSettingsView: View {
    let cache: NetworkThumbnailDiskCache
    let dismiss: () -> Void

    @State private var limitText: String
    @State private var usage: Int
    @State private var isClearing = false
    @State private var didClear = false

    init(cache: NetworkThumbnailDiskCache, dismiss: @escaping () -> Void) {
        self.cache = cache
        self.dismiss = dismiss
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

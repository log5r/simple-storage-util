import SwiftUI
import WidgetKit

@main
struct StorageCapacityWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "StorageCapacityWidget", provider: StorageWidgetProvider()) { entry in
            StorageWidgetView(entry: entry)
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("ストレージの空き容量")
        .description("このMacの起動ディスクの空き容量と使用状況を確認できます。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

#Preview("小", as: .systemSmall) {
    StorageCapacityWidget()
} timeline: {
    StorageWidgetEntry.sample(at: Date())
    StorageWidgetEntry(date: Date(), volume: nil)
}

#Preview("中", as: .systemMedium) {
    StorageCapacityWidget()
} timeline: {
    StorageWidgetEntry.sample(at: Date())
}

#Preview("大", as: .systemLarge) {
    StorageCapacityWidget()
} timeline: {
    StorageWidgetEntry.sample(at: Date())
}

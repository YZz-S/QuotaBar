import WidgetKit
import SwiftUI

@main
struct ApiUsageWidgetBundle: WidgetBundle {
    init() {
        // 小组件进程写快照时也把额度样本记入共享账本（仅写 App Group 自己的库，沙箱内合法）
        SnapshotCache.onSaved = { usages in
            UsageLedger.shared.recordSnapshots(usages)
        }
    }

    var body: some Widget {
        ApiUsageWidget()
    }
}

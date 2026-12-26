import Foundation

/// Web storage limits: 5 MB for each origin's `localStorage`, 50 MB of loaded origins kept in memory.
nonisolated enum StorageLimits {
    static let localQuotaBytes = 5 * 1024 * 1024
    static let totalBudgetBytes = 50 * 1024 * 1024
}

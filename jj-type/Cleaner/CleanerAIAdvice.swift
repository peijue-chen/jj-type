//
//  CleanerAIAdvice.swift
//  jj-type
//
//  AI advice value types: the verdict (safe / caution / keep) plus the one
//  sentence the model writes about what a scanned file is for.
//

import Foundation

nonisolated enum CleanerAdviceLevel: String {
    case safe
    case caution
    case keep

    var title: String {
        switch self {
        case .safe: return "可以清理"
        case .caution: return "慎删"
        case .keep: return "建议保留"
        }
    }

    var symbol: String {
        switch self {
        case .safe: return "checkmark.shield.fill"
        case .caution: return "exclamationmark.triangle.fill"
        case .keep: return "hand.raised.fill"
        }
    }
}

nonisolated struct CleanerAdviceInfo: Equatable {
    let level: CleanerAdviceLevel
    /// What the file is for.
    let summary: String
    /// What the user loses when it is removed.
    let impact: String
}

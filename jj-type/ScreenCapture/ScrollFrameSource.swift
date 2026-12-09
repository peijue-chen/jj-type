//
//  ScrollFrameSource.swift
//  jj-type
//
//  Region capture for scrolling screenshots: one ScreenCaptureKit filter for the
//  display under the selection, sampled repeatedly at exactly the selection
//  rect. nonisolated — capture and the per-frame pixel work must stay off the
//  main actor.
//
//  Our own windows (HUD / border / pins) are excluded from the filter, so the
//  scrolling chrome can never leak into the stitched image.
//

import AppKit
import CoreGraphics
import ScreenCaptureKit

nonisolated enum ScrollCaptureError: LocalizedError {
    case permissionDenied
    case displayMissing
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得「屏幕录制」权限，请在系统设置中授权后重启 JJType"
        case .displayMissing:
            return "找不到选区所在的显示器，请重试"
        case .captureFailed(let message):
            return "捕获选区失败：\(message)"
        }
    }
}

nonisolated final class ScrollFrameSource {
    private let filter: SCContentFilter
    private let configuration: SCStreamConfiguration

    let displayFrame: CGRect
    /// Clamped selection in AppKit global coordinates (bottom-left origin).
    let selection: CGRect
    /// Points-to-pixels ratio reported by ScreenCaptureKit (backs the fallback
    /// scale; the real one is derived from the first captured frame).
    let scale: CGFloat

    private init(filter: SCContentFilter,
                 configuration: SCStreamConfiguration,
                 displayFrame: CGRect,
                 selection: CGRect,
                 scale: CGFloat) {
        self.filter = filter
        self.configuration = configuration
        self.displayFrame = displayFrame
        self.selection = selection
        self.scale = scale
    }

    static func make(displayID: CGDirectDisplayID,
                     displayFrame: CGRect,
                     selection: CGRect) async throws -> ScrollFrameSource {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false,
                                                                          onScreenWindowsOnly: true)
        } catch {
            throw ScrollCaptureError.permissionDenied
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScrollCaptureError.displayMissing
        }

        // Never sample ourselves: the border, the HUD and pinned shots all float
        // above the scrolled app and would be stitched into every frame.
        let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display,
                                     excludingApplications: ownApps,
                                     exceptingWindows: [])
        let contentRect = filter.contentRect
        let scale = CGFloat(filter.pointPixelScale)

        // AppKit global (bottom-left) → the display's content coordinates
        // (top-left origin), matching ScreenCaptureService's crop mapping.
        let localX = selection.minX - displayFrame.minX
        let localTop = displayFrame.maxY - selection.maxY
        let sourceRect = CGRect(x: contentRect.minX + localX,
                                y: contentRect.minY + localTop,
                                width: selection.width,
                                height: selection.height)

        let configuration = SCStreamConfiguration()
        configuration.sourceRect = sourceRect
        configuration.width = max(1, Int((selection.width * scale).rounded()))
        configuration.height = max(1, Int((selection.height * scale).rounded()))
        configuration.scalesToFit = false
        configuration.showsCursor = false
        configuration.captureResolution = .best

        return ScrollFrameSource(filter: filter,
                                 configuration: configuration,
                                 displayFrame: displayFrame,
                                 selection: selection,
                                 scale: scale)
    }

    func capture() async throws -> CGImage {
        do {
            return try await SCScreenshotManager.captureImage(contentFilter: filter,
                                                              configuration: configuration)
        } catch {
            throw ScrollCaptureError.captureFailed(error.localizedDescription)
        }
    }
}

//
//  ScreenshotVisionTask.swift
//  jj-type
//
//  The two screenshot → vision actions, with their prompts and the image
//  preparation both of them share.
//
//  Image policy: the selection is downsampled to 1600 px on its longest side
//  before PNG encoding. A 5K selection would otherwise be a ~10 MB base64 body
//  (slow upload, and many compatible servers reject large payloads), while
//  1600 px is comfortably above what the models need to read a table or UI.
//

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum ScreenshotVisionTask {
    case explain
    case table

    var displayName: String {
        switch self {
        case .explain: return "AI 解释"
        case .table: return "提取表格"
        }
    }

    var systemPrompt: String {
        switch self {
        case .explain:
            // ALWAYS Simplified Chinese, whatever the screenshot's language:
            // the user reads the explanation in their own UI language, and the
            // earlier "answer in the screenshot's language" rule returned
            // English for English screens.
            return """
            You are a screen assistant. The user sends a screenshot of their \
            screen. Explain concisely what it shows and what the user is most \
            likely trying to do: identify the app or page, summarise the key \
            content (error messages word for word), and give the next concrete \
            step when there is one. Be specific, never generic.

            Answer in Simplified Chinese (简体中文) ONLY, even when the \
            screenshot is entirely in English. Keep identifiers, file paths, \
            error codes, API names and quoted UI labels in their original \
            form — never translate them.

            Plain text with short paragraphs and "-" bullets; no markdown \
            headings, no code fences, no preamble like "这张图片显示了".
            """
        case .table:
            return """
            You are a data extraction assistant. The user sends a screenshot \
            that contains a table. Reproduce that table EXACTLY as GitHub-Flavored \
            Markdown: one header row, then one row per record, in the original \
            column order. Preserve every cell verbatim — numbers, units, \
            punctuation — and never invent or merge rows. Drop decorative \
            borders. If a cell is empty, leave it empty. Output ONLY the \
            Markdown table, no explanation before or after.
            """
        }
    }

    var userPrompt: String {
        switch self {
        case .explain:
            // The instruction itself is Chinese: weaker models follow the
            // user turn far more reliably than the system prompt's language rule.
            return "解释这张截图：它是什么、关键内容是什么、我下一步该做什么。用简体中文回答。"
        case .table:
            return "把这张截图里的表格提取成 Markdown 表格。"
        }
    }
}

nonisolated enum VisionImagePreparer {
    /// Longest side kept before encoding (see the file header).
    static let maxDimension = 1600

    enum PrepareError: LocalizedError {
        case encodeFailed

        var errorDescription: String? {
            switch self {
            case .encodeFailed:
                return "无法编码截图，请重试"
            }
        }
    }

    /// Downsample (if needed) and PNG-encode, returning the data URL the
    /// OpenAI-compatible `image_url` part expects.
    static func dataURL(for image: CGImage) throws -> String {
        let scaled = downsampled(image) ?? image
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil) else {
            throw PrepareError.encodeFailed
        }
        CGImageDestinationAddImage(destination, scaled, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw PrepareError.encodeFailed
        }
        return "data:image/png;base64," + (data as Data).base64EncodedString()
    }

    /// Aspect-preserving downscale; returns nil when the image already fits
    /// (no re-encode of a 160 KB crop just to make it 10% smaller).
    private static func downsampled(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        let longest = max(width, height)
        guard longest > maxDimension else { return nil }
        let scale = Double(maxDimension) / Double(longest)
        let targetWidth = max(1, Int((Double(width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(height) * scale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil,
                                      width: targetWidth,
                                      height: targetHeight,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return context.makeImage()
    }
}

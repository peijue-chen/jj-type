//
//  VaultService.swift
//  jj-type
//
//  Thin, nonisolated wrapper around /usr/bin/hdiutil plus the folder-import
//  copy/verify step. Every function here is synchronous and blocking: callers
//  run them inside a detached task so no hdiutil call ever touches the main
//  actor. Passphrases travel over stdin only — never argv (visible in `ps`)
//  and never a log file.
//

import Foundation

nonisolated enum VaultService {

    struct ImportSummary: Equatable, Sendable {
        let fileCount: Int
        let totalBytes: Int64
    }

    private static let hdiutil = "/usr/bin/hdiutil"

    // MARK: - Create

    static func create(imageURL: URL, volumeName: String, capacityMB: Int, passphrase: String) throws {
        guard !FileManager.default.fileExists(atPath: imageURL.path) else {
            throw VaultError.alreadyExists
        }
        // NO trailing newline on stdin: hdiutil stores the bytes it reads, so a
        // newline would become part of the passphrase. `hdiutil attach` hides
        // that (it tolerates both forms), but the Finder/DiskImageMounter GUI
        // cannot type a newline — the same password then fails on a double
        // click. EOF-terminated stdin stores exactly what the user typed.
        let result = try run(["/usr/bin/hdiutil", "create",
                              "-type", "SPARSEBUNDLE",
                              "-fs", "APFS",
                              "-encryption", "AES-256",
                              "-size", "\(capacityMB)m",
                              "-volname", volumeName,
                              "-stdinpass", imageURL.path],
                             stdin: passphrase)
        guard result.status == 0 else {
            throw VaultError.commandFailed(lastLine(of: result.stderr))
        }
    }

    // MARK: - Attach / detach

    /// Mounts the image and returns the ACTUAL mount point parsed from
    /// `hdiutil -plist` — never a guessed /Volumes/<name>, which macOS renames
    /// to "<name> 1" when an earlier volume still holds the name.
    static func attach(imageURL: URL, passphrase: String) throws -> String {
        guard FileManager.default.fileExists(atPath: imageURL.path) else {
            throw VaultError.imageMissing
        }
        do {
            return try attachOnce(imageURL: imageURL, stdin: passphrase)
        } catch VaultError.wrongPassphrase {
            // Images created before the newline fix stored "<pass>\n". Typed
            // passwords can never match those in the Finder GUI, but the app
            // must keep opening them — retry once in the legacy form.
            return try attachOnce(imageURL: imageURL, stdin: passphrase + "\n")
        }
    }

    private static func attachOnce(imageURL: URL, stdin: String) throws -> String {
        let result = try run(["/usr/bin/hdiutil", "attach",
                              "-stdinpass", "-noautoopen", "-plist",
                              imageURL.path],
                             stdin: stdin)
        guard result.status == 0 else {
            let detail = lastLine(of: result.stderr)
            // hdiutil localizes this message; the exit code is the reliable
            // signal, the text only tells us "the passphrase was rejected"
            // versus "something else went wrong".
            if detail.contains("认证") || detail.lowercased().contains("authentication") {
                throw VaultError.wrongPassphrase
            }
            throw VaultError.commandFailed(detail)
        }
        guard let mountPoint = parseMountPoint(fromPlist: result.stdout) else {
            throw VaultError.commandFailed("无法解析挂载点")
        }
        return mountPoint
    }

    static func detach(mountPoint: String, force: Bool) throws {
        var arguments = ["detach", mountPoint]
        if force { arguments.append("-force") }
        let result = try run(["/usr/bin/hdiutil"] + arguments)
        guard result.status == 0 else {
            let detail = lastLine(of: result.stderr)
            let lower = detail.lowercased()
            if !force, lower.contains("busy") || detail.contains("资源忙") || detail.contains("正在使用") {
                throw VaultError.busy
            }
            throw VaultError.commandFailed(detail)
        }
    }

    /// Standardized image path → mount point for every attached image.
    /// `image-path` is exactly what we passed to `hdiutil attach`, so a vault
    /// mounted by Finder (double click) reconciles the same way.
    static func mountedMountPoints() throws -> [String: String] {
        let result = try run(["/usr/bin/hdiutil", "info", "-plist"])
        guard result.status == 0,
              let root = try? PropertyListSerialization.propertyList(from: result.stdout,
                                                                     options: [],
                                                                     format: nil) as? [String: Any],
              let images = root["images"] as? [[String: Any]] else {
            return [:]
        }
        var map: [String: String] = [:]
        for image in images {
            guard let path = image["image-path"] as? String else { continue }
            let entities = image["system-entities"] as? [[String: Any]] ?? []
            guard let mount = entities.compactMap({ $0["mount-point"] as? String }).first else { continue }
            map[URL(fileURLWithPath: path).standardizedFileURL.path] = mount
        }
        return map
    }

    /// Grows a DETACHED image. APFS volumes inside the image expand into the
    /// new space automatically on the next attach. Shrinking is deliberately
    /// unsupported (it can silently truncate data).
    static func resize(imageURL: URL, capacityMB: Int, passphrase: String) throws {
        guard FileManager.default.fileExists(atPath: imageURL.path) else {
            throw VaultError.imageMissing
        }
        func attempt(_ stdin: String) throws {
            let result = try run(["/usr/bin/hdiutil", "resize",
                                  "-size", "\(capacityMB)m",
                                  "-stdinpass", imageURL.path],
                                 stdin: stdin)
            guard result.status == 0 else {
                let detail = lastLine(of: result.stderr)
                if detail.contains("认证") || detail.lowercased().contains("authentication") {
                    throw VaultError.wrongPassphrase
                }
                throw VaultError.commandFailed(detail)
            }
        }
        do {
            try attempt(passphrase)
        } catch VaultError.wrongPassphrase {
            try attempt(passphrase + "\n")
        }
    }

    /// Renames the volume LABEL of an attached image (best effort — the label
    /// only drives the /Volumes folder name). diskutil lives in sbin.
    static func renameVolume(mountPoint: String, to newName: String) -> Bool {
        guard let result = try? run(["/usr/sbin/diskutil", "rename", mountPoint, newName]) else {
            return false
        }
        return result.status == 0
    }

    /// Moves the .sparsebundle to `destination`. The caller must guarantee the
    /// image is detached and that `destination` does not exist.
    static func moveImage(from source: URL, to destination: URL) throws {
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            throw VaultError.copyFailed(error.localizedDescription)
        }
    }

    /// Moves the .sparsebundle to the Trash. A missing image is not an error —
    /// the record can still be dropped. Must not be called while mounted.
    static func trashImage(at url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            var trashed: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
        } catch {
            throw VaultError.commandFailed(error.localizedDescription)
        }
    }

    /// Total capacity (MB) of the volume mounted at `mountPoint`. Works without
    /// asking hdiutil anything: encrypted images reject `imageinfo`.
    static func volumeCapacityMB(mountPoint: String) -> Int? {
        let url = URL(fileURLWithPath: mountPoint, isDirectory: true)
        guard let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey]),
              let bytes = values.volumeTotalCapacity else { return nil }
        return max(1, bytes / (1024 * 1024))
    }

    /// System-generated entries every mounted volume carries. A fresh volume
    /// already has its own copies, so they are neither copied nor compared —
    /// their contents legitimately differ between two volumes.
    static let volumeMetadataEntries: Set<String> = [
        ".fseventsd", ".Spotlight-V100", ".Trashes", ".TemporaryItems",
        ".DocumentRevisions-V100", ".vol", "lost+found",
    ]

    /// Changes the passphrase by RECREATING the image: `hdiutil chpass` fails on
    /// APFS images, and the APFS volume inside has no crypto users (encryption
    /// is container-level), so `diskutil apfs changePassphrase` is unusable.
    /// The old image is attached, a fresh image is created next to it with the
    /// new passphrase, contents are copied + verified, then the bundles are
    /// swapped. Returns the capacity (MB) the new image was created with.
    static func changePassphrase(imageURL: URL,
                                 volumeName: String,
                                 oldPassphrase: String,
                                 newPassphrase: String,
                                 requestedCapacityMB: Int? = nil) throws -> Int {
        guard FileManager.default.fileExists(atPath: imageURL.path) else {
            throw VaultError.imageMissing
        }
        let fm = FileManager.default
        let oldMount = try attach(imageURL: imageURL, passphrase: oldPassphrase)
        var oldAttached = true
        func detachOld() {
            guard oldAttached else { return }
            oldAttached = false
            try? detach(mountPoint: oldMount, force: false)
        }

        let tmpURL = imageURL.deletingLastPathComponent()
            .appendingPathComponent(imageURL.deletingPathExtension().lastPathComponent
                                    + ".change-tmp.sparsebundle")
        // Leftover from an interrupted earlier attempt is ours to clear.
        if fm.fileExists(atPath: tmpURL.path) {
            try? fm.removeItem(at: tmpURL)
        }
        let capacityMB = max(volumeCapacityMB(mountPoint: oldMount) ?? 10240,
                             requestedCapacityMB ?? 0)

        var newMount: String?
        func cleanupTemp() {
            if let mount = newMount {
                try? detach(mountPoint: mount, force: true)
                newMount = nil
            }
            detachOld()
            try? fm.removeItem(at: tmpURL)
        }

        do {
            try create(imageURL: tmpURL, volumeName: volumeName,
                       capacityMB: capacityMB, passphrase: newPassphrase)
            let mount = try attach(imageURL: tmpURL, passphrase: newPassphrase)
            newMount = mount

            let oldRoot = URL(fileURLWithPath: oldMount, isDirectory: true)
            let newRoot = URL(fileURLWithPath: mount, isDirectory: true)
            for child in try fm.contentsOfDirectory(at: oldRoot, includingPropertiesForKeys: nil) {
                guard !volumeMetadataEntries.contains(child.lastPathComponent) else { continue }
                let destination = newRoot.appendingPathComponent(child.lastPathComponent)
                guard !fm.fileExists(atPath: destination.path) else {
                    throw VaultError.alreadyExists
                }
                try fm.copyItem(at: child, to: destination)
            }
            guard try stats(of: oldRoot, skipping: volumeMetadataEntries)
                    == stats(of: newRoot, skipping: volumeMetadataEntries) else {
                throw VaultError.verificationFailed
            }

            try detach(mountPoint: mount, force: false)
            newMount = nil
            detachOld()

            // Swap: park the old bundle in the Trash (reversible), then move the
            // new one into place; a failed move puts the old one back.
            var trashedURL: NSURL?
            do {
                try fm.trashItem(at: imageURL, resultingItemURL: &trashedURL)
            } catch {
                throw VaultError.copyFailed("无法替换原保险箱文件：\(error.localizedDescription)")
            }
            do {
                try fm.moveItem(at: tmpURL, to: imageURL)
            } catch {
                if let trashedURL {
                    try? fm.moveItem(at: trashedURL as URL, to: imageURL)
                }
                throw VaultError.copyFailed("无法放入新保险箱文件：\(error.localizedDescription)")
            }
            return capacityMB
        } catch {
            cleanupTemp()
            throw error
        }
    }


    /// Copies `source` into the mounted vault and verifies the copy by file
    /// count and total size before reporting success. The ORIGINAL folder is
    /// never touched here — the caller asks before moving it to the Trash.
    static func importFolder(_ source: URL, into mountPoint: String) throws -> ImportSummary {
        let fm = FileManager.default
        let target = URL(fileURLWithPath: mountPoint, isDirectory: true)
            .appendingPathComponent(source.lastPathComponent)
        let sourcePath = source.standardizedFileURL.path
        let targetPath = target.standardizedFileURL.path
        guard sourcePath != targetPath,
              !targetPath.hasPrefix(sourcePath + "/"),
              !sourcePath.hasPrefix(targetPath + "/") else {
            throw VaultError.copyFailed("不能把文件夹复制到它自身内部")
        }
        guard !fm.fileExists(atPath: targetPath) else {
            throw VaultError.alreadyExists
        }

        do {
            try fm.copyItem(at: source, to: target)
        } catch {
            // Only ever remove the partial copy WE created.
            try? fm.removeItem(at: target)
            let detail = error.localizedDescription
            if detail.localizedCaseInsensitiveContains("no space") {
                throw VaultError.copyFailed("保险箱容量不足")
            }
            throw VaultError.copyFailed(detail)
        }

        do {
            let sourceStats = try stats(of: source)
            let targetStats = try stats(of: target)
            guard sourceStats == targetStats else {
                throw VaultError.verificationFailed
            }
            return targetStats
        } catch {
            // Never leave a half-verified copy inside the vault.
            try? fm.removeItem(at: target)
            throw error
        }
    }

    // MARK: - Helpers

    private static func parseMountPoint(fromPlist data: Data) -> String? {
        guard let root = try? PropertyListSerialization.propertyList(from: data,
                                                                     options: [],
                                                                     format: nil) as? [String: Any],
              let entities = root["system-entities"] as? [[String: Any]] else {
            return nil
        }
        for entity in entities {
            if let mount = entity["mount-point"] as? String, !mount.isEmpty {
                return mount
            }
        }
        return nil
    }

    private static func stats(of url: URL, skipping topLevelNames: Set<String> = []) throws -> ImportSummary {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: url,
                                                              includingPropertiesForKeys: Array(keys))
        else {
            throw VaultError.copyFailed("无法读取目录")
        }
        var files = 0
        var bytes: Int64 = 0
        for case let child as URL in enumerator {
            if !topLevelNames.isEmpty {
                let relative = child.path.hasPrefix(url.path + "/")
                    ? String(child.path.dropFirst(url.path.count + 1)) : child.path
                if let first = relative.split(separator: "/").first.map(String.init),
                   topLevelNames.contains(first) {
                    continue
                }
            }
            guard let values = try? child.resourceValues(forKeys: keys) else { continue }
            if values.isRegularFile == true {
                files += 1
                bytes += Int64(values.fileSize ?? 0)
            }
        }
        return ImportSummary(fileCount: files, totalBytes: bytes)
    }

    private static func run(_ command: [String], stdin: String? = nil) throws -> (status: Int32,
                                                                                 stdout: Data,
                                                                                 stderr: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        if let stdin {
            let inPipe = Pipe()
            process.standardInput = inPipe
            try process.run()
            try? inPipe.fileHandleForWriting.write(contentsOf: Data(stdin.utf8))
            try? inPipe.fileHandleForWriting.close()
        } else {
            process.standardInput = FileHandle.nullDevice
            try process.run()
        }

        // hdiutil output is tiny (a plist or one error line), well under the
        // pipe buffer, so sequential reads cannot deadlock.
        let out = outPipe.fileHandleForReading.readDataToEndOfFile()
        let err = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, out, err)
    }

    static func lastLine(of data: Data) -> String {
        let text = String(data: data, encoding: .utf8) ?? ""
        let line = text
            .split(whereSeparator: \.isNewline)
            .last
            .map(String.init) ?? ""
        return line.isEmpty ? "未知错误" : line
    }
}

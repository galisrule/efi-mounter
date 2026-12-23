// EFI Mounter, version 13 - a small menu-bar front end for the efimount script.
//
// What it does:
//   * lists the EFI partitions on this Mac, says which operating system each
//     one belongs to, and shows whether it is mounted
//   * asks you to confirm the device and mode before every mount
//   * runs the bundled efimount script (which uses the old kernel FAT driver,
//     because diskutil's FSKit path hangs on this macOS 27 install)
//   * opens a mounted EFI in its own new Finder window
//
// What it never does: format, erase, or write files on any partition. It never
// sees your password; the system password prompt handles that.

import IOKit
import Security
import DiskArbitration
import Carbon.HIToolbox
import AppKit
import Foundation
import UserNotifications

let espGUID = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
let diskutilPath = "/usr/sbin/diskutil"
// Finds a Python 3 on this Mac (python.org, Homebrew, or the Command Line Tools one).
func findPython() -> String {
    let fm = FileManager.default
    let candidates = ["/usr/local/bin/python3",
                      "/opt/homebrew/bin/python3",
                      "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
                      "/usr/bin/python3"]
    for c in candidates where fm.isExecutableFile(atPath: c) {
        if c == "/usr/bin/python3" {
            // On a Mac without developer tools this is only a stub that opens an install window.
            let real = fm.fileExists(atPath: "/Library/Developer/CommandLineTools/usr/bin/python3")
                || fm.fileExists(atPath: "/Applications/Xcode.app/Contents/Developer/usr/bin/python3")
            if !real { continue }
        }
        return c
    }
    return "/usr/local/bin/python3"
}
let pythonPath = findPython()
let privilegedScriptPath = "/usr/local/libexec/efimount"

struct EFIPart {
    let ident: String
    let size: Int
    let parent: String
    let mountPoint: String
}

func isValidIdent(_ s: String) -> Bool {
    return s.range(of: "^disk[0-9]+s[0-9]+$", options: .regularExpression) != nil
}

func wholeDisk(of ident: String) -> String {
    return ident.replacingOccurrences(of: "s[0-9]+$", with: "", options: .regularExpression)
}

func human(_ n: Int) -> String {
    let d = Double(n)
    if d < 1e9 { return String(format: "%.1f MB", d / 1e6) }
    return String(format: "%.1f GB", d / 1e9)
}

func shellQuote(_ s: String) -> String {
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func appleScriptQuote(_ s: String) -> String {
    let e = s.replacingOccurrences(of: "\\", with: "\\\\")
             .replacingOccurrences(of: "\"", with: "\\\"")
    return "\"" + e + "\""
}

func runProcess(_ path: String, _ args: [String]) -> (code: Int32, out: Data, err: Data) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let outPipe = Pipe()
    let errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    do {
        try p.run()
    } catch {
        return (127, Data(), Data("\(error)".utf8))
    }
    let o = outPipe.fileHandleForReading.readDataToEndOfFile()
    let e = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, o, e)
}

func diskutilPlist(_ args: [String]) -> [String: Any]? {
    let r = runProcess(diskutilPath, args)
    if r.code != 0 { return nil }
    let obj = try? PropertyListSerialization.propertyList(from: r.out, options: [], format: nil)
    return obj as? [String: Any]
}

func physicalDisks() -> [[String: Any]] {
    guard let d = diskutilPlist(["list", "-plist", "physical"]),
          let disks = d["AllDisksAndPartitions"] as? [[String: Any]] else {
        return []
    }
    return disks
}

// Mounted disk images (DMG, ISO) that carry a real partition map. Plain APFS containers are left out.
func imageDisks() -> [[String: Any]] {
    guard let d = diskutilPlist(["list", "-plist"]),
          let disks = d["AllDisksAndPartitions"] as? [[String: Any]] else { return [] }
    var out: [[String: Any]] = []
    for disk in disks {
        let content = disk["Content"] as? String ?? ""
        if !content.hasSuffix("partition_scheme") { continue }
        let id = disk["DeviceIdentifier"] as? String ?? ""
        if id.isEmpty { continue }
        if let info = diskutilPlist(["info", "-plist", id]), (info["BusProtocol"] as? String) == "Disk Image" {
            out.append(disk)
        }
    }
    return out
}

func efiPartitions() -> [EFIPart] {
    return efiPartitions(from: physicalDisks())
}

func efiPartitions(from disks: [[String: Any]]) -> [EFIPart] {
    var rows: [EFIPart] = []
    for disk in disks {
        let parent = disk["DeviceIdentifier"] as? String ?? ""
        let parts = disk["Partitions"] as? [[String: Any]] ?? []
        for part in parts {
            let content = part["Content"] as? String ?? ""
            if content == "EFI" || content == espGUID {
                rows.append(EFIPart(
                    ident: part["DeviceIdentifier"] as? String ?? "",
                    size: part["Size"] as? Int ?? 0,
                    parent: parent,
                    mountPoint: part["MountPoint"] as? String ?? ""))
            }
        }
    }
    return rows
}

// Which operating systems live on each physical drive, by drive name (disk4).
func osLabels() -> [String: String] {
    var byDisk: [String: [String]] = [:]
    if let apfs = diskutilPlist(["apfs", "list", "-plist"]),
       let containers = apfs["Containers"] as? [[String: Any]] {
        for c in containers {
            let stores = c["PhysicalStores"] as? [[String: Any]] ?? []
            let vols = c["Volumes"] as? [[String: Any]] ?? []
            var names: [String] = []
            for v in vols {
                let roles = v["Roles"] as? [String] ?? []
                let name = v["Name"] as? String ?? ""
                if name.isEmpty { continue }
                if roles.contains("System") || roles.contains("Backup") || roles.isEmpty { names.append(name) }
            }
            for s in stores {
                if let id = s["DeviceIdentifier"] as? String {
                    byDisk[wholeDisk(of: id), default: []].append(contentsOf: names)
                }
            }
        }
    }
    for disk in physicalDisks() {
        let parent = disk["DeviceIdentifier"] as? String ?? ""
        let parts = disk["Partitions"] as? [[String: Any]] ?? []
        for part in parts {
            let content = part["Content"] as? String ?? ""
            let size = part["Size"] as? Int ?? 0
            let name = part["VolumeName"] as? String ?? ""
            let skip = ["EFI", espGUID, "Apple_APFS", "Apple_APFS_Recovery", "Apple_APFS_ISC", "Apple_Boot"]
            if !name.isEmpty && size > 1_000_000_000 && !skip.contains(content) {
                byDisk[parent, default: []].append(name)
            } else if (content == "Microsoft Basic Data" || content == "Linux Filesystem") && size > 20_000_000_000 {
                byDisk[parent, default: []].append(content)
            }
        }
    }
    var out: [String: String] = [:]
    for (disk, names) in byDisk {
        var seen: [String] = []
        for n in names where !seen.contains(n) { seen.append(n) }
        out[disk] = seen.joined(separator: " + ")
    }
    return out
}

// MARK: - Icons (drawn in code, so nothing depends on system icon files)

func drawDriveGlyph(_ r: NSRect, color: NSColor) {
    color.setStroke()
    color.setFill()
    let w = r.width
    let h = r.height
    let body = NSRect(x: r.minX + w * 0.08, y: r.minY + h * 0.22, width: w * 0.84, height: h * 0.52)
    let path = NSBezierPath(roundedRect: body, xRadius: h * 0.10, yRadius: h * 0.10)
    path.lineWidth = max(1.3, h * 0.075)
    path.stroke()
    let line = NSBezierPath()
    line.lineWidth = path.lineWidth
    line.move(to: NSPoint(x: body.minX + w * 0.07, y: body.minY + body.height * 0.38))
    line.line(to: NSPoint(x: body.maxX - w * 0.07, y: body.minY + body.height * 0.38))
    line.stroke()
    let d = max(2.0, w * 0.10)
    let led = NSBezierPath(ovalIn: NSRect(x: body.maxX - w * 0.07 - d, y: body.minY + body.height * 0.58, width: d, height: d))
    led.fill()
}

func menuBarImage() -> NSImage {
    let img = NSImage(size: NSSize(width: 22, height: 16), flipped: false) { rect in
        drawDriveGlyph(rect, color: NSColor.black)
        return true
    }
    img.isTemplate = true
    return img
}

// The app's own colour icon, trimmed to the drive, for the menu bar.
func menuBarColorImage() -> NSImage? {
    // Read the icon file inside the app directly, so macOS cannot add its own backing plate.
    var raw: NSImage? = nil
    if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") {
        raw = NSImage(contentsOf: url)
    }
    guard let icon = raw ?? NSApp.applicationIconImage else { return nil }
    let img = NSImage(size: NSSize(width: 20, height: 19), flipped: false) { rect in
        let s = icon.size
        let src = NSRect(x: s.width * 0.04, y: s.height * 0.065, width: s.width * 0.92, height: s.height * 0.875)
        icon.draw(in: rect, from: src, operation: .sourceOver, fraction: 1.0)
        return true
    }
    img.isTemplate = false
    return img
}

func writeIconPNG(_ path: String, pixels: Int) {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    let s = CGFloat(pixels)
    let full = NSRect(x: 0, y: 0, width: s, height: s)
    let bg = NSBezierPath(roundedRect: full.insetBy(dx: s * 0.06, dy: s * 0.06), xRadius: s * 0.22, yRadius: s * 0.22)
    NSColor(calibratedRed: 0.16, green: 0.20, blue: 0.28, alpha: 1.0).setFill()
    bg.fill()
    drawDriveGlyph(full.insetBy(dx: s * 0.20, dy: s * 0.20), color: NSColor.white)
    NSGraphicsContext.restoreGraphicsState()
    if let data = rep.representation(using: .png, properties: [:]) {
        try? data.write(to: URL(fileURLWithPath: path))
    }
}

func makeIconSet(_ dir: String) {
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let sizes: [(String, Int)] = [
        ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
    ]
    for (name, px) in sizes {
        writeIconPNG(dir + "/" + name, pixels: px)
    }
}


// MARK: - Other APFS volumes (Preboot, Recovery, VM, Update, ...)

struct APFSVol {
    let ident: String
    let name: String
    let roles: [String]
    let container: String
    let osName: String
    let mountPoint: String
}

// Reads `mount` and maps volume ids (disk9s2) to where they are mounted.
func mountTable() -> [String: String] {
    let r = runProcess("/sbin/mount", [])
    let text = String(decoding: r.out, as: UTF8.self)
    var map: [String: String] = [:]
    for sub in text.split(separator: "\n") {
        let line = String(sub)
        guard line.hasPrefix("/dev/"),
              let r1 = line.range(of: " on "),
              let r2 = line.range(of: " (", options: .backwards),
              r1.upperBound <= r2.lowerBound else { continue }
        let dev = String(line[line.index(line.startIndex, offsetBy: 5)..<r1.lowerBound])
        let mp = String(line[r1.upperBound..<r2.lowerBound])
        // a sealed system volume shows as disk9s1s1; its volume is disk9s1
        let base = dev.replacingOccurrences(of: "^(disk[0-9]+s[0-9]+)s[0-9]+$", with: "$1", options: .regularExpression)
        if map[base] == nil { map[base] = mp }
    }
    return map
}

func apfsVolumes() -> [APFSVol] {
    guard let apfs = diskutilPlist(["apfs", "list", "-plist"]),
          let containers = apfs["Containers"] as? [[String: Any]] else { return [] }
    let mounts = mountTable()
    var out: [APFSVol] = []
    for c in containers {
        let cid = c["ContainerReference"] as? String ?? ""
        let vols = c["Volumes"] as? [[String: Any]] ?? []
        var osName = ""
        for v in vols {
            let roles = v["Roles"] as? [String] ?? []
            if roles.contains("System") { osName = v["Name"] as? String ?? "" }
        }
        if osName.isEmpty { osName = (vols.first?["Name"] as? String) ?? cid }
        for v in vols {
            let id = v["DeviceIdentifier"] as? String ?? ""
            if !isValidIdent(id) { continue }
            out.append(APFSVol(ident: id,
                               name: v["Name"] as? String ?? id,
                               roles: v["Roles"] as? [String] ?? [],
                               container: cid,
                               osName: osName,
                               mountPoint: mounts[id] ?? ""))
        }
    }
    return out
}

// Volumes the running system itself depends on must never be unmounted from here.
func isProtectedMount(_ mp: String) -> Bool {
    if mp == "/" { return true }
    for p in ["/System/", "/private/", "/usr/", "/Library/"] where mp.hasPrefix(p) { return true }
    return false
}

// Runs a program, collects its output, and stops waiting after `seconds`.
func runProcessTimeout(_ path: String, _ args: [String], seconds: Double) -> (code: Int32, text: String, timedOut: Bool) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    let lock = NSLock()
    var buf = Data()
    pipe.fileHandleForReading.readabilityHandler = { h in
        let d = h.availableData
        lock.lock()
        if d.isEmpty { h.readabilityHandler = nil } else { buf.append(d) }
        lock.unlock()
    }
    let sem = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in sem.signal() }
    do {
        try p.run()
    } catch {
        pipe.fileHandleForReading.readabilityHandler = nil
        return (127, "\(error)", false)
    }
    let waited = sem.wait(timeout: .now() + seconds)
    if waited == .timedOut {
        p.terminate()
        pipe.fileHandleForReading.readabilityHandler = nil
        return (-1, "", true)
    }
    usleep(150_000)
    pipe.fileHandleForReading.readabilityHandler = nil
    lock.lock()
    let text = String(decoding: buf, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    lock.unlock()
    return (p.terminationStatus, text, false)
}

// MARK: - Start at login (a per-user launch agent file; no password needed)

func launchAgentURL() -> URL {
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/local.efimounter27.plist")
}

func launchAgentExists() -> Bool {
    return FileManager.default.fileExists(atPath: launchAgentURL().path)
}


// MARK: - "msdos extension off" fix (edits the file-system extension list, then locks it)

let msdosModule = "com.apple.fskit.msdos"

func fskitListURL() -> URL {
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Group Containers/group.com.apple.fskit.settings/enabledModules.plist")
}

func fskitBackupURL() -> URL {
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/EFI Mounter 27/enabledModules.original.plist")
}

func readModuleList(_ url: URL) -> [String]? {
    guard let d = try? Data(contentsOf: url),
          let obj = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil),
          let arr = obj as? [String] else { return nil }
    return arr
}

// "On" means the list exists and no longer contains msdos.
func msdosFixIsOn() -> Bool {
    guard let l = readModuleList(fskitListURL()) else { return false }
    return !l.contains(msdosModule)
}

func setMsdosFix(_ on: Bool) throws {
    let fm = FileManager.default
    let url = fskitListURL()
    let path = url.path
    if let a = try? fm.attributesOfItem(atPath: path), (a[.immutable] as? Bool) == true {
        try fm.setAttributes([.immutable: false], ofItemAtPath: path)   // unlock
    }
    let original = try Data(contentsOf: url)
    let isBinary = original.starts(with: Array("bplist".utf8))
    var list = readModuleList(url) ?? []
    let bak = fskitBackupURL()
    if on {
        if !fm.fileExists(atPath: bak.path) && list.contains(msdosModule) {
            try fm.createDirectory(at: bak.deletingLastPathComponent(), withIntermediateDirectories: true)
            try original.write(to: bak)
        }
        list.removeAll { $0 == msdosModule }
    } else if !list.contains(msdosModule) {
        var pos = list.count
        if let saved = readModuleList(bak), let idx = saved.firstIndex(of: msdosModule) {
            pos = min(idx, list.count)
        }
        list.insert(msdosModule, at: pos)
    }
    let data = try PropertyListSerialization.data(fromPropertyList: list,
                                                  format: isBinary ? .binary : .xml, options: 0)
    try data.write(to: url, options: .atomic)
    if on { try fm.setAttributes([.immutable: true], ofItemAtPath: path) }   // lock
}


// MARK: - Settings (kept in this app's own preferences)

enum Prefs {
    static func get(_ key: String, _ def: Bool) -> Bool {
        let d = UserDefaults.standard
        return d.object(forKey: key) == nil ? def : d.bool(forKey: key)
    }
    static func set(_ key: String, _ value: Bool) {
        UserDefaults.standard.set(value, forKey: key)
    }
    static var showInternal: Bool { return get("showInternal", true) }
    static var showExternal: Bool { return get("showExternal", true) }
    static var notifications: Bool { return get("notifications", true) }
    static var openFinder: Bool { return get("openFinder", true) }
    static var openConfig: Bool { return get("openConfig", true) }
    static var readOnlyDefault: Bool { return get("readOnlyDefault", false) }
    static var showRemovable: Bool { return get("showRemovable", true) }
    static var showDiskImages: Bool { return get("showDiskImages", true) }
    static var openOnNotificationClick: Bool { return get("openOnNotifClick", true) }
    static var hotkey: Bool { return get("hotkey", false) }
    static var diskSpace: Bool { return get("diskSpace", false) }
    static var smart: Bool { return get("smart", false) }
    static var launchMode: String { return UserDefaults.standard.string(forKey: "launchMode") ?? "menubar" }
    static var windowMode: Bool { return launchMode == "window" }
    static var appearance: String { return UserDefaults.standard.string(forKey: "appearance") ?? "system" }
    static var useKeychain: Bool { return get("useKeychain", true) }
    static var autoMountDisks: [String: String] {
        get { return UserDefaults.standard.dictionary(forKey: "autoMountDisks") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "autoMountDisks") }
    }
}

func appDelegate() -> AppDelegate? {
    return NSApp.delegate as? AppDelegate
}

// MARK: - Notifications

func postNotification(_ title: String, _ body: String, path: String?) {
    if !Prefs.notifications { return }
    let center = UNUserNotificationCenter.current()
    center.requestAuthorization(options: [.alert]) { granted, _ in
        if !granted { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        if let p = path { c.userInfo = ["path": p] }
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}

// MARK: - Bootloader detection and config.plist

func bootloaderName(_ mountPoint: String) -> String? {
    guard let items = try? FileManager.default.contentsOfDirectory(atPath: mountPoint + "/EFI") else { return nil }
    let low = items.map { $0.lowercased() }
    if low.contains("oc") { return "OpenCore" }
    if low.contains("clover") { return "Clover" }
    return nil
}

func findConfigPlist(_ mountPoint: String) -> String? {
    let fm = FileManager.default
    for dir in ["EFI/OC", "EFI/CLOVER"] {
        let base = mountPoint + "/" + dir
        guard let items = try? fm.contentsOfDirectory(atPath: base) else { continue }
        if let f = items.first(where: { $0.lowercased() == "config.plist" }) {
            return base + "/" + f
        }
    }
    return nil
}

// MARK: - Drive cards for the main window

struct DriveCard {
    let disk: String
    let media: String
    let size: Int
    let isInternal: Bool
    let isRemovable: Bool
    let isImage: Bool
    let isBoot: Bool
    let systems: String
    let kinds: [String]
    let efi: EFIPart?
    let diskUUID: String?
    let smart: String?
    let spaceUsed: Int64?
    let spaceTotal: Int64?
}

// The physical drive that holds the system you are running right now.
func bootDiskId() -> String? {
    guard let apfs = diskutilPlist(["apfs", "list", "-plist"]),
          let containers = apfs["Containers"] as? [[String: Any]] else { return nil }
    let mounts = mountTable()
    for c in containers {
        let vols = c["Volumes"] as? [[String: Any]] ?? []
        for v in vols {
            let id = v["DeviceIdentifier"] as? String ?? ""
            if mounts[id] == "/" {
                let stores = c["PhysicalStores"] as? [[String: Any]] ?? []
                if let s = stores.first?["DeviceIdentifier"] as? String { return wholeDisk(of: s) }
            }
        }
    }
    return nil
}

// Used and total space per physical drive, from the mounted volumes on it.
func diskSpaceMap(_ disks: [[String: Any]]) -> [String: (used: Int64, total: Int64)] {
    var map: [String: (used: Int64, total: Int64)] = [:]
    if let apfs = diskutilPlist(["apfs", "list", "-plist"]),
       let containers = apfs["Containers"] as? [[String: Any]] {
        for c in containers {
            let ceiling = Int64(c["CapacityCeiling"] as? Int ?? 0)
            let free = Int64(c["CapacityFree"] as? Int ?? 0)
            if ceiling <= 0 { continue }
            let stores = c["PhysicalStores"] as? [[String: Any]] ?? []
            if let sid = stores.first?["DeviceIdentifier"] as? String {
                let w = wholeDisk(of: sid)
                let old = map[w] ?? (used: 0, total: 0)
                map[w] = (used: old.used + (ceiling - free), total: old.total + ceiling)
            }
        }
    }
    let fm = FileManager.default
    for disk in disks {
        let id = disk["DeviceIdentifier"] as? String ?? ""
        let parts = disk["Partitions"] as? [[String: Any]] ?? []
        for p in parts {
            let content = p["Content"] as? String ?? ""
            let mp = p["MountPoint"] as? String ?? ""
            if mp.isEmpty || content == "EFI" || content == espGUID || content.hasPrefix("Apple_APFS") { continue }
            guard let attrs = try? fm.attributesOfFileSystem(forPath: mp),
                  let total = (attrs[.systemSize] as? NSNumber)?.int64Value,
                  let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value, total > 0 else { continue }
            let old = map[id] ?? (used: 0, total: 0)
            map[id] = (used: old.used + (total - free), total: old.total + total)
        }
    }
    return map
}

func driveCards() -> [DriveCard] {
    var sources: [(disk: [String: Any], isImage: Bool)] = physicalDisks().map { (disk: $0, isImage: false) }
    if Prefs.showDiskImages {
        sources += imageDisks().map { (disk: $0, isImage: true) }
    }
    let allDisks = sources.map { $0.disk }
    let efis = efiPartitions(from: allDisks)
    let os = osLabels()
    let boot = bootDiskId()
    let space: [String: (used: Int64, total: Int64)] = Prefs.diskSpace ? diskSpaceMap(allDisks) : [:]
    var cards: [DriveCard] = []
    for src in sources {
        let disk = src.disk
        let id = disk["DeviceIdentifier"] as? String ?? ""
        if id.isEmpty { continue }
        let parts = disk["Partitions"] as? [[String: Any]] ?? []
        var kinds: [String] = []
        for p in parts {
            let content = p["Content"] as? String ?? ""
            let size = p["Size"] as? Int ?? 0
            var k = ""
            if (content.hasPrefix("Apple_APFS") && content != "Apple_APFS_Recovery") || content == "Apple_HFS" {
                k = "macOS"
            } else if content.hasPrefix("Linux") {
                k = "Linux"
            } else if content == "Microsoft Basic Data" || content == "Windows_NTFS" || content == "ExFAT" {
                let pid = p["DeviceIdentifier"] as? String ?? ""
                let pinfo: [String: Any] = pid.isEmpty ? [:] : (diskutilPlist(["info", "-plist", pid]) ?? [:])
                let fs = (pinfo["FilesystemType"] as? String ?? "").lowercased()
                if fs == "exfat" || content == "ExFAT" {
                    k = "ExFAT"
                } else if content == "Microsoft Basic Data" && size > 20_000_000_000 {
                    k = "Windows"
                }
            }
            if !k.isEmpty && !kinds.contains(k) { kinds.append(k) }
        }
        let info = diskutilPlist(["info", "-plist", id]) ?? [:]
        let media = info["MediaName"] as? String ?? id
        let isInternal = info["Internal"] as? Bool ?? true
        let isRemovable = (info["RemovableMedia"] as? Bool ?? false) || (info["Removable"] as? Bool ?? false)
        var smart: String? = nil
        if Prefs.smart && !src.isImage { smart = info["SMARTStatus"] as? String }
        let sp = space[id]
        cards.append(DriveCard(disk: id,
                               media: media,
                               size: disk["Size"] as? Int ?? 0,
                               isInternal: isInternal,
                               isRemovable: isRemovable,
                               isImage: src.isImage,
                               isBoot: id == boot,
                               systems: os[id] ?? "",
                               kinds: kinds,
                               efi: efis.first(where: { $0.parent == id }),
                               diskUUID: info["DiskUUID"] as? String,
                               smart: smart,
                               spaceUsed: sp?.used,
                               spaceTotal: sp?.total))
    }
    return cards
}

func makeTag(_ text: String, _ color: NSColor) -> NSTextField {
    let t = NSTextField(labelWithString: " \(text) ")
    t.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
    t.textColor = color
    t.wantsLayer = true
    t.layer?.backgroundColor = color.withAlphaComponent(0.16).cgColor
    t.layer?.cornerRadius = 4
    return t
}

final class FlippedView: NSView {
    override var isFlipped: Bool { return true }
}

// MARK: - Start at login, used by the Settings window

func setLaunchAtLogin(_ on: Bool) throws {
    let url = launchAgentURL()
    if !on {
        if launchAgentExists() { try FileManager.default.removeItem(at: url) }
        return
    }
    guard let exe = Bundle.main.executablePath else {
        throw NSError(domain: "EFIMounter", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "The app could not find its own location."])
    }
    let plist: [String: Any] = [
        "Label": "local.efimounter27",
        "ProgramArguments": [exe],
        "RunAtLoad": true,
        "LimitLoadToSessionType": "Aqua"
    ]
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: url, options: .atomic)
}

// If the app was renamed or moved, point an existing login item at the new location.
func refreshLaunchAgentPath() {
    guard launchAgentExists(), let exe = Bundle.main.executablePath else { return }
    let url = launchAgentURL()
    guard let d = try? Data(contentsOf: url),
          let obj = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil),
          let dict = obj as? [String: Any],
          let args = dict["ProgramArguments"] as? [String] else { return }
    if args.first != exe { try? setLaunchAtLogin(true) }
}

func hwModel() -> String {
    var size = 0
    _ = sysctlbyname("hw.model", nil, &size, nil, 0)
    if size == 0 { return "unknown" }
    var buf = [CChar](repeating: 0, count: size)
    _ = sysctlbyname("hw.model", &buf, &size, nil, 0)
    return String(cString: buf)
}

func openCoreVersion() -> String {
    let r = runProcess("/usr/sbin/nvram", ["4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102:opencore-version"])
    if r.code != 0 { return "not detected" }
    let text = String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    if let tab = text.lastIndex(of: "\t") {
        return String(text[text.index(after: tab)...])
    }
    return text.isEmpty ? "not detected" : text
}


// Reads the Mac's serial number from the system registry. It is only held in memory for the About
// page, shown on click, and never written to a file, a log or a notification.
func serialNumber() -> String? {
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
    if svc == 0 { return nil }
    defer { IOObjectRelease(svc) }
    guard let cf = IORegistryEntryCreateCFProperty(svc, "IOPlatformSerialNumber" as CFString, kCFAllocatorDefault, 0) else { return nil }
    return cf.takeRetainedValue() as? String
}

final class ClickLabel: NSTextField {
    var onClick: (() -> Void)?
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

// MARK: - "About this Mac" style information

func sysctlString(_ name: String) -> String {
    var size = 0
    _ = sysctlbyname(name, nil, &size, nil, 0)
    if size == 0 { return "" }
    var buf = [CChar](repeating: 0, count: size)
    _ = sysctlbyname(name, &buf, &size, nil, 0)
    return String(cString: buf)
}

func sysctlInt(_ name: String) -> Int64 {
    var v: Int64 = 0
    var size = MemoryLayout<Int64>.size
    if sysctlbyname(name, &v, &size, nil, 0) != 0 { return 0 }
    return v
}

func processorDescription() -> String {
    let brand = sysctlString("machdep.cpu.brand_string")
    let cores = sysctlInt("hw.physicalcpu")
    var ghz = ""
    let hz = sysctlInt("hw.cpufrequency")
    if hz > 0 {
        ghz = String(format: "%.1f GHz", Double(hz) / 1_000_000_000.0)
    } else if let at = brand.range(of: "@ ") {
        let rest = String(brand[at.upperBound...])
        let digits = rest.prefix { "0123456789.".contains($0) }
        if let d = Double(String(digits)) { ghz = String(format: "%.1f GHz", d) }
    }
    var cleaned = brand.replacingOccurrences(of: "(R)", with: "")
        .replacingOccurrences(of: "(TM)", with: "")
    if let at = cleaned.range(of: " @") { cleaned = String(cleaned[..<at.lowerBound]) }
    cleaned = cleaned.replacingOccurrences(of: " CPU", with: "")
        .trimmingCharacters(in: .whitespaces)
    var family = cleaned
    let words = cleaned.split(separator: " ").map(String.init)
    if let i = words.firstIndex(of: "Core"), i + 1 < words.count, words[i + 1].hasPrefix("i") {
        let tier = words[i + 1].split(separator: "-").first.map(String.init) ?? words[i + 1]
        family = "Intel Core \(tier)"
    }
    var parts: [String] = []
    if !ghz.isEmpty { parts.append(ghz) }
    if cores > 0 { parts.append("\(cores)-Core") }
    parts.append(family.isEmpty ? "Unknown processor" : family)
    return parts.joined(separator: " ")
}

func macFamilyName(_ model: String) -> String {
    let letters = String(model.prefix { !$0.isNumber })
    let names = ["MacBookPro": "MacBook Pro", "MacBookAir": "MacBook Air", "MacBook": "MacBook",
                 "Macmini": "Mac mini", "MacPro": "Mac Pro", "MacStudio": "Mac Studio",
                 "iMacPro": "iMac Pro", "iMac": "iMac", "Mac": "Mac"]
    return names[letters] ?? (letters.isEmpty ? "Mac" : letters)
}

func macOSVersionText() -> String {
    let v = ProcessInfo.processInfo.operatingSystemVersion
    if v.patchVersion == 0 { return "macOS \(v.majorVersion).\(v.minorVersion)" }
    return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
}

func startupDiskName() -> String {
    let u = URL(fileURLWithPath: "/")
    if let name = (try? u.resourceValues(forKeys: [.volumeNameKey]))?.volumeName, !name.isEmpty { return name }
    return "Macintosh HD"
}

func findDict(_ obj: Any, key: String) -> [String: Any]? {
    if let d = obj as? [String: Any] {
        if d[key] != nil { return d }
        for (_, v) in d { if let f = findDict(v, key: key) { return f } }
    } else if let a = obj as? [Any] {
        for v in a { if let f = findDict(v, key: key) { return f } }
    }
    return nil
}

func profilerJSON(_ type: String) -> Any? {
    let r = runProcess("/usr/sbin/system_profiler", [type, "-json"])
    if r.code != 0 { return nil }
    return try? JSONSerialization.jsonObject(with: r.out, options: [])
}

func graphicsDescription() -> String? {
    guard let root = profilerJSON("SPDisplaysDataType"),
          let d = findDict(root, key: "sppci_model"),
          let model = d["sppci_model"] as? String else { return nil }
    let vram = (d["spdisplays_vram"] as? String) ?? (d["spdisplays_vram_shared"] as? String) ?? ""
    return vram.isEmpty ? model : "\(model) \(vram)"
}

func memoryDescription() -> String {
    let gb = Int((Double(sysctlInt("hw.memsize")) / 1_073_741_824.0).rounded())
    var text = "\(gb) GB"
    if let root = profilerJSON("SPMemoryDataType"),
       let d = findDict(root, key: "dimm_speed") {
        if let s = d["dimm_speed"] as? String, s.contains("MHz") { text += " \(s)" }
        if let t = d["dimm_type"] as? String, t.hasPrefix("DDR") { text += " \(t)" }
    }
    return text
}


// MARK: - Main window (the drive list)

final class MainWindowController: NSObject {
    // Every panel or window that shows the drive list. A reload refreshes all of them.
    static var all: [MainWindowController] = []

    var window: NSWindow?
    var hostPopover: NSPopover?
    var content: NSView?
    let stack = NSStackView()
    var cardViews: [NSView] = []
    var pinButton: NSButton?
    var themeSwitch: NSSwitch?
    let rainbow: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen,
                              .systemBlue, .systemIndigo, .systemPurple]

    func show() {
        if window == nil { build() }
        reload()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 640),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "EFI Mounter"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 440, height: 300)
        w.contentView = makeContent()
        w.center()
        window = w
    }

    func symbolView(_ name: String) -> NSImageView {
        let v = NSImageView()
        if let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
            v.image = img
            v.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        }
        v.contentTintColor = NSColor.secondaryLabelColor
        return v
    }

    // The panel itself: header, drive list, bottom bar. Used by the window and by the menu-bar popover.
    func makeContent() -> NSView {
        if let c = content { return c }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = doc

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)

        // header bar
        let driveIcon = NSImageView()
        if let img = NSImage(systemSymbolName: "internaldrive.fill", accessibilityDescription: nil) {
            driveIcon.image = img
            driveIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 22, weight: .regular)
        }
        driveIcon.contentTintColor = NSColor.systemBlue
        let heading = NSTextField(labelWithString: "EFI Mounter")
        heading.font = NSFont.boldSystemFont(ofSize: 20)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let hide = toolButton("tray.and.arrow.down", "Hide this panel (the app stays in the menu bar)", #selector(hidePressed(_:)))
        let pin = toolButton("pin", "Keep this panel open", #selector(pinPressed(_:)))
        pinButton = pin
        let sw = NSSwitch()
        sw.controlSize = .small
        sw.target = self
        sw.action = #selector(themeSwitched(_:))
        sw.toolTip = "Switch between light and dark"
        themeSwitch = sw
        let themeBox = NSStackView(views: [symbolView("sun.max.fill"), sw, symbolView("moon.fill")])
        themeBox.orientation = .horizontal
        themeBox.alignment = .centerY
        themeBox.spacing = 4
        let gear = toolButton("gearshape", "Settings", #selector(settingsPressed(_:)))
        let heart = toolButton("heart.fill", "About EFI Mounter", #selector(aboutPressed(_:)))
        heart.contentTintColor = NSColor.systemRed
        let refresh = toolButton("arrow.clockwise", "Refresh the drive list", #selector(refreshPressed(_:)))
        let close = toolButton("xmark.circle.fill", "Close this panel", #selector(closePressed(_:)))

        let header = NSStackView(views: [driveIcon, heading, spacer, hide, pin, toolDivider(), themeBox, gear, heart, refresh, toolDivider(), close])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.distribution = .fill
        header.spacing = 12
        header.setCustomSpacing(10, after: driveIcon)
        header.setCustomSpacing(16, after: pin)
        header.setCustomSpacing(16, after: themeBox)
        header.setCustomSpacing(16, after: refresh)
        header.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 640))
        let headerBar = NSView()
        let headerLine = NSBox()
        headerLine.boxType = .separator
        let footer = NSView()
        let footerLine = NSBox()
        footerLine.boxType = .separator
        let power = toolButton("power", "Quit EFI Mounter", #selector(quitPressed(_:)))
        let more = toolButton("ellipsis.circle", "More: other volumes, unmount, EFI fix, start at login", #selector(morePressed(_:)))
        for v in [scroll, headerBar, headerLine, footer, footerLine, power, more] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        headerBar.addSubview(header)
        footer.addSubview(footerLine)
        footer.addSubview(power)
        footer.addSubview(more)
        container.addSubview(scroll)
        container.addSubview(headerBar)
        container.addSubview(headerLine)
        container.addSubview(footer)
        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: container.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 58),
            header.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 18),
            header.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -18),
            header.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            headerLine.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            headerLine.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            headerLine.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: headerLine.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 44),
            footerLine.topAnchor.constraint(equalTo: footer.topAnchor),
            footerLine.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            footerLine.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            power.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -18),
            power.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            power.widthAnchor.constraint(equalToConstant: 28),
            power.heightAnchor.constraint(equalToConstant: 28),
            more.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 18),
            more.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            more.widthAnchor.constraint(equalToConstant: 28),
            more.heightAnchor.constraint(equalToConstant: 28)
        ])
        NSLayoutConstraint.activate([
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -12)
        ])
        content = container
        if !MainWindowController.all.contains(where: { $0 === self }) { MainWindowController.all.append(self) }
        syncTheme()
        return container
    }

    func isDarkNow() -> Bool {
        return NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    func syncTheme() { themeSwitch?.state = isDarkNow() ? .on : .off }

    func reload() {
        if MainWindowController.all.isEmpty { return }
        DispatchQueue.global().async {
            let cards = driveCards().filter { c in
                if c.efi == nil { return false }
                if c.isImage { return Prefs.showDiskImages }
                if c.isInternal { return Prefs.showInternal }
                return c.isRemovable ? Prefs.showRemovable : Prefs.showExternal
            }
            DispatchQueue.main.async {
                for c in MainWindowController.all { c.render(cards) }
            }
        }
    }

    func render(_ cards: [DriveCard]) {
        syncTheme()
        for v in cardViews {
            stack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        cardViews = []
        if cards.isEmpty {
            let none = NSTextField(labelWithString: "No drives with an EFI partition were found.")
            none.textColor = NSColor.secondaryLabelColor
            stack.addArrangedSubview(none)
            cardViews.append(none)
            return
        }
        for (i, c) in cards.enumerated() {
            let card = buildCard(c, index: i)
            stack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            cardViews.append(card)
        }
    }

    // The coloured words on a card's detail line: Boot Disk, macOS, OpenCore and so on.
    func tagParts(_ d: DriveCard) -> [(String, NSColor)] {
        var parts: [(String, NSColor)] = []
        if d.isBoot { parts.append(("Boot Disk", NSColor.systemMint)) }
        for k in d.kinds {
            switch k {
            case "macOS": parts.append(("macOS", NSColor.systemBlue))
            case "Windows": parts.append(("Windows", NSColor.systemGray))
            case "Linux": parts.append(("Linux", NSColor.systemPink))
            case "ExFAT": parts.append(("ExFAT", NSColor.systemRed))
            default: parts.append((k, NSColor.systemGray))
            }
        }
        if d.isImage { parts.append(("Disk Image", NSColor.systemOrange)) }
        if let sm = d.smart {
            let c: NSColor = sm == "Verified" ? .systemGreen : (sm == "Not Supported" ? .systemGray : .systemRed)
            parts.append(("SMART " + sm, c))
        }
        if let efi = d.efi {
            var loader = UserDefaults.standard.string(forKey: "boot-" + efi.ident)
            if !efi.mountPoint.isEmpty, let live = bootloaderName(efi.mountPoint) {
                loader = live
                UserDefaults.standard.set(live, forKey: "boot-" + efi.ident)
            }
            if let l = loader { parts.append((l, l == "OpenCore" ? NSColor.systemCyan : NSColor.systemGreen)) }
            if !efi.mountPoint.isEmpty { parts.append(("Mounted", NSColor.systemYellow)) }
        }
        return parts
    }

    func buildCard(_ d: DriveCard, index: Int) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 12
        box.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.separatorColor.cgColor

        // drive picture, coloured by what is on the drive
        let symbol = d.isBoot ? "applelogo" : (d.isImage ? "opticaldiscdrive.fill" : "internaldrive.fill")
        var tint: NSColor = NSColor.secondaryLabelColor
        if d.isBoot { tint = NSColor.labelColor }
        else if d.kinds.contains("macOS") { tint = NSColor.systemBlue }
        else if d.kinds.contains("Windows") { tint = NSColor.systemGray }
        else if d.kinds.contains("Linux") { tint = NSColor.systemPink }
        let icon = NSImageView()
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "internaldrive.fill", accessibilityDescription: nil) {
            icon.image = img
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 28, weight: .regular)
        }
        icon.contentTintColor = tint
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 42).isActive = true

        let mediaLabel = NSTextField(labelWithString: d.media)
        mediaLabel.font = NSFont.boldSystemFont(ofSize: 14)
        mediaLabel.lineBreakMode = .byTruncatingTail
        mediaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var textViews: [NSView] = [mediaLabel]

        if !d.systems.isEmpty {
            let sys = NSTextField(labelWithString: d.systems.replacingOccurrences(of: " + ", with: " \u{2022} "))
            sys.font = NSFont.boldSystemFont(ofSize: 14)
            sys.textColor = rainbow[index % rainbow.count]
            sys.lineBreakMode = .byTruncatingTail
            sys.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            textViews.append(sys)
        }

        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(d.size), countStyle: .file)
        let kindText = d.isImage ? "Disk image" : (d.isInternal ? "Internal" : (d.isRemovable ? "Removable" : "External"))
        let plain: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.secondaryLabelColor,
                                                    .font: NSFont.systemFont(ofSize: 12)]
        let detail = NSMutableAttributedString(string: "\(sizeText)  \u{2022}  \(kindText)", attributes: plain)
        for (word, color) in tagParts(d) {
            detail.append(NSAttributedString(string: "  \u{2022}  ", attributes: plain))
            detail.append(NSAttributedString(string: word, attributes: [.foregroundColor: color,
                                                                        .font: NSFont.systemFont(ofSize: 12, weight: .semibold)]))
        }
        let detailLabel = NSTextField(labelWithAttributedString: detail)
        detailLabel.maximumNumberOfLines = 1
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textViews.append(detailLabel)

        if let used = d.spaceUsed, let total = d.spaceTotal, total > 0 {
            let bar = NSProgressIndicator()
            bar.isIndeterminate = false
            bar.style = .bar
            bar.controlSize = .small
            bar.minValue = 0
            bar.maxValue = Double(total)
            bar.doubleValue = Double(used)
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.widthAnchor.constraint(equalToConstant: 200).isActive = true
            let fmt = { (n: Int64) -> String in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
            let spaceLabel = NSTextField(labelWithString: "\(fmt(used)) used of \(fmt(total))  \u{2022}  \(fmt(total - used)) free")
            spaceLabel.font = NSFont.systemFont(ofSize: 10)
            spaceLabel.textColor = NSColor.secondaryLabelColor
            textViews.append(bar)
            textViews.append(spaceLabel)
        }

        let textStack = NSStackView(views: textViews)
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)

        var buttons: [NSView] = []
        if let efi = d.efi, !d.isImage {
            if efi.mountPoint.isEmpty {
                buttons.append(makeButton("Mount", efi.ident, #selector(mountPressed(_:)), symbol: "arrow.down.circle"))
            } else {
                buttons.append(makeButton("Open", efi.ident, #selector(openPressed(_:)), symbol: "folder"))
                buttons.append(makeButton("Unmount", efi.ident, #selector(unmountPressed(_:)), symbol: "eject"))
            }
        }
        let buttonRow = NSStackView(views: buttons)
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 6
        buttonRow.setContentHuggingPriority(.required, for: .horizontal)
        buttonRow.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView(views: [icon, textStack, buttonRow])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12),
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14)
        ])

        if let efi = d.efi, !d.isImage {
            let g = NSClickGestureRecognizer(target: self, action: #selector(cardDoubleClicked(_:)))
            g.numberOfClicksRequired = 2
            box.addGestureRecognizer(g)
            box.identifier = NSUserInterfaceItemIdentifier(efi.ident)
            box.toolTip = efi.mountPoint.isEmpty ? "Double-click to mount the EFI" : "Double-click to open the EFI"
        }
        if !d.isImage, d.efi != nil {
            let ctx = NSMenu()
            let item = NSMenuItem(title: "Auto-mount this disk's EFI when plugged in",
                                  action: #selector(toggleAutoMount(_:)), keyEquivalent: "")
            item.target = self
            if d.isInternal {
                item.title = "Auto-mount is only for external and removable disks"
                item.isEnabled = false
            } else if let uuid = d.diskUUID {
                item.representedObject = [uuid, d.media]
                item.state = Prefs.autoMountDisks[uuid] != nil ? .on : .off
            } else {
                item.title = "This disk has no unique ID, so it cannot be auto-mounted"
                item.isEnabled = false
            }
            ctx.addItem(item)
            box.menu = ctx
        }
        return box
    }

    func makeButton(_ title: String, _ ident: String, _ action: Selector, symbol: String? = nil) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        if let sym = symbol, let img = NSImage(systemSymbolName: sym, accessibilityDescription: title) {
            b.image = img
            b.imagePosition = .imageLeading
        }
        b.identifier = NSUserInterfaceItemIdentifier(ident)
        return b
    }

    func toolButton(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
        let b = NSButton()
        b.isBordered = false
        b.bezelStyle = .regularSquare
        b.imagePosition = .imageOnly
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip) {
            b.image = img
            b.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
        } else {
            b.title = tip
        }
        b.contentTintColor = NSColor.secondaryLabelColor
        b.toolTip = tip
        b.target = self
        b.action = action
        return b
    }

    func toolDivider() -> NSView {
        let d = NSBox()
        d.boxType = .separator
        d.translatesAutoresizingMaskIntoConstraints = false
        d.widthAnchor.constraint(equalToConstant: 1).isActive = true
        d.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return d
    }

    @objc func quitPressed(_ sender: NSButton) { NSApp.terminate(nil) }

    func closeHost() {
        if let p = hostPopover { p.performClose(nil) } else { window?.orderOut(nil) }
    }

    @objc func hidePressed(_ sender: NSButton) { closeHost() }

    @objc func closePressed(_ sender: NSButton) { closeHost() }

    @objc func pinPressed(_ sender: NSButton) {
        var on = false
        if let p = hostPopover {
            on = (p.behavior == .transient)
            p.behavior = on ? .applicationDefined : .transient
        } else if let w = window {
            on = (w.level != .floating)
            w.level = on ? .floating : .normal
        } else {
            return
        }
        let name = on ? "pin.fill" : "pin"
        if let img = NSImage(systemSymbolName: name, accessibilityDescription: "Keep open") { sender.image = img }
        sender.contentTintColor = on ? NSColor.controlAccentColor : NSColor.secondaryLabelColor
    }

    @objc func morePressed(_ sender: NSButton) {
        guard let m = appDelegate()?.menu else { return }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
    }

    @objc func cardDoubleClicked(_ g: NSClickGestureRecognizer) {
        guard let id = g.view?.identifier?.rawValue else { return }
        appDelegate()?.mountAndOpenEFI(id, readOnly: Prefs.readOnlyDefault)
    }

    @objc func themeSwitched(_ sender: NSSwitch) {
        UserDefaults.standard.set(sender.state == .on ? "dark" : "light", forKey: "appearance")
        applyAppearance()
        appDelegate()?.settingsCtl.refreshStates()
        reload()
    }

    @objc func aboutPressed(_ sender: NSButton) { appDelegate()?.settingsCtl.show(tab: "About") }

    @objc func toggleAutoMount(_ sender: NSMenuItem) {
        guard let arr = sender.representedObject as? [String], arr.count == 2 else { return }
        var list = Prefs.autoMountDisks
        if list[arr[0]] != nil { list.removeValue(forKey: arr[0]) } else { list[arr[0]] = arr[1] }
        Prefs.autoMountDisks = list
        appDelegate()?.settingsCtl.refreshAutoMountList()
    }

    @objc func refreshPressed(_ sender: NSButton) { reload() }

    @objc func settingsPressed(_ sender: NSButton) { appDelegate()?.settingsCtl.show() }

    @objc func mountPressed(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        appDelegate()?.mountAndOpenEFI(id, readOnly: Prefs.readOnlyDefault)
    }

    @objc func openPressed(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if let mp = efiPartitions().first(where: { $0.ident == id })?.mountPoint, !mp.isEmpty {
            appDelegate()?.openInNewFinderWindow(mp)
        }
    }

    @objc func unmountPressed(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        appDelegate()?.unmountEFIIdent(id)
    }
}

// MARK: - Settings window

final class SettingsWindowController: NSObject {
    var window: NSWindow?
    var loginBox: NSButton?
    var fixBox: NSButton?
    var accessLabel: NSTextField?
    var tabView: NSTabView?
    var launchRadios: [NSButton] = []
    var appearanceRadios: [NSButton] = []
    var keychainLabel: NSTextField?
    var autoMountBox: NSStackView?

    func show(tab: String? = nil) {
        if window == nil { build() }
        refreshStates()
        if let t = tab, let tv = tabView, let i = tv.tabViewItems.firstIndex(where: { $0.label == t }) {
            tv.selectTabViewItem(at: i)
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func heading(_ text: String) -> NSTextField {
        let t = NSTextField(labelWithString: text)
        t.font = NSFont.boldSystemFont(ofSize: 13)
        return t
    }

    func note(_ text: String) -> NSTextField {
        let t = NSTextField(wrappingLabelWithString: text)
        t.font = NSFont.systemFont(ofSize: 11)
        t.textColor = NSColor.secondaryLabelColor
        t.preferredMaxLayoutWidth = 440
        return t
    }

    func checkbox(_ title: String, key: String, def: Bool) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: self, action: #selector(prefToggled(_:)))
        b.identifier = NSUserInterfaceItemIdentifier(key)
        b.state = Prefs.get(key, def) ? .on : .off
        return b
    }

    func pane(_ views: [NSView]) -> NSView {
        let v = NSView()
        let s = NSStackView(views: views)
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 9
        s.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(s)
        NSLayoutConstraint.activate([
            s.topAnchor.constraint(equalTo: v.topAnchor, constant: 16),
            s.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 20),
            s.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -20)
        ])
        return v
    }

    func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
                         styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = "EFI Mounter Settings"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.center()

        let general = buildGeneralPane()

        let fix = NSButton(checkboxWithTitle: "Turn off Apple's msdos extension (fixes \"Resource busy\")",
                           target: self, action: #selector(fixToggled(_:)))
        fixBox = fix
        let access = NSTextField(wrappingLabelWithString: "")
        access.preferredMaxLayoutWidth = 440
        accessLabel = access
        let test = NSButton(title: "Test password-free mounting", target: self, action: #selector(testAccess(_:)))
        test.bezelStyle = .rounded

        let klabel = NSTextField(labelWithString: "")
        klabel.font = NSFont.systemFont(ofSize: 12)
        keychainLabel = klabel
        let saveBtn = NSButton(title: "Save password in Keychain...", target: self, action: #selector(savePasswordPressed(_:)))
        saveBtn.bezelStyle = .rounded
        let removeBtn = NSButton(title: "Remove from Keychain", target: self, action: #selector(removePasswordPressed(_:)))
        removeBtn.bezelStyle = .rounded
        let keyRow = NSStackView(views: [saveBtn, removeBtn])
        keyRow.orientation = .horizontal
        keyRow.spacing = 8

        let security = pane([
            heading("Administrator access"),
            note("Mounting an EFI partition needs administrator rights. This app never asks for, sees or stores your password. " +
                 "It uses the normal macOS password window, or a password-free rule that you set up yourself for the mount helper only."),
            access,
            test,
            heading("Saved password"),
            klabel,
            keyRow,
            checkbox("Use the Keychain password when mounting", key: "useKeychain", def: true),
            note("The password is typed only into this app's own field, stored only in your login Keychain, and handed to sudo " +
                 "without ever appearing in a command, a file or a log. A password-free rule for the mount helper is safer, because then no password is stored at all. " +
                 "After each rebuild of the app, macOS may ask once whether the app can use the Keychain item: that is normal."),
            heading("EFI partition fix"),
            fix,
            note("This removes Apple's FAT extension from the extension list and locks the list so macOS cannot put it back. " +
                 "Restart the Mac after changing it. Turn it off again to restore the original list.")
        ])

        let about = buildAboutPane()

        let tabs = NSTabView()
        let items: [(String, NSView)] = [("General", general), ("Security", security), ("About", about)]
        for (name, view) in items {
            let item = NSTabViewItem(identifier: name)
            item.label = name
            item.view = view
            tabs.addTabViewItem(item)
        }
        // top bar: Back on the left, Exit on the right. Both return to the main page.
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 640))
        let bar = NSView()
        let barLine = NSBox()
        barLine.boxType = .separator
        let back = NSButton()
        back.isBordered = false
        back.imagePosition = .imageOnly
        if let img = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back") {
            back.image = img
            back.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        } else {
            back.title = "Back"
        }
        back.contentTintColor = NSColor.secondaryLabelColor
        back.toolTip = "Back to the main page"
        back.target = self
        back.action = #selector(backPressed(_:))
        let barTitle = NSTextField(labelWithString: "Settings")
        barTitle.font = NSFont.boldSystemFont(ofSize: 16)
        let exitBtn = NSButton()
        exitBtn.isBordered = false
        exitBtn.imagePosition = .imageOnly
        if let img = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Exit settings") {
            exitBtn.image = img
            exitBtn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        } else {
            exitBtn.title = "Exit"
        }
        exitBtn.contentTintColor = NSColor.secondaryLabelColor
        exitBtn.toolTip = "Back to the main page"
        exitBtn.target = self
        exitBtn.action = #selector(backPressed(_:))
        for v in [bar, barLine, back, barTitle, exitBtn, tabs] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        bar.addSubview(back)
        bar.addSubview(barTitle)
        bar.addSubview(exitBtn)
        container.addSubview(bar)
        container.addSubview(barLine)
        container.addSubview(tabs)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: container.topAnchor),
            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 48),
            back.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 16),
            back.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            barTitle.centerXAnchor.constraint(equalTo: bar.centerXAnchor),
            barTitle.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            exitBtn.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -16),
            exitBtn.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            barLine.topAnchor.constraint(equalTo: bar.bottomAnchor),
            barLine.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            barLine.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            tabs.topAnchor.constraint(equalTo: barLine.bottomAnchor, constant: 6),
            tabs.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            tabs.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        w.contentView = container
        tabView = tabs
        window = w
    }



    func infoNote(_ text: String) -> NSView {
        let icon = NSImageView()
        if let img = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil) {
            icon.image = img
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        }
        icon.contentTintColor = NSColor.systemBlue
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let t = NSTextField(wrappingLabelWithString: text)
        t.font = NSFont.systemFont(ofSize: 11)
        t.textColor = NSColor.secondaryLabelColor
        t.preferredMaxLayoutWidth = 420
        let row = NSStackView(views: [icon, t])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 6
        return row
    }

    func legendRow(_ color: NSColor, _ name: String, _ text: String) -> NSView {
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.layer?.backgroundColor = color.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 10).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 10).isActive = true
        let n = NSTextField(labelWithString: name)
        n.font = NSFont.boldSystemFont(ofSize: 12)
        let t = NSTextField(labelWithString: text)
        t.font = NSFont.systemFont(ofSize: 12)
        t.textColor = NSColor.secondaryLabelColor
        let row = NSStackView(views: [dot, n, t])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    func buildGeneralPane() -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = doc

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)

        var dividers: [NSView] = []
        func add(_ v: NSView) { stack.addArrangedSubview(v) }
        func divider() {
            if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(14, after: last) }
            let b = NSBox()
            b.boxType = .separator
            dividers.append(b)
            stack.addArrangedSubview(b)
            stack.setCustomSpacing(14, after: b)
        }

        // Launch mode
        add(heading("Launch Mode"))
        let radioMenu = NSButton(radioButtonWithTitle: "Menu Bar", target: self, action: #selector(launchModeChanged(_:)))
        radioMenu.identifier = NSUserInterfaceItemIdentifier("menubar")
        let radioWin = NSButton(radioButtonWithTitle: "Window", target: self, action: #selector(launchModeChanged(_:)))
        radioWin.identifier = NSUserInterfaceItemIdentifier("window")
        radioMenu.state = Prefs.windowMode ? .off : .on
        radioWin.state = Prefs.windowMode ? .on : .off
        launchRadios = [radioMenu, radioWin]
        add(radioMenu)
        add(radioWin)
        add(infoNote("Menu Bar keeps the app in the menu bar. Window makes it a normal app with a Dock icon and one window. Changing this restarts the app."))
        divider()

        // Startup
        add(heading("Startup"))
        let login = NSButton(checkboxWithTitle: "Launch at login", target: self, action: #selector(loginToggled(_:)))
        loginBox = login
        add(login)
        divider()

        // Appearance
        add(heading("Appearance"))
        for (title, key) in [("Follow the system", "system"), ("Light", "light"), ("Dark", "dark")] {
            let r = NSButton(radioButtonWithTitle: title, target: self, action: #selector(appearanceChanged(_:)))
            r.identifier = NSUserInterfaceItemIdentifier(key)
            r.state = Prefs.appearance == key ? .on : .off
            appearanceRadios.append(r)
            add(r)
        }
        add(infoNote("Choose light or dark for this app only, or follow the Mac's own setting."))
        divider()

        // Disk display
        add(heading("Disk Display"))
        add(checkbox("Show internal disks", key: "showInternal", def: true))
        add(checkbox("Show external disks", key: "showExternal", def: true))
        add(checkbox("Show removable disks", key: "showRemovable", def: true))
        add(checkbox("Show disk images", key: "showDiskImages", def: true))
        add(infoNote("Disk images are mounted DMG and ISO files that have a real partition map (plain APFS containers are left out). They are shown for information only and have no Mount button."))
        add(infoNote("The list updates by itself when a disk is plugged in or removed."))
        divider()

        // Behavior
        add(heading("Behavior"))
        add(checkbox("Show notifications", key: "notifications", def: true))
        add(checkbox("Open the EFI in Finder when I click a notification", key: "openOnNotifClick", def: true))
        add(checkbox("Auto-open Finder when an EFI is mounted", key: "openFinder", def: true))
        add(infoNote("EFI partitions open in a new Finder window as soon as they are mounted."))
        add(checkbox("Auto-open config.plist on mount", key: "openConfig", def: true))
        add(infoNote("config.plist opens in your default app whenever an EFI is mounted."))
        add(checkbox("Mount read-only unless I Option-click", key: "readOnlyDefault", def: false))
        add(infoNote("Normally a click mounts read-write so you can edit the EFI. Option-click always mounts read-only."))
        add(checkbox("Enable global hotkey (Cmd + Option + E)", key: "hotkey", def: false))
        add(infoNote("The hotkey shows or hides the EFI Mounter window from anywhere."))
        add(checkbox("Show disk space indicators", key: "diskSpace", def: false))
        add(infoNote("Shows a bar with used and free space on each drive that has mounted volumes. Drives with nothing mounted show no bar."))
        add(checkbox("Show SMART health status", key: "smart", def: false))
        add(infoNote("Shows each physical disk's SMART health (Verified, Failing or Not Supported)."))
        divider()

        // Auto-mount
        add(heading("EFI Auto-Mount Disks"))
        add(note("These external or removable disks mount their EFI partition by themselves when you plug them in. " +
                 "Right-click a disk in the main window to add or remove it."))
        let am = NSStackView()
        am.orientation = .vertical
        am.alignment = .leading
        am.spacing = 6
        autoMountBox = am
        add(am)
        refreshAutoMountList()
        divider()

        // Colour legend
        add(heading("Filesystem Detection"))
        add(legendRow(.systemBlue, "macOS", "Apple filesystems (APFS, HFS+)"))
        add(legendRow(.systemPink, "Linux", "Linux partitions (ext4, xfs, btrfs, swap, LVM, LUKS)"))
        add(legendRow(.systemGray, "Windows", "Windows filesystems (NTFS, FAT32, FAT16)"))
        add(legendRow(.systemRed, "ExFAT", "ExFAT filesystem"))
        add(legendRow(.systemCyan, "OpenCore", "OpenCore bootloader found in the EFI"))
        add(legendRow(.systemGreen, "Clover", "Clover bootloader found in the EFI"))
        add(legendRow(.systemOrange, "Disk Image", "DMG or ISO with a real partition map"))

        for d in dividers { d.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -20)
        ])
        return scroll
    }

    func refreshAutoMountList() {
        guard let box = autoMountBox else { return }
        for v in box.arrangedSubviews {
            box.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        let list = Prefs.autoMountDisks
        if list.isEmpty {
            let t = NSTextField(labelWithString: "No disks configured for auto-mount.")
            t.font = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 12), toHaveTrait: .italicFontMask)
            t.textColor = NSColor.secondaryLabelColor
            box.addArrangedSubview(t)
            return
        }
        for (uuid, name) in list.sorted(by: { $0.value < $1.value }) {
            let label = NSTextField(labelWithString: name)
            let btn = NSButton(title: "Remove", target: self, action: #selector(removeAutoMount(_:)))
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.identifier = NSUserInterfaceItemIdentifier(uuid)
            let row = NSStackView(views: [label, btn])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 10
            box.addArrangedSubview(row)
        }
    }

    @objc func removeAutoMount(_ sender: NSButton) {
        guard let uuid = sender.identifier?.rawValue else { return }
        var list = Prefs.autoMountDisks
        list.removeValue(forKey: uuid)
        Prefs.autoMountDisks = list
        refreshAutoMountList()
        appDelegate()?.mainCtl.reload()
    }

    // Back and Exit: close Settings and return to the main page.
    @objc func backPressed(_ sender: Any?) {
        window?.orderOut(nil)
        appDelegate()?.showMainPage()
    }

    @objc func appearanceChanged(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        for r in appearanceRadios { r.state = (r === sender) ? .on : .off }
        UserDefaults.standard.set(key, forKey: "appearance")
        applyAppearance()
        appDelegate()?.mainCtl.reload()
    }

    @objc func savePasswordPressed(_ sender: NSButton) {
        NSApp.activate(ignoringOtherApps: true)
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        let a = NSAlert()
        a.messageText = "Save your Mac password in the Keychain"
        a.informativeText = "Type the password for the account \"\(NSUserName())\". It is checked first, then stored only in your own login Keychain, and used only to run the mount helper."
        a.accessoryView = field
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        if a.runModal() != .alertFirstButtonReturn { return }
        let pw = field.stringValue
        field.stringValue = ""
        if pw.isEmpty { return }
        keychainLabel?.stringValue = "Checking the password..."
        DispatchQueue.global().async {
            let r = runSudoWithPassword(pw, ["-v"], seconds: 20)
            var saved = false
            if r.code == 0 { saved = KeychainPW.save(pw) }
            DispatchQueue.main.async {
                self.refreshStates()
                if r.code != 0 {
                    appDelegate()?.showMessage("Not saved", "macOS did not accept that password, so nothing was stored.")
                } else if !saved {
                    appDelegate()?.showMessage("Not saved", "The Keychain would not store it. Nothing was stored.")
                } else {
                    appDelegate()?.showMessage("Saved", "The password is in your login Keychain. Mounting will no longer ask for it.")
                }
            }
        }
    }

    @objc func removePasswordPressed(_ sender: NSButton) {
        let ok = KeychainPW.remove()
        refreshStates()
        if !ok { appDelegate()?.showMessage("Not removed", "The Keychain would not remove it. You can delete it in Keychain Access.") }
    }

    @objc func launchModeChanged(_ sender: NSButton) {
        guard let mode = sender.identifier?.rawValue, mode != Prefs.launchMode else { return }
        for r in launchRadios { r.state = (r === sender) ? .on : .off }
        UserDefaults.standard.set(mode, forKey: "launchMode")
        appDelegate()?.relaunch()
    }

    var aboutGraphics: NSTextField?
    var aboutMemory: NSTextField?

    func aboutKey(_ t: String) -> NSTextField {
        let f = NSTextField(labelWithString: t)
        f.font = NSFont.systemFont(ofSize: 13)
        f.textColor = NSColor.secondaryLabelColor
        return f
    }

    func aboutValue(_ t: String) -> NSTextField {
        let f = NSTextField(labelWithString: t)
        f.font = NSFont.systemFont(ofSize: 13)
        f.textColor = NSColor.labelColor
        f.lineBreakMode = .byTruncatingTail
        return f
    }

    func separatorLine() -> NSBox {
        let b = NSBox()
        b.boxType = .separator
        return b
    }

    func buildAboutPane() -> NSView {
        let model = hwModel()

        let icon = NSImageView()
        icon.image = NSImage(named: NSImage.computerName)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 200).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 150).isActive = true

        let title = NSTextField(labelWithString: macFamilyName(model))
        title.font = NSFont.boldSystemFont(ofSize: 24)
        let sub = NSTextField(labelWithString: macOSVersionText())
        sub.font = NSFont.systemFont(ofSize: 13)
        sub.textColor = NSColor.secondaryLabelColor

        let gfx = aboutValue("Reading...")
        let mem = aboutValue("\(Int((Double(sysctlInt("hw.memsize")) / 1_073_741_824.0).rounded())) GB")
        aboutGraphics = gfx
        aboutMemory = mem

        // The serial number starts hidden (dots). Click it to show it, click again to hide it.
        let realSerial = serialNumber() ?? "Not available"
        let hiddenSerial = String(repeating: "\u{2022}", count: 12)
        let serial = ClickLabel(labelWithString: hiddenSerial)
        serial.font = NSFont.systemFont(ofSize: 13)
        serial.textColor = NSColor.labelColor
        serial.toolTip = "Click to show or hide"
        var serialShown = false
        serial.onClick = { [weak serial] in
            serialShown.toggle()
            serial?.stringValue = serialShown ? realSerial : hiddenSerial
        }

        let grid = NSGridView(views: [
            [aboutKey("Processor"), aboutValue(processorDescription())],
            [aboutKey("Graphics"), gfx],
            [aboutKey("Memory"), mem],
            [aboutKey("Startup disk"), aboutValue(startupDiskName())],
            [aboutKey("Model ID"), aboutValue(model)],
            [aboutKey("Serial number"), serial]
        ])
        grid.rowSpacing = 10
        grid.columnSpacing = 14
        grid.column(at: 0).width = 120
        grid.translatesAutoresizingMaskIntoConstraints = false

        let bootHead = NSTextField(labelWithString: "Bootloader Information")
        bootHead.font = NSFont.boldSystemFont(ofSize: 13)
        let bootGrid = NSGridView(views: [[aboutKey("OpenCore"), aboutValue(openCoreVersion())]])
        bootGrid.columnSpacing = 14
        bootGrid.column(at: 0).width = 120
        bootGrid.translatesAutoresizingMaskIntoConstraints = false

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let foot = NSTextField(labelWithString: "EFI Mounter \(version)")
        foot.font = NSFont.systemFont(ofSize: 11)
        foot.textColor = NSColor.tertiaryLabelColor

        let sep1 = separatorLine()
        let sep2 = separatorLine()

        let stack = NSStackView(views: [icon, title, sub, sep1, grid, sep2, bootHead, bootGrid, foot])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(4, after: title)
        stack.setCustomSpacing(18, after: sub)
        stack.setCustomSpacing(16, after: sep1)
        stack.setCustomSpacing(16, after: grid)
        stack.setCustomSpacing(18, after: bootGrid)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setHuggingPriority(.defaultLow, for: .horizontal)
        // centre the picture and the two title lines, keep everything else left-aligned
        for v in [icon, title, sub] as [NSView] {
            v.setContentHuggingPriority(.required, for: .horizontal)
        }

        let v = NSView()
        v.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: v.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -28),
            sep1.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sep2.widthAnchor.constraint(equalTo: stack.widthAnchor),
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bootGrid.widthAnchor.constraint(equalTo: stack.widthAnchor),
            icon.centerXAnchor.constraint(equalTo: stack.centerXAnchor),
            title.centerXAnchor.constraint(equalTo: stack.centerXAnchor),
            sub.centerXAnchor.constraint(equalTo: stack.centerXAnchor)
        ])

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let g = graphicsDescription() ?? "Not available"
            let m = memoryDescription()
            DispatchQueue.main.async {
                self?.aboutGraphics?.stringValue = g
                self?.aboutMemory?.stringValue = m
            }
        }
        return v
    }

    func refreshStates() {
        loginBox?.state = launchAgentExists() ? .on : .off
        fixBox?.state = msdosFixIsOn() ? .on : .off
        for r in launchRadios { r.state = (r.identifier?.rawValue == Prefs.launchMode) ? .on : .off }
        refreshAutoMountList()
        for r in appearanceRadios { r.state = (r.identifier?.rawValue == Prefs.appearance) ? .on : .off }
        keychainLabel?.stringValue = "Password saved in Keychain: " + (KeychainPW.exists ? "yes" : "no")
        let fm = FileManager.default
        let helper = fm.fileExists(atPath: privilegedScriptPath)
        let rule = fm.fileExists(atPath: "/etc/sudoers.d/efimounter27")
        accessLabel?.stringValue = "Mount helper installed: \(helper ? "yes" : "no")\nPassword-free rule installed: \(rule ? "yes" : "no")"
    }

    @objc func prefToggled(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        Prefs.set(key, sender.state == .on)
        let reloadKeys: Set<String> = ["showInternal", "showExternal", "showRemovable", "showDiskImages", "diskSpace", "smart"]
        if reloadKeys.contains(key) { appDelegate()?.mainCtl.reload() }
        if key == "hotkey" { appDelegate()?.applyHotkeyPref() }
        if key == "notifications" && sender.state == .on {
            postNotification("Notifications are on", "EFI Mounter will tell you when a mount finishes.", path: nil)
        }
    }

    @objc func loginToggled(_ sender: NSButton) {
        do {
            try setLaunchAtLogin(sender.state == .on)
        } catch {
            appDelegate()?.showMessage("Could not change it", error.localizedDescription)
        }
        sender.state = launchAgentExists() ? .on : .off
    }

    @objc func fixToggled(_ sender: NSButton) {
        appDelegate()?.toggleMsdosFix(NSMenuItem())
        sender.state = msdosFixIsOn() ? .on : .off
    }

    @objc func testAccess(_ sender: NSButton) {
        accessLabel?.stringValue = "Testing..."
        DispatchQueue.global().async {
            let r = runProcessTimeout("/usr/bin/sudo",
                                      ["-n", "-l", pythonPath, privilegedScriptPath, "mount", "disk0s0"],
                                      seconds: 10)
            DispatchQueue.main.async {
                self.refreshStates()
                let verdict = r.code == 0
                    ? "\nTest result: password-free mounting works."
                    : "\nTest result: not set up. The macOS password window will be used."
                self.accessLabel?.stringValue += verdict
            }
        }
    }
}



// MARK: - Light and dark mode

func applyAppearance() {
    switch Prefs.appearance {
    case "light": NSApp.appearance = NSAppearance(named: .aqua)
    case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
    default: NSApp.appearance = nil
    }
    appDelegate()?.popover.appearance = NSApp.appearance
}

// MARK: - Password in your own login Keychain

// The password is typed only into the app's own secure field, is stored only in your login Keychain,
// and is only ever handed to sudo through its standard input. It is never put on a command line,
// in a file, in a log or in a notification.
enum KeychainPW {
    static let service = "local.efimounter27.admin-password"

    static func baseQuery() -> [String: Any] {
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: NSUserName()]
    }

    static var exists: Bool {
        var q = baseQuery()
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess
    }

    static func save(_ pw: String) -> Bool {
        SecItemDelete(baseQuery() as CFDictionary)
        var add = baseQuery()
        add[kSecValueData as String] = Data(pw.utf8)
        add[kSecAttrLabel as String] = "EFI Mounter administrator password"
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func read() -> String? {
        var q = baseQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data {
            return String(data: d, encoding: .utf8)
        }
        return nil
    }

    static func remove() -> Bool {
        let st = SecItemDelete(baseQuery() as CFDictionary)
        return st == errSecSuccess || st == errSecItemNotFound
    }
}

// Runs sudo with the password sent on its standard input (never on the command line).
func runSudoWithPassword(_ pw: String, _ args: [String], seconds: Double) -> (code: Int32, out: String, err: String, timedOut: Bool) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
    p.arguments = ["-S", "-k", "-p", ""] + args
    let inPipe = Pipe()
    let outPipe = Pipe()
    let errPipe = Pipe()
    p.standardInput = inPipe
    p.standardOutput = outPipe
    p.standardError = errPipe
    do {
        try p.run()
    } catch {
        return (127, "", "\(error)", false)
    }
    inPipe.fileHandleForWriting.write(Data((pw + "\n").utf8))
    try? inPipe.fileHandleForWriting.close()
    var outData = Data()
    var errData = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }
    group.enter()
    DispatchQueue.global().async {
        errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }
    if group.wait(timeout: .now() + seconds) == .timedOut {
        p.terminate()
        return (124, "", "Timed out.", true)
    }
    p.waitUntilExit()
    let out = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let err = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return (p.terminationStatus, out, err, false)
}

func sudoRejectedPassword(_ err: String) -> Bool {
    return err.contains("incorrect password") || err.contains("Sorry, try again") || err.contains("no password was provided")
}

// MARK: - Global hotkey (Cmd + Option + E)

private let hotkeyHandler: EventHandlerUPP = { _, _, _ in
    DispatchQueue.main.async { Hotkey.action?() }
    return noErr
}

enum Hotkey {
    static var action: (() -> Void)?
    static var ref: EventHotKeyRef?
    static var installed = false

    static func setEnabled(_ on: Bool) {
        if on {
            if ref != nil { return }
            if !installed {
                var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
                InstallEventHandler(GetApplicationEventTarget(), hotkeyHandler, 1, &spec, nil, nil)
                installed = true
            }
            let id = EventHotKeyID(signature: OSType(0x45464D54), id: 1)
            RegisterEventHotKey(UInt32(kVK_ANSI_E), UInt32(cmdKey | optionKey), id, GetApplicationEventTarget(), 0, &ref)
        } else if let r = ref {
            UnregisterEventHotKey(r)
            ref = nil
        }
    }
}

// MARK: - Watching for disks being plugged in or removed

private let diskAppearedCallback: DADiskAppearedCallback = { disk, ctx in
    guard let ctx = ctx else { return }
    let w = Unmanaged<DiskWatcher>.fromOpaque(ctx).takeUnretainedValue()
    var name = ""
    if let c = DADiskGetBSDName(disk) { name = String(cString: c) }
    w.changed(bsd: name, appeared: true)
}

private let diskDisappearedCallback: DADiskDisappearedCallback = { disk, ctx in
    guard let ctx = ctx else { return }
    let w = Unmanaged<DiskWatcher>.fromOpaque(ctx).takeUnretainedValue()
    var name = ""
    if let c = DADiskGetBSDName(disk) { name = String(cString: c) }
    w.changed(bsd: name, appeared: false)
}

final class DiskWatcher {
    var session: DASession?
    var startedAt = Date()
    var pendingWhole: Set<String> = []
    var work: DispatchWorkItem?
    var onChange: (() -> Void)?
    var onNewDisk: ((String) -> Void)?

    func start() {
        guard let s = DASessionCreate(kCFAllocatorDefault) else { return }
        session = s
        startedAt = Date()
        let me = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskAppearedCallback(s, nil, diskAppearedCallback, me)
        DARegisterDiskDisappearedCallback(s, nil, diskDisappearedCallback, me)
        DASessionScheduleWithRunLoop(s, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    }

    func changed(bsd: String, appeared: Bool) {
        // Disks that were already connected are reported once when listening starts; those are not "plugged in".
        let isWhole = bsd.hasPrefix("disk") && bsd.count > 4 && !bsd.dropFirst(4).contains("s")
        if appeared && isWhole && Date().timeIntervalSince(startedAt) > 5 { pendingWhole.insert(bsd) }
        work?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let fresh = self.pendingWhole
            self.pendingWhole = []
            self.onChange?()
            for d in fresh { self.onNewDisk?(d) }
        }
        work = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }
}

// MARK: - App

class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    var statusItem: NSStatusItem!
    var names: [String: String] = [:]
    var labels: [String: String] = [:]
    var mountedByApp: Set<String> = []
    lazy var mainCtl = MainWindowController()
    lazy var popCtl = MainWindowController()
    let popover = NSPopover()
    let watcher = DiskWatcher()
    lazy var settingsCtl = SettingsWindowController()
    let menu = NSMenu()
    // Red, orange, yellow, green, blue, indigo, violet. These adapt to light and dark mode.
    let rainbow: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen,
                              .systemBlue, .systemIndigo, .systemPurple]

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        applyAppearance()
        let myId = Bundle.main.bundleIdentifier ?? "local.efimounter27"
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: myId)
            .filter { $0 != NSRunningApplication.current }
        if !others.isEmpty {
            NSApp.terminate(nil)
            return
        }
        UNUserNotificationCenter.current().delegate = self
        refreshLaunchAgentPath()
        loadNames()
        startWatchers()
        menu.delegate = self
        if Prefs.windowMode {
            NSApp.setActivationPolicy(.regular)
            installMainMenu()
            mainCtl.show()
        } else {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem.button?.image = menuBarColorImage() ?? menuBarImage()
            statusItem.button?.imagePosition = .imageOnly
            statusItem.button?.toolTip = "EFI Mounter"
            setupPopover()
            // Left-click opens the main panel; right-click (or Control-click) opens a short menu.
            statusItem.button?.target = self
            statusItem.button?.action = #selector(statusItemClicked(_:))
            statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    lazy var contextMenu: NSMenu = {
        let m = NSMenu()
        let refresh = NSMenuItem(title: "Refresh Disks", action: #selector(refreshDisks(_:)), keyEquivalent: "")
        refresh.target = self
        let prefs = NSMenuItem(title: "Preferences...", action: #selector(showSettingsWindow(_:)), keyEquivalent: "")
        prefs.target = self
        let quit = NSMenuItem(title: "Exit EFI Mounter", action: #selector(exitApp(_:)), keyEquivalent: "")
        quit.target = self
        m.addItem(refresh)
        m.addItem(prefs)
        m.addItem(quit)
        return m
    }()

    @objc func statusItemClicked(_ sender: Any?) {
        let ev = NSApp.currentEvent
        let isRight = ev?.type == .rightMouseUp || (ev?.modifierFlags.contains(.control) ?? false)
        if isRight {
            if popover.isShown { popover.performClose(nil) }
            statusItem.menu = contextMenu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            togglePopover()
        }
    }

    func setupPopover() {
        popCtl.hostPopover = popover
        let vc = NSViewController()
        vc.view = popCtl.makeContent()
        popover.contentViewController = vc
        popover.contentSize = NSSize(width: 520, height: 640)
        popover.behavior = .transient
        popover.appearance = NSApp.appearance
    }

    // The main page: the panel under the menu-bar icon, or the window in Window mode.
    func showMainPage() {
        if Prefs.windowMode { mainCtl.show() } else { showPopover() }
    }

    func togglePopover() {
        if popover.isShown { popover.performClose(nil) } else { showPopover() }
    }

    func showPopover() {
        guard let button = statusItem?.button else { return }
        popCtl.reload()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    @objc func refreshDisks(_ sender: NSMenuItem) {
        loadNames()
        mainCtl.reload()
    }

    @objc func exitApp(_ sender: NSMenuItem) { NSApp.terminate(nil) }

    func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        let settings = NSMenuItem(title: "Settings...", action: #selector(showSettingsWindow(_:)), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Quit EFI Mounter", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        NSApp.mainMenu = main
    }

    func startWatchers() {
        watcher.onChange = { [weak self] in self?.mainCtl.reload() }
        watcher.onNewDisk = { [weak self] bsd in self?.autoMountCheck(bsd) }
        watcher.start()
        Hotkey.action = { [weak self] in self?.toggleMainWindow() }
        Hotkey.setEnabled(Prefs.hotkey)
    }

    func applyHotkeyPref() { Hotkey.setEnabled(Prefs.hotkey) }

    func toggleMainWindow() {
        if !Prefs.windowMode { togglePopover(); return }
        if let w = mainCtl.window, w.isVisible, NSApp.isActive { w.orderOut(nil) } else { mainCtl.show() }
    }

    // Restarts the app (used when the launch mode changes).
    func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }

    // A disk was just plugged in. If it is on the auto-mount list, mount its EFI.
    func autoMountCheck(_ whole: String) {
        let list = Prefs.autoMountDisks
        if list.isEmpty { return }
        DispatchQueue.global().async {
            guard let info = diskutilPlist(["info", "-plist", whole]),
                  let uuid = info["DiskUUID"] as? String,
                  list[uuid] != nil,
                  (info["Internal"] as? Bool ?? true) == false,
                  let efi = efiPartitions().first(where: { $0.parent == whole }),
                  efi.mountPoint.isEmpty else { return }
            DispatchQueue.main.async {
                self.mountAndOpenEFI(efi.ident, readOnly: Prefs.readOnlyDefault)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if Prefs.windowMode { mainCtl.show() } else { showPopover() }
        return true
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if Prefs.openOnNotificationClick, let p = response.notification.request.content.userInfo["path"] as? String {
            DispatchQueue.main.async { self.openInNewFinderWindow(p) }
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }

    @objc func showMainWindow(_ sender: NSMenuItem) { mainCtl.show() }
    @objc func showSettingsWindow(_ sender: NSMenuItem) { settingsCtl.show() }

    func loadNames() {
        DispatchQueue.global().async {
            var found: [String: String] = [:]
            for p in efiPartitions() {
                if found[p.parent] != nil { continue }
                if let info = diskutilPlist(["info", "-plist", p.parent]) {
                    found[p.parent] = info["MediaName"] as? String ?? "unknown disk"
                }
            }
            let os = osLabels()
            DispatchQueue.main.async {
                self.names = found
                self.labels = os
            }
        }
    }

    func systemName(_ parent: String) -> String {
        if let l = labels[parent], !l.isEmpty { return l }
        return names[parent] ?? "unlabelled drive"
    }

    func makeItem(_ title: String, _ action: Selector, _ object: String?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = object
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let parts = efiPartitions()
        if parts.isEmpty {
            let none = NSMenuItem(title: "No EFI partitions", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for (i, p) in parts.enumerated() {
            let drive = names[p.parent] ?? p.parent
            var rest = "  \(p.ident)"
            if !p.mountPoint.isEmpty { rest += "  \u{2713}" }
            let color = rainbow[i % rainbow.count]
            let styled = NSMutableAttributedString(
                string: systemName(p.parent),
                attributes: [.foregroundColor: color,
                             .font: NSFont.boldSystemFont(ofSize: 12)])
            styled.append(NSAttributedString(
                string: rest,
                attributes: [.foregroundColor: NSColor.secondaryLabelColor,
                             .font: NSFont.menuFont(ofSize: 11)]))
            let rowTitle = systemName(p.parent) + rest
            let row = NSMenuItem(title: rowTitle, action: #selector(openEFI(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = p.ident
            row.attributedTitle = styled
            row.toolTip = "\(drive)  \u{00B7}  \(human(p.size))\nClick: mount and open.  Option-click: mount read-only."
            menu.addItem(row)
            let alt = NSMenuItem(title: rowTitle + " (read-only)", action: #selector(openEFIReadOnly(_:)), keyEquivalent: "")
            alt.target = self
            alt.representedObject = p.ident
            alt.keyEquivalentModifierMask = .option
            alt.isAlternate = true
            let altStyled = NSMutableAttributedString(attributedString: styled)
            altStyled.append(NSAttributedString(
                string: "  read-only",
                attributes: [.foregroundColor: NSColor.secondaryLabelColor,
                             .font: NSFont.menuFont(ofSize: 11)]))
            alt.attributedTitle = altStyled
            menu.addItem(alt)
        }
        menu.addItem(NSMenuItem.separator())
        let volRoot = NSMenuItem(title: "Other volumes", action: nil, keyEquivalent: "")
        let volMenu = NSMenu()
        let vols = apfsVolumes()
        if vols.isEmpty {
            let none = NSMenuItem(title: "No APFS volumes", action: nil, keyEquivalent: "")
            none.isEnabled = false
            volMenu.addItem(none)
        }
        var order: [String] = []
        for v in vols where !order.contains(v.container) { order.append(v.container) }
        for cid in order {
            let inC = vols.filter { $0.container == cid }
            let cItem = NSMenuItem(title: "\(inC[0].osName)  \u{00B7}  \(cid)", action: nil, keyEquivalent: "")
            let cMenu = NSMenu()
            for v in inC {
                let roleText = v.roles.joined(separator: ", ")
                let roleNote = (roleText.isEmpty || roleText.lowercased() == v.name.lowercased()) ? "" : "  (\(roleText))"
                let mark = v.mountPoint.isEmpty ? "" : "  \u{2713}"
                let vItem = NSMenuItem(title: "\(v.name)\(roleNote)  \(v.ident)\(mark)", action: nil, keyEquivalent: "")
                let vMenu = NSMenu()
                if v.mountPoint.isEmpty {
                    vMenu.addItem(makeItem("Mount read-only...", #selector(mountVolRO(_:)), v.ident))
                    if !v.roles.contains("VM") {
                        vMenu.addItem(makeItem("Mount read-write...", #selector(mountVolRW(_:)), v.ident))
                    }
                } else {
                    vMenu.addItem(makeItem("Open in a new window", #selector(openMount(_:)), v.mountPoint))
                    if !isProtectedMount(v.mountPoint) {
                        vMenu.addItem(makeItem("Unmount", #selector(unmountVol(_:)), v.ident))
                    } else {
                        let note = NSMenuItem(title: "In use by this system", action: nil, keyEquivalent: "")
                        note.isEnabled = false
                        vMenu.addItem(note)
                    }
                }
                vItem.submenu = vMenu
                cMenu.addItem(vItem)
            }
            cItem.submenu = cMenu
            volMenu.addItem(cItem)
        }
        volRoot.submenu = volMenu
        menu.addItem(volRoot)
        let unRoot = NSMenuItem(title: "Unmount...", action: nil, keyEquivalent: "")
        let unMenu = NSMenu()
        var unCount = 0
        for p in parts where !p.mountPoint.isEmpty {
            unMenu.addItem(makeItem("\(systemName(p.parent)) EFI  \u{00B7}  \(p.ident)", #selector(unmountEFI(_:)), p.ident))
            unCount += 1
        }
        for v in vols where mountedByApp.contains(v.ident) && !v.mountPoint.isEmpty && !isProtectedMount(v.mountPoint) {
            unMenu.addItem(makeItem("\(v.name)  \u{00B7}  \(v.osName)  \u{00B7}  \(v.ident)", #selector(unmountVol(_:)), v.ident))
            unCount += 1
        }
        if unCount == 0 {
            let none = NSMenuItem(title: "Nothing mounted", action: nil, keyEquivalent: "")
            none.isEnabled = false
            unMenu.addItem(none)
        }
        unRoot.submenu = unMenu
        menu.addItem(unRoot)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(makeItem("Open EFI Mounter window", #selector(showMainWindow(_:)), nil))
        menu.addItem(makeItem("Settings...", #selector(showSettingsWindow(_:)), nil))
        menu.addItem(NSMenuItem.separator())
        let fixItem = makeItem("msdos extension off (EFI fix)", #selector(toggleMsdosFix(_:)), nil)
        fixItem.state = msdosFixIsOn() ? .on : .off
        menu.addItem(fixItem)
        let loginItem = makeItem("Start at login", #selector(toggleLogin(_:)), nil)
        loginItem.state = launchAgentExists() ? .on : .off
        menu.addItem(loginItem)
        menu.addItem(makeItem("Refresh", #selector(refreshNames(_:)), nil))
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc func toggleMsdosFix(_ sender: NSMenuItem) {
        let turnOn = !msdosFixIsOn()
        do {
            try setMsdosFix(turnOn)
            if turnOn {
                showMessage("msdos extension is off",
                            "Apple's msdos extension was taken out of the list and the list is locked so macOS cannot put it back. " +
                            "New EFI mounts should now work. If a mount still says \"Resource busy\", restart the Mac once. " +
                            "Click this item again to undo it.")
            } else {
                showMessage("msdos extension is back on",
                            "The list was unlocked and msdos was put back as macOS had it. Restart the Mac for it to take full effect.")
            }
        } catch {
            showMessage("Could not change it",
                        "\(error.localizedDescription)\n\nIf macOS asked whether EFI Mounter may access data from other apps, choose Allow and try again.")
        }
    }

    @objc func toggleLogin(_ sender: NSMenuItem) {
        let url = launchAgentURL()
        if launchAgentExists() {
            do {
                try FileManager.default.removeItem(at: url)
                showMessage("Start at login is off", "EFI Mounter will no longer open when you log in.")
            } catch {
                showMessage("Could not turn it off", "\(error.localizedDescription)")
            }
            return
        }
        guard let exe = Bundle.main.executablePath else {
            showMessage("Could not turn it on", "The app could not find its own location.")
            return
        }
        let plist: [String: Any] = [
            "Label": "local.efimounter27",
            "ProgramArguments": [exe],
            "RunAtLoad": true,
            "LimitLoadToSessionType": "Aqua"
        ]
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: url, options: .atomic)
            showMessage("Start at login is on",
                        "EFI Mounter will open at your next login. Keep the app where it is now (\(Bundle.main.bundlePath)), or this will stop working. To turn it off, click the same menu item.")
        } catch {
            showMessage("Could not turn it on", "\(error.localizedDescription)")
        }
    }

    @objc func mountVolRO(_ sender: NSMenuItem) { mountVolume(sender, readOnly: true) }
    @objc func mountVolRW(_ sender: NSMenuItem) { mountVolume(sender, readOnly: false) }

    func mountVolume(_ sender: NSMenuItem, readOnly: Bool) {
        guard let ident = sender.representedObject as? String, isValidIdent(ident) else { return }
        guard let v = apfsVolumes().first(where: { $0.ident == ident }) else {
            showMessage("Not found", "\(ident) is no longer an APFS volume. Nothing was changed.")
            return
        }
        if !v.mountPoint.isEmpty {
            showMessage("Already mounted", "\(v.name) (\(ident)) is already mounted at \(v.mountPoint).")
            return
        }
        let roleText = v.roles.isEmpty ? "volume" : v.roles.joined(separator: ", ")
        let what = "\"\(v.name)\" (\(roleText), \(ident)) of \(v.osName)"
        var ok = false
        if readOnly {
            ok = true
        } else {
            ok = confirmCancelFirst("Mount READ-WRITE?",
                         "\(what). Read-write means files on it can be changed or deleted. " +
                         "Changing the wrong file on a system volume can stop that macOS from starting. " +
                         "Only continue if you know why you need to write here.",
                         "Mount read-write")
        }
        if !ok { return }
        var args = ["mount"]
        if readOnly { args.append("readOnly") }
        args.append(ident)
        runDiskutil(args) { success, text in
            if success {
                self.mountedByApp.insert(ident)
                if let mp = apfsVolumes().first(where: { $0.ident == ident })?.mountPoint, !mp.isEmpty {
                    self.openInNewFinderWindow(mp)
                } else {
                    self.showMessage("Mounted", text.isEmpty ? "Finished." : text)
                }
            } else {
                self.showMessage("Did not complete", text)
            }
        }
    }

    @objc func unmountVol(_ sender: NSMenuItem) {
        guard let ident = sender.representedObject as? String, isValidIdent(ident) else { return }
        guard let v = apfsVolumes().first(where: { $0.ident == ident }) else {
            showMessage("Not found", "\(ident) is no longer an APFS volume. Nothing was changed.")
            return
        }
        if isProtectedMount(v.mountPoint) {
            showMessage("Not unmounted", "\(v.name) is in use by the running system, so it was left alone.")
            return
        }
        runDiskutil(["unmount", ident]) { success, text in
            if !success { self.showMessage("Did not complete", text) }
        }
    }

    // Tries diskutil as you first (no password). If macOS refuses, asks for the
    // administrator password the normal macOS way. Gives up after 40 seconds.
    func runDiskutil(_ args: [String], done: @escaping (Bool, String) -> Void) {
        DispatchQueue.global().async {
            let first = runProcessTimeout("/usr/sbin/diskutil", args, seconds: 40)
            if first.timedOut {
                DispatchQueue.main.async {
                    done(false, "macOS did not answer within 40 seconds, so the app stopped waiting. Nothing else was changed.")
                }
                return
            }
            if first.code == 0 {
                DispatchQueue.main.async { done(true, first.text) }
                return
            }
            let shell = "/usr/sbin/diskutil " + args.joined(separator: " ") + " 2>&1"
            let apple = "do shell script " + appleScriptQuote(shell) + " with administrator privileges"
            let second = runProcessTimeout("/usr/bin/osascript", ["-e", apple], seconds: 120)
            DispatchQueue.main.async {
                if second.timedOut {
                    done(false, "macOS did not answer in time, so the app stopped waiting. Nothing else was changed.")
                } else if second.code == 0 {
                    done(true, second.text)
                } else {
                    done(false, second.text.isEmpty ? first.text : second.text)
                }
            }
        }
    }

    func confirmCancelFirst(_ title: String, _ info: String, _ okTitle: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = title
        a.informativeText = info
        a.addButton(withTitle: "Cancel")
        a.addButton(withTitle: okTitle)
        return a.runModal() == .alertSecondButtonReturn
    }

    @objc func refreshNames(_ sender: NSMenuItem) {
        loadNames()
    }

    @objc func openMount(_ sender: NSMenuItem) {
        guard let mp = sender.representedObject as? String else { return }
        openInNewFinderWindow(mp)
    }

    func openInNewFinderWindow(_ path: String) {
        let src = "tell application \"Finder\"\n" +
                  "make new Finder window\n" +
                  "set target of front Finder window to (POSIX file " + appleScriptQuote(path) + " as alias)\n" +
                  "activate\n" +
                  "end tell"
        var err: NSDictionary?
        if let script = NSAppleScript(source: src) {
            _ = script.executeAndReturnError(&err)
            if err == nil { return }
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    @objc func openEFI(_ sender: NSMenuItem) {
        guard let ident = sender.representedObject as? String else { return }
        mountAndOpenEFI(ident, readOnly: Prefs.readOnlyDefault)
    }

    @objc func openEFIReadOnly(_ sender: NSMenuItem) {
        guard let ident = sender.representedObject as? String else { return }
        mountAndOpenEFI(ident, readOnly: true)
    }

    // No confirmation window: one click mounts the EFI and opens it in its own window.
    // The efimount script still refuses anything that is not an EFI partition.
    func mountAndOpenEFI(_ ident: String, readOnly: Bool) {
        guard isValidIdent(ident) else { return }
        guard let part = efiPartitions().first(where: { $0.ident == ident }) else {
            showMessage("Not found", "\(ident) is no longer an EFI partition. Nothing was changed.")
            return
        }
        if !part.mountPoint.isEmpty {
            openInNewFinderWindow(part.mountPoint)
            return
        }
        runPrivileged("mount \(ident)" + (readOnly ? " --ro" : "") + " -y", noPassword: true) { success, text in
            if success {
                self.mountedByApp.insert(ident)
                if let mp = efiPartitions().first(where: { $0.ident == ident })?.mountPoint, !mp.isEmpty {
                    self.afterEFIMounted(ident, mountPoint: mp)
                } else {
                    self.showMessage("Mounted", text)
                }
                self.mainCtl.reload()
            } else {
                self.mainCtl.reload()
                var hint = ""
                if text.contains("Resource busy") {
                    hint = "\n\nApple's msdos file-system extension is holding this partition. Turn on \"msdos extension off (EFI fix)\" in this menu, then restart the Mac."
                }
                self.showMessage("Did not complete", text + hint)
            }
        }
    }

    @objc func unmountEFI(_ sender: NSMenuItem) {
        guard let ident = sender.representedObject as? String else { return }
        unmountEFIIdent(ident)
    }

    func unmountEFIIdent(_ ident: String) {
        guard isValidIdent(ident) else { return }
        guard let part = efiPartitions().first(where: { $0.ident == ident }) else {
            showMessage("Not found", "\(ident) is no longer an EFI partition. Nothing was changed.")
            return
        }
        let sys = systemName(part.parent)
        runPrivileged("unmount \(ident)", noPassword: true) { success, text in
            if success {
                postNotification("EFI unmounted", "\(sys) EFI was unmounted.", path: nil)
            } else {
                self.showMessage("Did not complete", text)
            }
            self.mainCtl.reload()
        }
    }

    // Runs after an EFI has mounted: opens it, opens config.plist, tells you.
    func afterEFIMounted(_ ident: String, mountPoint mp: String) {
        if let loader = bootloaderName(mp) {
            UserDefaults.standard.set(loader, forKey: "boot-" + ident)
        }
        if Prefs.openFinder { openInNewFinderWindow(mp) }
        if Prefs.openConfig, let cfg = findConfigPlist(mp) {
            NSWorkspace.shared.open(URL(fileURLWithPath: cfg))
        }
        let parent = efiPartitions().first(where: { $0.ident == ident })?.parent ?? ""
        postNotification("EFI mounted", "\(systemName(parent)) EFI is mounted. Click to open it.", path: mp)
    }

    // Runs the efimount script as root. If a no-password rule is installed on
    // this Mac (see the notes), a read-only mount or an unmount uses it;
    // everything else, and any Mac without that rule, uses the normal macOS
    // administrator password prompt.
    func runPrivileged(_ args: String, noPassword: Bool, done: @escaping (Bool, String) -> Void) {
        if !FileManager.default.isExecutableFile(atPath: pythonPath) {
            showMessage("Python 3 not found", "EFI Mounter needs Python 3 to run its mount helper. Install it from python.org, or run xcode-select --install in Terminal, then try again. Nothing was changed.")
            return
        }
        guard let res = Bundle.main.resourcePath else { return }
        let bundled = res + "/efimount"
        DispatchQueue.global().async {
            if FileManager.default.fileExists(atPath: privilegedScriptPath) {
                let argv = ["-n", pythonPath, privilegedScriptPath] + args.split(separator: " ").map(String.init)
                let r = runProcess("/usr/bin/sudo", argv)
                let out = String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let err = String(decoding: r.err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let needsPassword = err.contains("password is required") || err.contains("not allowed") || err.contains("sudoers")
                if !needsPassword {
                    DispatchQueue.main.async {
                        done(r.code == 0, r.code == 0 ? out : (err.isEmpty ? out : err))
                        self.loadNames()
                    }
                    return
                }
            }
            if Prefs.useKeychain && KeychainPW.exists, let pw = KeychainPW.read() {
                let script = FileManager.default.fileExists(atPath: privilegedScriptPath) ? privilegedScriptPath : bundled
                let argv = [pythonPath, script] + args.split(separator: " ").map(String.init)
                let r = runSudoWithPassword(pw, argv, seconds: 90)
                if !sudoRejectedPassword(r.err) {
                    DispatchQueue.main.async {
                        done(r.code == 0, r.code == 0 ? (r.out.isEmpty ? "Finished." : r.out) : (r.err.isEmpty ? r.out : r.err))
                        self.loadNames()
                    }
                    return
                }
                DispatchQueue.main.async {
                    postNotification("Saved password not accepted", "Update it in Settings, Security. The macOS password window is used instead.", path: nil)
                }
            }
            let shell = shellQuote(pythonPath) + " " + shellQuote(bundled) + " " + args + " 2>&1"
            let apple = "do shell script " + appleScriptQuote(shell) + " with administrator privileges"
            let r = runProcess("/usr/bin/osascript", ["-e", apple])
            let out = String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let err = String(decoding: r.err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                done(r.code == 0, r.code == 0 ? (out.isEmpty ? "Finished." : out) : (err.isEmpty ? out : err))
                self.loadNames()
            }
        }
    }

    func confirm(_ title: String, _ info: String, _ okTitle: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.addButton(withTitle: okTitle)
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }

    func showMessage(_ title: String, _ info: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.addButton(withTitle: "OK")
        a.runModal()
    }
}

if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--make-icons" {
    _ = NSApplication.shared
    makeIconSet(CommandLine.arguments[2])
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()

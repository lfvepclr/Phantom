import Foundation

// PhantomMacBuilder — bundles the SPM-built PhantomMac binary + the Rust cdylib
// into a Mac .app bundle, ad-hoc codesigns it (hardened runtime), and
// finally packs everything into a `.dmg` for distribution.
//
// Pattern adapted from qoder/mytime's DMGBuilderExec (same author style):
// SPM as the Swift toolchain, a separate executable target for bundling,
// then codesign as the last step. We skip the AppleScript window layout
// (no custom icon yet) but keep the UDRW → UDZO pipeline.

@main
struct PhantomMacBuilder {
    static let appName = "Phantom"
    static let bundleId = "co.phantom.macos"
    static let version = "0.1.0"
    static let minimumSystemVersion = "13.0"

    @discardableResult
    static func shell(_ exe: String, _ args: [String], silent: Bool = false) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if silent {
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
        }
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// Read a Mach-O dylib's LC_ID_DYLIB (install name) via `otool -D`.
    /// Returns the trimmed name string, or an empty string if the
    /// Mach-O doesn't have a dylib id (e.g. it's an executable).
    static func readInstallName(_ path: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/otool")
        p.arguments = ["-D", path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do {
            try p.run()
        } catch {
            return ""
        }
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let raw = String(data: data, encoding: .utf8) ?? ""
        for line in raw.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasSuffix(":") { continue }
            return trimmed
        }
        return ""
    }

    /// Read every linked library path from a Mach-O via `otool -L`.
    ///
    /// The Rust cdylib's own LC_ID_DYLIB can differ from the path the linker
    /// bakes into the Swift executable (cargo's build output vs. `deps/` copy).
    /// Rewriting must therefore use the executable's actual LC_LOAD_DYLIB,
    /// not the dylib's self-reported install name.
    static func readLinkedLibraries(_ path: String) -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/otool")
        p.arguments = ["-L", path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do {
            try p.run()
        } catch {
            return []
        }
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let raw = String(data: data, encoding: .utf8) ?? ""
        return raw.split(separator: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let first = trimmed.split(whereSeparator: \.isWhitespace).first else {
                return nil
            }
            let candidate = String(first)
            return candidate.hasPrefix("/") || candidate.hasPrefix("@")
                ? candidate
                : nil
        }
    }

    /// Build a complete, Gatekeeper-friendly Info.plist. Required keys:
    ///   * CFBundleExecutable        — without this, macOS shows
    ///                                 "Phantom.app may be damaged or incomplete"
    ///   * CFBundleIdentifier
    ///   * CFBundleName / CFBundlePackageType / CFBundleShortVersionString
    ///   * CFBundleInfoDictionaryVersion
    ///   * LSMinimumSystemVersion    — required when the bundle's deployment
    ///                                 target is older than the host
    ///   * NSPrincipalClass          — required for GUI apps
    ///   * NSHighResolutionCapable   — Retina rendering
    ///
    /// If an `Info.plist` is provided at the package root, any keys it
    /// defines override the defaults (so operators can add e.g.
    /// `CFBundleIconFile`, `LSUIElement`).
    static func buildInfoPlist(cwd: String) -> String {
        // Hard-coded defaults: every key macOS expects a GUI bundle to have.
        let defaults: [String: String] = [
            "CFBundleDevelopmentRegion": "en",
            "CFBundleExecutable": appName,
            "CFBundleIconFile": "AppIcon",
            "CFBundleIdentifier": bundleId,
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": appName,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": version,
            "LSMinimumSystemVersion": minimumSystemVersion,
            "NSHighResolutionCapable": "<true/>",
            "NSPrincipalClass": "NSApplication",
        ]

        // Overlay with the file at the package root, if any.
        var overlay: [String: String] = [:]
        let plistPath = "\(cwd)/Info.plist"
        if let raw = try? String(contentsOfFile: plistPath, encoding: .utf8) {
            overlay = parsePlistTopLevelKeys(raw)
        }

        // Build the final plist: defaults first, then overlay overrides.
        var keys = defaults.keys.sorted()
        for k in overlay.keys where !keys.contains(k) {
            keys.append(k)
        }
        keys.sort()

        var lines: [String] = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">",
            "<plist version=\"1.0\">",
            "<dict>",
        ]
        for key in keys {
            let value = overlay[key] ?? defaults[key]!
            lines.append("    <key>\(key)</key>")
            if value == "<true/>" {
                lines.append("    <true/>")
            } else {
                lines.append("    <string>\(value)</string>")
            }
        }
        lines += ["</dict>", "</plist>", ""]
        return lines.joined(separator: "\n")
    }

    /// Lightweight top-level key/value extraction from a plist XML.
    /// We don't try to be a general plist parser — only string keys at the
    /// top level are recognised, which is enough for Info.plist overrides.
    static func parsePlistTopLevelKeys(_ xml: String) -> [String: String] {
        var result: [String: String] = [:]
        // Match <key>NAME</key> ... <string>VALUE</string> or <true/>
        let pattern = #"<key>([^<]+)</key>\s*<string>([^<]*)</string>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return result
        }
        let range = NSRange(xml.startIndex..., in: xml)
        regex.enumerateMatches(in: xml, range: range) { match, _, _ in
            guard let m = match,
                  let keyRange = Range(m.range(at: 1), in: xml),
                  let valRange = Range(m.range(at: 2), in: xml) else { return }
            result[String(xml[keyRange])] = String(xml[valRange])
        }
        // Also handle <key>NAME</key> <true/> (e.g. LSUIElement, NSHighResolutionCapable)
        let boolPattern = #"<key>([^<]+)</key>\s*<true/>"#
        if let boolRegex = try? NSRegularExpression(pattern: boolPattern) {
            boolRegex.enumerateMatches(in: xml, range: range) { match, _, _ in
                guard let m = match,
                      let keyRange = Range(m.range(at: 1), in: xml) else { return }
                result[String(xml[keyRange])] = "<true/>"
            }
        }
        return result
    }

    static func main() async throws {
        let fm = FileManager.default
        // SPM runs the executable with CWD set to the package root (where
        // Package.swift lives), so all paths below are relative to client/mac/.
        let cwd = fm.currentDirectoryPath

        print("🔨 swift build -c release ...")
        let buildStatus = try shell("/usr/bin/swift", ["build", "-c", "release"])
        guard buildStatus == 0 else {
            print("❌ swift build failed")
            exit(1)
        }

        let buildDir = "\(cwd)/.build/release"
        let appPath = "\(cwd)/.build/Phantom.app"
        let contents = "\(appPath)/Contents"
        let macosDir = "\(contents)/MacOS"
        let fwDir = "\(contents)/Frameworks"
        let distDir = "\(cwd)/.build/dist"
        let dmgPath = "\(distDir)/Phantom.dmg"
        let rwDmgPath = "\(cwd)/.build/Phantom-rw.dmg"
        let stagingDir = "\(cwd)/.build/dmg-root"

        // 1. Wipe & recreate the bundle skeleton
        try? fm.removeItem(atPath: appPath)
        try? fm.removeItem(atPath: stagingDir)
        try? fm.removeItem(atPath: rwDmgPath)
        if fm.fileExists(atPath: dmgPath) {
            try? fm.removeItem(atPath: dmgPath)
        }
        try fm.createDirectory(atPath: macosDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: fwDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: distDir, withIntermediateDirectories: true)

        // 2. Copy the SPM-built executable into Contents/MacOS/
        // IMPORTANT: rename from "PhantomMac" (SPM target name) to "Phantom"
        // (appName) so that CFBundleExecutable matches the file name.
        // macOS uses CFBundleExecutable to locate the main binary — a
        // mismatch causes "may be damaged or incomplete" on launch.
        let exeSrc = "\(buildDir)/PhantomMac"
        guard fm.fileExists(atPath: exeSrc) else {
            print("❌ SPM did not produce \(exeSrc)")
            exit(1)
        }
        let exeDst = "\(macosDir)/\(appName)"   // "Phantom", NOT "PhantomMac"
        try fm.copyItem(atPath: exeSrc, toPath: exeDst)
        print("✅ Copied SPM executable into Contents/MacOS/\(appName)")

        // 3. Copy the Rust dylib into Contents/Frameworks/ and rewrite its
        // install_name to `@rpath/libphantom_client.dylib`.
        let dylibSrc = "\(cwd)/.build/lib/libphantom_client.dylib"
        guard fm.fileExists(atPath: dylibSrc) else {
            print("❌ .build/lib/libphantom_client.dylib missing — run scripts/build-mac.sh first")
            exit(1)
        }
        let dylibDst = "\(fwDir)/libphantom_client.dylib"
        let oldInstallName = readInstallName(dylibSrc)
        print("   dylib current install_name: \(oldInstallName)")
        try fm.copyItem(atPath: dylibSrc, toPath: dylibDst)
        let newInstallName = "@rpath/libphantom_client.dylib"
        let idStatus = try shell(
            "/usr/bin/install_name_tool",
            ["-id", newInstallName, dylibDst]
        )
        guard idStatus == 0 else {
            print("❌ Failed to rewrite dylib install_name")
            exit(1)
        }
        print("✅ Copied Rust dylib into Contents/Frameworks/ (install_name → \(newInstallName))")

        // 3.5 Create Contents/Resources/ and install the app icon. Pattern
        // borrowed from qoder/mytime's DMGBuilderExec: prefer the pre-built
        // Icon.icns, fall back to iconutil-converting Icon.iconset/.
        let resourcesDir = "\(contents)/Resources"
        try fm.createDirectory(atPath: resourcesDir, withIntermediateDirectories: true)

        let icnsSrc = "\(cwd)/.build/icon/Icon.icns"
        let icnsDst = "\(resourcesDir)/AppIcon.icns"
        if fm.fileExists(atPath: icnsSrc) {
            try fm.copyItem(atPath: icnsSrc, toPath: icnsDst)
            print("✅ Installed AppIcon.icns into Contents/Resources/")
        } else {
            // Fallback: convert Icon.iconset/ on the fly.
            let iconsetSrc = "\(cwd)/.build/icon/Icon.iconset"
            if fm.fileExists(atPath: iconsetSrc) {
                let status = try shell(
                    "/usr/bin/iconutil",
                    ["-c", "icns", iconsetSrc, "-o", icnsDst],
                    silent: true
                )
                guard status == 0 else {
                    print("❌ iconutil failed to build AppIcon.icns")
                    exit(1)
                }
                print("✅ Generated AppIcon.icns from Icon.iconset/")
            } else {
                print("⚠️  No Icon.icns or Icon.iconset found — bundle will have no icon")
            }
        }

        // 3.6 No SPM resource bundle to install: the menu bar icon is drawn in
        // code (MenuBarGlyph) and the window icon comes from AppIcon.icns, so
        // the app no longer needs MenuBarIcon.png or the Bundle.module symlink
        // dance that used to go with it.

        // 4. Write a complete Info.plist (merged from defaults + package-root
        // overlay). Without CFBundleExecutable / CFBundlePackageType /
        // NSPrincipalClass macOS shows "may be damaged or incomplete".
        let plistXML = buildInfoPlist(cwd: cwd)
        try plistXML.write(toFile: "\(contents)/Info.plist", atomically: true, encoding: .utf8)
        print("✅ Wrote Info.plist (Gatekeeper-complete)")

        // 5. Rewrite PhantomMac's actual LC_LOAD_DYLIB entries so the binary
        // resolves the dylib via rpath (`@executable_path/../Frameworks`).
        // Cargo may link through target/release/deps even when the dylib's
        // LC_ID_DYLIB points at build/.../out, so use otool's executable view.
        let embeddedRustLibs = readLinkedLibraries(exeDst).filter {
            $0.contains("/libphantom_client.dylib")
        }
        guard !embeddedRustLibs.isEmpty else {
            print("❌ Phantom executable has no libphantom_client.dylib load entry")
            exit(1)
        }
        for linkedLib in embeddedRustLibs where linkedLib != newInstallName {
            let changeStatus = try shell(
                "/usr/bin/install_name_tool",
                ["-change", linkedLib, newInstallName, exeDst]
            )
            guard changeStatus == 0 else {
                print("❌ Failed to rewrite PhantomMac LC_LOAD_DYLIB: \(linkedLib)")
                exit(1)
            }
            print("✅ Rewrote PhantomMac LC_LOAD_DYLIB: \(linkedLib) → \(newInstallName)")
        }
        let remainingRustLibs = readLinkedLibraries(exeDst).filter {
            $0.contains("/libphantom_client.dylib") && $0 != newInstallName
        }
        guard remainingRustLibs.isEmpty else {
            print("❌ Phantom executable still has absolute Rust dylib references:")
            remainingRustLibs.forEach { print("   \($0)") }
            exit(1)
        }

        // 6. Sign the .app bundle. `install_name_tool` invalidated the
        // PhantomMac binary's original v=20400 linker-signed signature, so
        // we must re-sign. We follow the same pattern as qoder/hora but
        // with one critical addition: `--entitlements`.
        //
        // Without the `com.apple.security.cs.disable-library-validation`
        // entitlement, the hardened runtime refuses to load the Rust cdylib
        // because ad-hoc signing gives each binary its own unique Team ID
        // — dyld then reports "mapping process and mapped file have
        // different Team IDs" and aborts. The entitlement opts out of
        // this check, allowing the Rust dylib to be loaded despite the
        // Team ID mismatch. (Hora doesn't need this because it has no
        // dylib.)
        //
        // IMPORTANT: this step must run BEFORE the root symlink (step 6.5)
        // is created, because `codesign --deep` rejects "unsealed contents
        // present in the bundle root" (the symlink counts as unsealed).
        let entitlementsPath = "\(cwd)/Phantom.entitlements"
        var signArgs = [
            "-s", "-",
            "--deep",
            "--force",
            "--options", "runtime",
        ]
        if fm.fileExists(atPath: entitlementsPath) {
            signArgs += ["--entitlements", entitlementsPath]
        }
        signArgs.append(appPath)
        let signStatus = try shell("/usr/bin/codesign", signArgs)
        guard signStatus == 0 else {
            print("❌ Failed to codesign .app bundle")
            exit(1)
        }
        if fm.fileExists(atPath: entitlementsPath) {
            print("✅ Ad-hoc signed .app bundle (hardened runtime + entitlements, --deep)")
        } else {
            print("✅ Ad-hoc signed .app bundle (hardened runtime, --deep)")
        }

        // 6.5 Verify the .app is well-formed BEFORE adding the root symlink.
        // The symlink will cause `codesign --verify --strict --deep` to report
        // "unsealed contents present in the bundle root", but the .app will
        // still launch correctly — macOS only checks the main binary's
        // LC_CODE_SIGNATURE at launch time.
        let verifyStatus = try shell(
            "/usr/bin/codesign",
            ["--verify", "--strict", "--deep", appPath]
        )
        guard verifyStatus == 0 else {
            print("❌ codesign --verify --strict --deep failed on .app")
            exit(1)
        }
        let plutilStatus = try shell("/usr/bin/plutil", ["-lint", "\(contents)/Info.plist"])
        guard plutilStatus == 0 else {
            print("❌ plutil -lint failed on Info.plist")
            exit(1)
        }
        print("✅ codesign --verify --strict --deep OK; plutil OK")

        print("")
        print("✅ Built Phantom.app")
        print("   Path  : \(appPath)")
        print("   Launch: open \(appPath)   # no sudo — SOCKS5 + system proxy mode")

        // 8. Stage the .app + Applications symlink for DMG creation.
        print("")
        print("💿 Building Phantom.dmg ...")
        try fm.createDirectory(atPath: stagingDir, withIntermediateDirectories: true)
        try fm.copyItem(atPath: appPath, toPath: "\(stagingDir)/Phantom.app")
        try fm.createSymbolicLink(
            atPath: "\(stagingDir)/Applications",
            withDestinationPath: "/Applications"
        )

        // 9. Create a read-write DMG (UDRW / HFS+). We mount it next to write
        // a custom Finder window layout (icon view, .app on the left, the
        // Applications alias on the right, white background). The layout is
        // persisted to .DS_Store inside the UDRW, so the UDRW → UDZO pipeline
        // gives us a polished installer window without any extra runtime
        // resource. Pattern adapted from qoder/hora's DMGBuilder.
        let createStatus = try shell(
            "/usr/bin/hdiutil",
            [
                "create",
                "-volname", appName,
                "-srcfolder", stagingDir,
                "-fs", "HFS+",
                "-format", "UDRW",
                "-ov",
                rwDmgPath,
            ],
            silent: true
        )
        guard createStatus == 0 else {
            print("❌ Failed to create writable DMG")
            exit(1)
        }

        // 9.5 Mount the UDRW, drive Finder into icon view + custom layout via
        // AppleScript, then detach. osascript may fail in headless / CI
        // contexts (no Finder session) — we log and continue so the DMG is
        // still produced, just with Finder's default small window.
        let mountPoint = "/Volumes/\(appName)"
        try? shell(
            "/usr/bin/hdiutil",
            ["detach", mountPoint, "-quiet"],
            silent: true
        )
        let attachStatus = try shell(
            "/usr/bin/hdiutil",
            [
                "attach", rwDmgPath,
                "-mountpoint", mountPoint,
                "-nobrowse", "-noverify",
            ],
            silent: true
        )
        if attachStatus == 0 {
            print("🎨 Configuring DMG window layout (AppleScript)...")
            let appleScript = """
            tell application "Finder"
                tell disk "\(appName)"
                    open
                    delay 1

                    set theWindow to container window
                    set current view of theWindow to icon view
                    delay 0.5

                    set toolbar visible of theWindow to false
                    set statusbar visible of theWindow to false

                    set bounds of theWindow to {200, 200, 800, 600}

                    set viewOptions to the icon view options of theWindow
                    set arrangement of viewOptions to not arranged
                    set icon size of viewOptions to 128
                    set background color of viewOptions to {65535, 65535, 65535}

                    delay 0.5

                    set position of item "\(appName).app" of theWindow to {150, 200}
                    set position of item "Applications" of theWindow to {450, 200}

                    close
                    open
                    delay 0.5
                    update without registering applications
                end tell
            end tell
            """
            let osa = Process()
            osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            osa.arguments = ["-e", appleScript]
            osa.standardOutput = FileHandle.nullDevice
            osa.standardError = FileHandle.nullDevice
            try osa.run()
            osa.waitUntilExit()
            if osa.terminationStatus != 0 {
                print("⚠️  AppleScript window styling failed (no Finder?); DMG will use default layout")
            } else {
                print("✅ DMG window styled (icon view, .app left, Applications right)")
            }
            // Let Finder flush .DS_Store before we detach.
            try await Task.sleep(for: .seconds(2.0))
            try? shell(
                "/usr/bin/hdiutil",
                ["detach", mountPoint, "-quiet"],
                silent: true
            )
        } else {
            print("⚠️  Failed to mount UDRW for styling; DMG will use default layout")
        }

        // 10. Convert to compressed UDZO. zlib-level=9 → smallest file.
        let convertStatus = try shell(
            "/usr/bin/hdiutil",
            [
                "convert", rwDmgPath,
                "-format", "UDZO",
                "-imagekey", "zlib-level=9",
                "-ov",
                "-o", dmgPath,
            ],
            silent: true
        )
        guard convertStatus == 0 else {
            print("❌ Failed to convert DMG to UDZO")
            exit(1)
        }

        // 11. Ad-hoc sign the DMG (so the dmg itself survives Gatekeeper
        // checks and `open Phantom.dmg` works without a quarantine prompt).
        let signDmg = try shell(
            "/usr/bin/codesign",
            ["--force", "--sign", "-", dmgPath]
        )
        guard signDmg == 0 else {
            print("❌ Failed to codesign DMG")
            exit(1)
        }

        // 12. Cleanup temporary DMG artefacts.
        try? fm.removeItem(atPath: rwDmgPath)
        try? fm.removeItem(atPath: stagingDir)

        print("✅ DMG created: \(dmgPath)")
        print("   Mount  : open \(dmgPath)  # then drag Phantom.app into /Applications")
    }
}

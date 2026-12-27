import AppKit
import Carbon.HIToolbox
import LiveBrain
import Providers

/// What this Mac says about the user's speech: the languages they use and the names of the apps that are open. It goes
/// to the transcription service with the first hold of the talk key or when hands-free is turned on, and is never written to a
/// file.
enum SpeechHints {
    static let maxLanguages = 5, maxKeywords = 50
    /// In characters. OpenAI documents no size limit for keywords, only that a session update it finds invalid is refused,
    /// which would cost all the hints. These are our own modest bounds: far more than app names need.
    static let maxKeywordLength = 50, maxKeywordsLength = 1000

    /// The languages are read now, as macOS answers about keyboards only on the main thread; the apps with each hold and when
    /// hands-free is turned on.
    /// `application` is the app of independent control, whose names count instead of those of the app in front.
    @MainActor static func options(application: Int32? = nil) -> VoiceOptions {
        var options = VoiceOptions()
        options.languages = languages(preferred: Locale.preferredLanguages, keyboards: keyboardLanguages())
        options.keywords = { keywords(openApps()) }
        options.localHints = { spoken(controlNames(application)) + installedApps }
        return options
    }

    /// Only two-letter codes. One code the service does not know costs all the hints, and it knows few of the longer ones,
    /// which macOS also gives for a language that has no short one.
    static func languages(preferred: [String], keyboards: [String]) -> [String] {
        let codes = (preferred + keyboards).compactMap { Locale.Language(identifier: $0).languageCode?.identifier(.alpha2) }
            .filter { $0.count == 2 }
        return unique(codes, atMost: maxLanguages)
    }

    /// A name that is too long is left out, as half a name is no hint.
    static func keywords(_ names: [String]) -> [String] {
        let usable = names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= maxKeywordLength }
        var room = maxKeywordsLength
        return unique(usable, atMost: maxKeywords).filter { name in
            guard name.count <= room else { return false }
            room -= name.count
            return true
        }
    }

    /// Names short enough to be said as one. A headline or a whole message in a link is none.
    static func spoken(_ names: [String]) -> [String] {
        unique(names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { name in
            name.count >= 3 && name.count <= maxKeywordLength && !name.contains(where: \.isNewline)
                && name.contains(where: \.isLetter) && name.split(separator: " ").count <= 4
        }, atMost: maxKeywords)
    }

    private static func controlNames(_ application: Int32?) -> [String] {
        guard let app = application.flatMap(NSRunningApplication.init) ?? NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid(), !LiveHardLines.isBlocked(bundleID: app.bundleIdentifier) else { return [] }
        return LiveAccessibility.controlNames(in: app.processIdentifier)
    }

    static func apps() -> [String] { openApps() + installedApps }

    /// Read once: an app installed later is known after the next launch, or once it is open.
    private static let installedApps: [String] = {
        let folders = ["/Applications", NSHomeDirectory() + "/Applications", "/System/Applications"]
        return appNames(folders.flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] })
    }()

    static func appNames(_ files: [String]) -> [String] {
        unique(files.filter { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }.filter { $0.count <= maxKeywordLength }, atMost: 200)
    }

    private static func unique(_ values: [String], atMost limit: Int) -> [String] {
        var seen: Set<String> = []
        return Array(values.filter { seen.insert($0).inserted }.prefix(limit))
    }

    /// Apps with a Dock icon. Safe on any thread.
    private static func openApps() -> [String] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
    }

    /// The first language of each enabled keyboard is the one it is meant for; the rest it can merely type.
    @MainActor private static func keyboardLanguages() -> [String] {
        let filter = [kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource] as CFDictionary
        let sources = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] ?? []
        return sources.compactMap { source in
            guard let value = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages) else { return nil }
            return (Unmanaged<CFArray>.fromOpaque(value).takeUnretainedValue() as? [String])?.first
        }
    }
}

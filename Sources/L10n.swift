import Foundation

// The menu speaks the Mac's language: Russian when macOS prefers it, English otherwise. The CLI and the logs are English.

let russian = (Locale.preferredLanguages.first ?? "en").hasPrefix("ru")

func L(_ en: String, _ ru: String) -> String { russian ? ru : en }

/// A country's name in the menu's language.
func countryName(_ cc: String) -> String {
    Locale(identifier: russian ? "ru" : "en").localizedString(forRegionCode: cc) ?? cc
}

/// The guard (a root daemon, no user locale) writes its notes in English; the menu shows them in its own language.
func localizedNote(_ note: String) -> String {
    guard russian else { return note }
    let table: [(String, String)] = [
        ("kill switch removed: the rules cut off the tunnel", "kill switch снят: правила отрезали туннель"),
        ("kill switch removed: the rules cut off the core itself", "kill switch снят: правила отрезали само ядро"),
        ("kill switch ineffective: programs get out past the tunnel", "kill switch не действует: программы выходят мимо туннеля"),
        ("the core does not answer", "ядро не отвечает"),
        ("the route bypasses the tunnel", "маршрут идёт мимо туннеля"),
        ("no Internet from the ISP", "нет интернета у провайдера"),
        ("no VPN server answers", "ни один сервер VPN не отвечает"),
    ]
    for (en, ru) in table where note.hasPrefix(en) { return ru + note.dropFirst(en.count) }
    return note
}

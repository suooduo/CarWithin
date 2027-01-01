import Foundation

/// Only the CarPlay source can be supersampled. PXC chooses the transmitted dimensions.
struct TianyingTS150CDisplay: Equatable {
    var iconWidthMM = 125
    var doubleSource = false
    var sharpenJPEG = false

    var scale: Int { doubleSource ? 2 : 1 }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        let width = defaults.integer(forKey: "tianyingTS150C.iconWidthMM")
        return Self(iconWidthMM: (100...400).contains(width) ? width : 125,
                    doubleSource: defaults.bool(forKey: "tianyingTS150C.doubleSource"),
                    sharpenJPEG: defaults.bool(forKey: "tianyingTS150C.sharpenJPEG"))
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(iconWidthMM, forKey: "tianyingTS150C.iconWidthMM")
        defaults.set(doubleSource, forKey: "tianyingTS150C.doubleSource")
        defaults.set(sharpenJPEG, forKey: "tianyingTS150C.sharpenJPEG")
    }

    // Clamp in dashboard pixels first, so switching source size preserves the visible rectangle.
    func sourceArea(_ area: DisplayViewArea, width: Int, height: Int) -> DisplayViewArea {
        guard doubleSource, !area.isFull else { return area }
        let r = area.rect(width: width, height: height)
        return DisplayViewArea(left: r.x * scale, right: (width - r.x - r.width) * scale,
                               top: r.y * scale, bottom: (height - r.y - r.height) * scale)
    }
}

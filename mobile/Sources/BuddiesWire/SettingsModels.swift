import Foundation

/// 14-token color palette matching desktop's `Palette16` in `client/src/stores/settingsStore.ts`
/// and `crates/unleashd-server/src/palettes.rs`.
///
/// Structural tones (polarity-agnostic — works for dark and light palettes):
///   `bgCanvas`, `bgSurface`, `textMuted`, `textSubtle`, `textBody`, `textBright`
/// Semantic intent colors:
///   `primary`, `user`, `ai`, `success`, `warning`, `queue`, `danger`, `meta`
public struct Palette16: Codable, Sendable, Equatable, Hashable {
    public var name: String
    public var bgCanvas: String
    public var bgSurface: String
    public var textMuted: String
    public var textSubtle: String
    public var textBody: String
    public var textBright: String
    public var primary: String
    public var user: String
    public var ai: String
    public var success: String
    public var warning: String
    public var queue: String
    public var danger: String
    public var meta: String

    public init(
        name: String,
        bgCanvas: String,
        bgSurface: String,
        textMuted: String,
        textSubtle: String,
        textBody: String,
        textBright: String,
        primary: String,
        user: String,
        ai: String,
        success: String,
        warning: String,
        queue: String,
        danger: String,
        meta: String
    ) {
        self.name = name
        self.bgCanvas = bgCanvas
        self.bgSurface = bgSurface
        self.textMuted = textMuted
        self.textSubtle = textSubtle
        self.textBody = textBody
        self.textBright = textBright
        self.primary = primary
        self.user = user
        self.ai = ai
        self.success = success
        self.warning = warning
        self.queue = queue
        self.danger = danger
        self.meta = meta
    }

    // MARK: - Built-In Desktop Palettes (1:1 with client/src/stores/settingsStore.ts)

    public static let defaultKey = "dracula"

    public static let builtInOrder: [String] = [
        "dracula",
        "solarized",
        "oksolar",
        "nord",
        "monokai",
        "gruvbox",
        "tokyo",
        "catppuccin",
    ]

    public static let solarized = Palette16(
        name: "Solarized Dark",
        bgCanvas: "#002b36",
        bgSurface: "#073642",
        textMuted: "#586e75",
        textSubtle: "#657b83",
        textBody: "#839496",
        textBright: "#93a1a1",
        primary: "#6c71c4",
        user: "#268bd2",
        ai: "#2aa198",
        success: "#859900",
        warning: "#b58900",
        queue: "#cb4b16",
        danger: "#dc322f",
        meta: "#d33682"
    )

    public static let oksolar = Palette16(
        name: "OKSolar Dark",
        bgCanvas: "#002d38",
        bgSurface: "#093946",
        textMuted: "#5b7279",
        textSubtle: "#657377",
        textBody: "#98a8a8",
        textBright: "#8faaab",
        primary: "#7d80d1",
        user: "#2b90d8",
        ai: "#259d94",
        success: "#819500",
        warning: "#ac8300",
        queue: "#d56500",
        danger: "#f23749",
        meta: "#dd459d"
    )

    public static let nord = Palette16(
        name: "Nord",
        bgCanvas: "#2e3440",
        bgSurface: "#3b4252",
        textMuted: "#4c566a",
        textSubtle: "#d8dee9",
        textBody: "#e5e9f0",
        textBright: "#eceff4",
        primary: "#5e81ac",
        user: "#81a1c1",
        ai: "#88c0d0",
        success: "#a3be8c",
        warning: "#ebcb8b",
        queue: "#d08770",
        danger: "#bf616a",
        meta: "#b48ead"
    )

    public static let dracula = Palette16(
        name: "Dracula",
        bgCanvas: "#282a36",
        bgSurface: "#44475a",
        textMuted: "#6272a4",
        textSubtle: "#bfbfbf",
        textBody: "#f8f8f2",
        textBright: "#ffffff",
        primary: "#bd93f9",
        user: "#8be9fd",
        ai: "#8be9fd",
        success: "#50fa7b",
        warning: "#f1fa8c",
        queue: "#ffb86c",
        danger: "#ff5555",
        meta: "#ff79c6"
    )

    public static let monokai = Palette16(
        name: "Monokai",
        bgCanvas: "#272822",
        bgSurface: "#3e3d32",
        textMuted: "#75715e",
        textSubtle: "#a6a086",
        textBody: "#f8f8f2",
        textBright: "#f8f8f0",
        primary: "#ae81ff",
        user: "#66d9ef",
        ai: "#66d9ef",
        success: "#a6e22e",
        warning: "#e6db74",
        queue: "#fd971f",
        danger: "#f92672",
        meta: "#f92672"
    )

    public static let gruvbox = Palette16(
        name: "Gruvbox Dark",
        bgCanvas: "#282828",
        bgSurface: "#3c3836",
        textMuted: "#504945",
        textSubtle: "#a89984",
        textBody: "#ebdbb2",
        textBright: "#fbf1c7",
        primary: "#d3869b",
        user: "#83a598",
        ai: "#8ec07c",
        success: "#b8bb26",
        warning: "#fabd2f",
        queue: "#fe8019",
        danger: "#fb4934",
        meta: "#d3869b"
    )

    public static let tokyo = Palette16(
        name: "Tokyo Night",
        bgCanvas: "#1a1b26",
        bgSurface: "#24283b",
        textMuted: "#414868",
        textSubtle: "#565f89",
        textBody: "#a9b1d6",
        textBright: "#c0caf5",
        primary: "#7aa2f7",
        user: "#7dcfff",
        ai: "#7dcfff",
        success: "#9ece6a",
        warning: "#e0af68",
        queue: "#ff9e64",
        danger: "#f7768e",
        meta: "#bb9af7"
    )

    public static let catppuccin = Palette16(
        name: "Catppuccin Mocha",
        bgCanvas: "#1e1e2e",
        bgSurface: "#313244",
        textMuted: "#45475a",
        textSubtle: "#6c7086",
        textBody: "#cdd6f4",
        textBright: "#bac2de",
        primary: "#89b4fa",
        user: "#89dceb",
        ai: "#94e2d5",
        success: "#a6e3a1",
        warning: "#f9e2af",
        queue: "#fab387",
        danger: "#f38ba8",
        meta: "#cba6f7"
    )

    public static let builtIn: [String: Palette16] = [
        "solarized": .solarized,
        "oksolar": .oksolar,
        "nord": .nord,
        "dracula": .dracula,
        "monokai": .monokai,
        "gruvbox": .gruvbox,
        "tokyo": .tokyo,
        "catppuccin": .catppuccin,
    ]
}

/// Subset of server-persisted settings from `GET / POST /api/settings`.
public struct ServerSettings: Codable, Sendable, Equatable, Hashable {
    public var colorPalette: String?

    public init(colorPalette: String? = nil) {
        self.colorPalette = colorPalette
    }
}

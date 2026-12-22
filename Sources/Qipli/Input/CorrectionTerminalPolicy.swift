/// Terminals send Shift+← to the shell as an escape sequence instead of selecting text,
/// so native replacement would type garbage into the command line (D-069).
enum CorrectionTerminalPolicy {
    private static let bundleIdentifiers: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable", "dev.warp.Warp-Preview", "net.kovidgoyal.kitty",
        "org.alacritty", "io.alacritty", "com.github.wez.wezterm", "co.zeit.hyper",
        "org.tabby", "com.raphaelamorim.rio"
    ]

    static func isTerminal(bundleIdentifier: String?) -> Bool {
        bundleIdentifier.map(bundleIdentifiers.contains) ?? false
    }
}

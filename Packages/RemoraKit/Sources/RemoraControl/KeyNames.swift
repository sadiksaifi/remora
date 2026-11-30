/// The key and modifier names that `remora keyboard key` accepts, in the order its help lists them.
/// Ranges such as a-z stand for each name in them. A RemoraCore test checks that they cover exactly the keys PhysicalKey knows.
public enum KeyNames {
    public static let keys = [
        "a-z", "0-9", "f1-f24", "return", "escape", "tab", "space", "backspace", "delete", "insert", "up", "down", "left", "right", "home", "end",
        "pageup", "pagedown", "capslock", "numlock", "scrolllock", "printscreen", "pause", "contextmenu", "minus", "equal", "bracketleft",
        "bracketright", "backslash", "semicolon", "quote", "backquote", "comma", "period", "slash", "numpad0-numpad9", "numpadenter", "numpadadd",
        "numpadsubtract", "numpadmultiply", "numpaddivide", "numpaddecimal", "numpadequal", "numpadcomma", "audiovolumeup", "audiovolumedown",
        "audiovolumemute", "intlbackslash", "intlyen", "intlro", "lang1", "lang2", "convert", "nonconvert",
    ]
    public static let modifiers = ["ctrl", "alt", "shift", "meta", "controlright", "altright", "shiftright", "metaright"]

    /// Every name, with ranges expanded.
    public static var expanded: [String] {
        (keys + modifiers).flatMap { name -> [String] in
            switch name {
            case "a-z": "abcdefghijklmnopqrstuvwxyz".map(String.init)
            case "0-9": (0...9).map(String.init)
            case "f1-f24": (1...24).map { "f\($0)" }
            case "numpad0-numpad9": (0...9).map { "numpad\($0)" }
            default: [name]
            }
        }
    }
}

import SwiftUI

/// A menu item with a checkmark when it is the current choice, with an optional second line.
///
/// On iPhone and iPad a button with the checkmark as its image. The Mac hides a menu item's
/// image, so there it is a Toggle, whose checkmark the Mac does show. (A Toggle without an
/// image draws empty, dimmed rows in an iOS menu; a Picker in a Menu becomes a submenu on the Mac.)
struct MenuCheck: View {
    private let title: String
    private let subtitle: String?
    private let isOn: Bool
    private let action: () -> Void

    init(_ title: String, subtitle: String? = nil, isOn: Bool, action: @escaping () -> Void) {
        self.title = title
        self.subtitle = subtitle
        self.isOn = isOn
        self.action = action
    }

    var body: some View {
        #if targetEnvironment(macCatalyst)
        Toggle(isOn: Binding(get: { isOn }, set: { _ in action() })) {
            Text(title)
            if let subtitle { Text(subtitle) }
        }
        #else
        Button(action: action) {
            Text(title)
            if let subtitle { Text(subtitle) }
            if isOn { Image(systemName: "checkmark") }
        }
        #endif
    }
}

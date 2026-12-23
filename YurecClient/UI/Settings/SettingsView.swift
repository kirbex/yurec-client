import SwiftUI

struct SettingsView: View {
    var profileManager: ProfileManager = .shared

    var body: some View {
        TabView {
            ProfilesTabView(profileManager: profileManager)
                .tabItem {
                    Label("Profiles", systemImage: "doc.text")
                }

            GeneralTabView()
                .tabItem {
                    Label("General", systemImage: "gear")
                }
        }
        .padding(16)
        .frame(minWidth: 640, minHeight: 430)
    }
}

import SwiftUI

/// Root of the new Tweaks tab. Hosts the L1ght jailed tweak suite with the
/// Sileo look while the rest of the tabs keep their original Sileo behavior.
struct SileoJailedRootView: View {
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    NavigationView {
      TweaksView()
    }
    .navigationViewStyle(.stack)
    .onAppear {
      L1ghtKeepAlive.shared.start()
      L1ghtLifecycle.shared.didBecomeActive()
    }
    .onChange(of: scenePhase) { _, phase in
      switch phase {
      case .active:
        L1ghtLifecycle.shared.didBecomeActive()
      case .background:
        L1ghtLifecycle.shared.didEnterBackground()
      default:
        break
      }
    }
  }
}

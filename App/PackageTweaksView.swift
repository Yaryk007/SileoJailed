import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Manages JavaScript-capable `.deb` packages converted by SileoJailed.
/// Native dylib/MobileSubstrate packages are rejected with a clear message;
/// converted scripts run through JavaScriptCore + RemoteCall.
struct PackageTweaksView: View {
  @ObservedObject private var store = PackageTweakStore.shared
  @ObservedObject private var access = AccessController.shared

  @State private var showImporter = false
  @State private var isImporting = false
  @State private var showAlert = false
  @State private var resultMessage = ""
  @State private var activeIDs: Set<String> = []
  @State private var busyID: String?

  private let refreshTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

  var body: some View {
    List {
      Section {
        Button {
          showImporter = true
        } label: {
          Label(isImporting ? "Converting package…" : "Import .deb Package",
                systemImage: "square.and.arrow.down")
        }
        .disabled(isImporting)

        HStack(spacing: 8) {
          Image(systemName: access.isReady ? "checkmark.seal.fill" : "bolt.horizontal.circle")
            .foregroundStyle(access.isReady ? L1ghtTheme.mint : L1ghtTheme.accent)
          VStack(alignment: .leading, spacing: 2) {
            Text(access.isReady ? "Terminus access ready" : "Terminus access")
              .font(.subheadline)
            Text(access.isReady ? "Converted tweaks can be applied now." : access.message)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        if access.isWorking {
          ProgressView(value: access.progress)
        } else if !access.isReady {
          Button("Retry Preparation") {
            access.prepare()
          }
          .disabled(!DeviceGate.isSupported)
        }
      } header: {
        Text("Package Tweaks")
      } footer: {
        Text("Only packages carrying JavaScript tweak sources (for example Library/JailedTweaks/main.js and optional jailed-tweak.json) can be converted. Native .dylib / MobileSubstrate packages are rejected because they require code injection that this jailed build cannot provide. Archive contents are parsed in memory and never extracted to disk.")
      }

      Section("Converted Tweaks") {
        if store.tweaks.isEmpty {
          Text("No packages converted yet. Import a .deb from Files, or download one from a repository in Sileo and tap Install to convert it.")
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
          ForEach(store.tweaks) { tweak in
            packageRow(tweak)
          }
        }
      }

      if !resultMessage.isEmpty {
        Section("Last Result") {
          Text(resultMessage)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
    .navigationTitle("Package Tweaks")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear {
      refreshActive()
    }
    .onReceive(refreshTimer) { _ in
      refreshActive()
    }
    .onReceive(NotificationCenter.default.publisher(for: PackageTweakStore.didChangeNotification)) { _ in
      refreshActive()
    }
    .fileImporter(isPresented: $showImporter,
                  allowedContentTypes: [UTType(filenameExtension: "deb") ?? .data],
                  allowsMultipleSelection: true) { result in
      switch result {
      case .success(let urls):
        importURLs(urls)
      case .failure(let error):
        resultMessage = "Import failed: \(error.localizedDescription)"
        showAlert = true
      }
    }
    .alert("Package Tweaks", isPresented: $showAlert) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(resultMessage)
    }
  }

  private func packageRow(_ tweak: PackageTweak) -> some View {
    let active = activeIDs.contains(tweak.id)
    let busy = busyID == tweak.id
    return VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline) {
        VStack(alignment: .leading, spacing: 2) {
          Text(tweak.displayName).font(.headline)
          if !tweak.subtitle.isEmpty {
            Text(tweak.subtitle).font(.caption).foregroundStyle(.secondary)
          }
        }
        Spacer()
        if active {
          Label("Active", systemImage: "checkmark.circle.fill")
            .font(.caption)
            .foregroundStyle(L1ghtTheme.mint)
        }
      }
      if !tweak.summary.isEmpty {
        Text(tweak.summary)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(3)
      }
      Text("Entry: \(tweak.entryPath)")
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)

      HStack(spacing: 12) {
        Button {
          apply(tweak)
        } label: {
          Label(busy ? "Applying…" : (active ? "Re-apply" : "Apply"),
                systemImage: "play.circle.fill")
        }
        .buttonStyle(.borderedProminent)
        .disabled(busy || isImporting || !access.isReady)

        Button {
          store.stop(tweak)
          resultMessage = "Stopped \(tweak.displayName)."
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { refreshActive() }
        } label: {
          Label("Stop", systemImage: "stop.circle")
        }
        .buttonStyle(.bordered)
        .disabled(!active)

        Spacer()

        Button(role: .destructive) {
          store.remove(tweak)
          activeIDs.remove(tweak.id)
          resultMessage = "Removed \(tweak.displayName)."
        } label: {
          Label("Delete", systemImage: "trash")
        }
        .buttonStyle(.bordered)
        .disabled(busy)
      }
      .font(.caption)
    }
    .padding(.vertical, 4)
  }

  private func importURLs(_ urls: [URL]) {
    guard !urls.isEmpty else { return }
    isImporting = true
    resultMessage = ""
    DispatchQueue.global(qos: .userInitiated).async {
      var converted: [String] = []
      var failures: [String] = []
      for url in urls {
        do {
          let tweak = try PackageTweakStore.shared.importDeb(from: url, removeSource: false, announce: true)
          converted.append("\(tweak.displayName) → \(tweak.scriptFile)")
        } catch {
          failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
        }
      }
      DispatchQueue.main.async {
        isImporting = false
        var parts: [String] = []
        if !converted.isEmpty {
          parts.append("Converted \(converted.count) package\(converted.count == 1 ? "" : "s"):\n" + converted.joined(separator: "\n"))
        }
        if !failures.isEmpty {
          parts.append("Rejected:\n" + failures.joined(separator: "\n\n"))
        }
        resultMessage = parts.joined(separator: "\n\n")
        showAlert = true
        refreshActive()
      }
    }
  }

  private func apply(_ tweak: PackageTweak) {
    busyID = tweak.id
    resultMessage = "Applying \(tweak.displayName)…"
    store.apply(tweak) { ok, message in
      busyID = nil
      resultMessage = "\(tweak.displayName): \(ok ? "applied — " : "failed — ")\(message)"
      showAlert = true
      refreshActive()
    }
  }

  private func refreshActive() {
    var active = Set<String>()
    for tweak in store.tweaks where JailedTweakEngineHasActiveRun(tweak.id) {
      active.insert(tweak.id)
    }
    if active != activeIDs {
      activeIDs = active
    }
  }
}

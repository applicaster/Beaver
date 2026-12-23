//
//  RemoteStripView.swift
//  Beaver
//
//  D101: a TV remote pinned in the Log feed's detail pane, above the
//  player block, while the viewed live app runs on a kind of TV Beaver
//  drives, on another machine (View → TV Remote in Log Feed turns it off). A fixed set
//  of keys for one job, like D99's player block — not a runner for anything
//  (D91). D104: the TV's driver names it, says how it pairs, and hides what
//  its remote can't do. D105: the keys themselves are `RemoteControlsView`,
//  shared with the TV Remote window.
//

import SwiftUI

struct RemoteStripView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.openWindow) private var openWindow
    @AppStorage(RemoteStrip.visibleKey) private var enabled = true
    @State private var platform: String?
    @State private var host: String?
    /// The kind of remote found for the TV `target` names.
    @State private var found: (target: String, driver: RemoteDriver)?
    @State private var model: RemoteStripModel?

    private var liveSessionId: Int64? {
        env.viewingSessionId.flatMap { env.isLive($0) ? $0 : nil }
    }

    /// The viewed app's TV, by address and platform; nil when there is none to drive.
    private var target: String? {
        guard RemoteStrip.isShown(enabled: enabled, isLive: liveSessionId != nil, platform: platform, host: host),
              let host, let platform else { return nil }
        return "\(platform) \(host)"
    }

    /// The TV the strip drives, and its kind; nil when it doesn't show, or the kind isn't known yet.
    private var shown: (host: String, driver: RemoteDriver)? {
        guard let target, let host, let found, found.target == target else { return nil }
        return (host, found.driver)
    }

    /// Changes when the strip drives another TV, or the same address as another kind of TV.
    private var shownKey: String? { shown.map { "\($0.driver.id) \($0.host)" } }

    var body: some View {
        // A VStack, not a Group: a hidden Group's .task never runs (see PlayerControlsView).
        VStack(spacing: 0) {
            if let model, model.host == shown?.host, model.driver.id == shown?.driver.id, model.state != nil {
                Divider()
                HStack(alignment: .top, spacing: 4) {
                    // Another TV is another view: text typed for the last one (often a password) doesn't follow.
                    RemoteControlsView(model: model, layout: .strip).id(shownKey)
                    Button { openRemoteWindow(model) } label: { Image(systemName: "macwindow") }
                        .buttonStyle(.borderless)
                        .help("Open this TV in the TV Remote window")
                        .accessibilityLabel("Open this TV in the TV Remote window")
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
        // The viewed session's platform (the storage harvest may change it) and address.
        .task(id: liveSessionId) {
            platform = nil
            host = nil
            guard let id = liveSessionId else { return }
            let changes = await env.store.changes()
            host = await env.host(of: id)
            platform = try? await env.store.sessions().first { $0.id == id }?.platform
            for await change in changes {
                if case .sessionUpdated(let session) = change, session.id == id { platform = session.platform }
            }
        }
        // Showing never prompts. It touches the network only for a platform with two kinds of remote and neither stored for
        // the TV (Android TV, D107): one probe of those two says which.
        .task(id: target) {
            guard let target, let host else { return }
            // Subscribed before the probe, so nothing falls between them.
            let changes = env.remotes.changes()
            if let driver = await env.remotes.driver(forSession: platform, at: host), !Task.isCancelled { found = (target, driver) }
            // Paired the other way, in the TV Remote window or by an agent: the strip follows. Only what is stored counts
            // here: a probe could disturb the pairing the TV shows a code for.
            for await _ in changes {
                if let driver = try? await env.remotes.driver(for: host, platform: platform, explicit: nil), !Task.isCancelled {
                    found = (target, driver)
                }
            }
        }
        // The first state is the key store's.
        .task(id: shownKey) {
            model?.stop()
            model = nil
            guard let shown else { return }
            let m = RemoteStripModel(remotes: env.remotes, host: shown.host, driver: shown.driver)
            model = m
            await m.refresh()
            await m.watch()
        }
        .onDisappear { model?.stop() }
    }

    /// The window drives a TV on the list, so an unpaired one gets on it.
    private func openRemoteWindow(_ model: RemoteStripModel) {
        Task {
            guard let tv = try? await env.remotes.save(model.host, driver: model.driver.id) else { return }
            UserDefaults.standard.set(tv.host, forKey: RemoteWindowView.selectedKey)
            openWindow(id: RemoteWindowView.id)
        }
    }
}

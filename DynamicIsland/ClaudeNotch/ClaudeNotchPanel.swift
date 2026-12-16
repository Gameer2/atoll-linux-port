/*
 * Atoll (DynamicIsland) — Claude notch bridge
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * A black card that grows out of the notch for Claude status, approvals,
 * done alerts and usage warnings. It only exists on screen while it has
 * something to show; otherwise Atoll's own notch is untouched.
 */

import AppKit
import Combine
import SwiftUI

@MainActor
final class ClaudeNotchPanelController {
    static let shared = ClaudeNotchPanelController()

    private var panel: NSPanel?
    private var cancellables: Set<AnyCancellable> = []
    private let store = ClaudeNotchStore.shared

    private init() {}

    func start() {
        guard panel == nil else { return }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 4)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: ClaudeNotchCard(store: store, notchHeight: Self.notchHeight))
        self.panel = panel

        // Only approvals use this panel; every other agent alert is a pill inside
        // Atoll's own notch. The panel also steps aside while Atoll shows a HUD
        // (volume, brightness, …), so the two never draw on top of each other.
        store.$approvals.combineLatest(DynamicIslandViewCoordinator.shared.$sneakPeek.map(\.show).removeDuplicates())
            .receive(on: RunLoop.main)
            .sink { [weak self] approvals, hudShowing in
                self?.layout(hasApproval: !approvals.isEmpty, hudShowing: hudShowing)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.layout(hasApproval: !self.store.approvals.isEmpty, hudShowing: DynamicIslandViewCoordinator.shared.sneakPeek.show)
            }
            .store(in: &cancellables)
    }

    static var notchScreen: NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main
    }

    static var notchHeight: CGFloat {
        let top = notchScreen?.safeAreaInsets.top ?? 0
        return top > 0 ? top : 24
    }

    private func layout(hasApproval: Bool, hudShowing: Bool) {
        guard let panel, let screen = Self.notchScreen else { return }
        guard hasApproval, !hudShowing else {
            panel.orderOut(nil)
            return
        }
        let size = CGSize(width: 460, height: Self.notchHeight + 132)
        let frame = NSRect(
            x: screen.frame.midX - size.width / 2,
            y: screen.frame.maxY - size.height,
            width: size.width,
            height: size.height
        )
        panel.setFrame(frame, display: true, animate: panel.isVisible)
        panel.orderFrontRegardless()
    }
}

// MARK: - Views

private struct ClaudeNotchShape: Shape {
    var radius: CGFloat = 22
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - radius, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - radius), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

struct ClaudeNotchCard: View {
    @ObservedObject var store: ClaudeNotchStore
    let notchHeight: CGFloat

    private let claudeOrange = Color(red: 0.85, green: 0.47, blue: 0.34)

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: notchHeight)
            Group {
                if let approval = store.approvals.first {
                    approvalView(approval)
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ClaudeNotchShape().fill(Color.black))
        .foregroundStyle(.white)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: store.approvals)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: store.banner)
    }

    private func approvalView(_ approval: ClaudeApproval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.yellow)
                Text("\(approval.agent.name) wants to \(approval.tool.lowercased())")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if store.approvals.count > 1 {
                    Text("+\(store.approvals.count - 1) more").font(.system(size: 11)).foregroundStyle(.gray)
                }
                Text(approval.project).font(.system(size: 11)).foregroundStyle(.gray).lineLimit(1)
            }
            Text(approval.detail)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(2)
                .truncationMode(.tail)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.1)))
            HStack(spacing: 8) {
                Button("Ask in app") { store.askInApp(approval) }
                    .buttonStyle(NotchButtonStyle(kind: approval.canApproveHere ? .quiet : .secondary))
                if !approval.canApproveHere {
                    Text("Too long to check here")
                        .font(.system(size: 11))
                        .foregroundStyle(.gray)
                }
                Spacer()
                Button("Deny") { store.deny(approval) }
                    .buttonStyle(NotchButtonStyle(kind: .secondary))
                if approval.canApproveHere {
                    Button("Approve") { store.approve(approval) }
                        .buttonStyle(NotchButtonStyle(kind: .primary))
                }
            }
        }
    }

    static func open(_ agent: NotchAgent) {
        for id in agent.appBundleIDs {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
                app.activate()
                return
            }
        }
    }
}

private struct NotchButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, quiet }
    let kind: Kind

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: kind == .primary ? .semibold : .regular))
            .padding(.horizontal, kind == .quiet ? 4 : 14)
            .padding(.vertical, 5)
            .foregroundStyle(kind == .primary ? Color.black : (kind == .quiet ? Color.gray : Color.white))
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(kind == .primary ? Color.white : (kind == .secondary ? Color.white.opacity(0.14) : Color.clear))
            )
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

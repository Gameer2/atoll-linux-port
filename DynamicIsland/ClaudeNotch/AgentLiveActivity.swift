/*
 * Atoll (DynamicIsland) — Claude notch bridge
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * A brief pill in the closed notch for agent moments: the step in progress,
 * "finished", "waiting for you" and the usage warning. It sits in Atoll's own
 * closed-notch chain, so volume, brightness and other HUDs replace it instead
 * of drawing on top of it.
 */

import SwiftUI

struct AgentLiveActivity: View {
    @EnvironmentObject var vm: DynamicIslandViewModel
    @ObservedObject var store = ClaudeNotchStore.shared

    private static let claudeOrange = Color(red: 0.85, green: 0.47, blue: 0.34)
    private static let labelFont = NSFont.systemFont(ofSize: 12, weight: .semibold)

    var body: some View {
        if let banner = store.banner {
            HStack(spacing: 0) {
                leading(banner)
                    .frame(width: wingWidth, height: wingHeight)
                Rectangle()
                    .fill(Color.black)
                    .frame(width: centerWidth)
                trailing(banner)
                    .frame(width: labelWidth(banner), height: wingHeight)
            }
            .frame(height: vm.effectiveClosedNotchHeight)
            .contentShape(Rectangle())
            .onTapGesture {
                if banner.kind != .status { ClaudeNotchCard.open(banner.agent) }
                store.dismissBanner()
            }
            .transition(.blurReplace.animation(.interactiveSpring(dampingFraction: 1.2)))
            .id(banner.id)
        }
    }

    // MARK: - Wings

    @ViewBuilder
    private func leading(_ banner: ClaudeBanner) -> some View {
        let tint = banner.agent == .codex ? Color.white : Self.claudeOrange
        switch banner.kind {
        case .status:
            ZStack {
                Circle().stroke(tint.opacity(0.25), lineWidth: 2)
                Circle()
                    .trim(from: 0, to: progress(banner))
                    .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 13, height: 13)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.system(size: 13))
        case .waiting:
            Image(systemName: "bubble.left.fill").foregroundStyle(tint).font(.system(size: 12))
        case .warning:
            Image(systemName: "gauge.with.dots.needle.67percent").foregroundStyle(.orange).font(.system(size: 13))
        }
    }

    private func trailing(_ banner: ClaudeBanner) -> some View {
        HStack(spacing: 6) {
            Text(banner.title)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
            if !banner.subtitle.isEmpty {
                Text(banner.subtitle)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.gray)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 6)
        .padding(.trailing, 10)
    }

    // MARK: - Layout

    private var wingHeight: CGFloat { max(vm.effectiveClosedNotchHeight - 10, 20) }
    private var wingWidth: CGFloat { max(vm.effectiveClosedNotchHeight - 6, 26) }

    private var centerWidth: CGFloat {
        vm.notchState == .closed && vm.notchSize.width > 0 ? vm.notchSize.width : vm.closedNotchSize.width
    }

    private func labelWidth(_ banner: ClaudeBanner) -> CGFloat {
        let text = banner.title + (banner.subtitle.isEmpty ? "" : "  " + banner.subtitle)
        let width = (text as NSString).size(withAttributes: [.font: Self.labelFont]).width + 26
        return min(max(width, wingWidth), 230)
    }

    private func progress(_ banner: ClaudeBanner) -> CGFloat {
        let parts = banner.subtitle.split(separator: "/").compactMap { Double($0) }
        guard parts.count == 2, parts[1] > 0 else { return 0.5 }
        return CGFloat(parts[0] / parts[1])
    }
}

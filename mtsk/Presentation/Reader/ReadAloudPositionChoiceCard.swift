import SwiftUI
import UIKit

/// 「上次听到」和「现在读到」位置不同的选择项。
struct ReadAloudPositionChoice: Identifiable, Equatable {
    let id = UUID()
    let resume: ReadAloudProgressEntry
    let listenTitle: String
    let readingTitle: String
    var resumesPausedSession = false
}

/// “从哪里开始听？”：听书记录和阅读位置不同时让用户选。
/// 居中的卡片加遮罩，不再用系统动作面板，避免压在听书面板和工具栏上。
struct ReadAloudPositionChoiceCard: View {
    let choice: ReadAloudPositionChoice
    let onResume: () -> Void
    let onFromReading: () -> Void
    let onCancel: () -> Void
    @State private var rememberChoice = false
    @AppStorage(ReadAloudPositionPreference.defaultsKey) private var positionPreference = ReadAloudPositionPreference.ask

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture(perform: onCancel)

            VStack(spacing: 0) {
                VStack(spacing: 6) {
                    Text("从哪里开始听？")
                        .appChromeFont(size: 17, weight: .semibold)
                    Text("听书进度和当前阅读位置不同")
                        .appChromeFont(size: 13)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 20)
                .padding(.bottom, 14)

                row(
                    icon: "headphones",
                    title: "继续上次听到的",
                    subtitle: choice.listenTitle,
                    identifier: "reader.speech.choice.resume",
                    action: {
                        if rememberChoice { positionPreference = .lastListened }
                        onResume()
                    }
                )
                Divider().padding(.leading, 56)
                row(
                    icon: "book",
                    title: "从现在读到的开始",
                    subtitle: choice.readingTitle,
                    identifier: "reader.speech.choice.reading",
                    action: {
                        if rememberChoice { positionPreference = .currentReading }
                        onFromReading()
                    }
                )
                Divider()
                Toggle("记住此选择", isOn: $rememberChoice)
                    .appChromeFont(size: 14)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("reader.speech.choice.remember")
                Divider()
                Button(action: onCancel) {
                    Text("取消")
                        .appChromeFont(size: 16)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("reader.speech.choice.cancel")
            }
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(.systemBackground))
            )
            .padding(.horizontal, 32)
            .frame(maxWidth: 420)
        }
    }

    private func row(icon: String, title: String, subtitle: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .appChromeFont(size: 20)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .appChromeFont(size: 16, weight: .medium)
                    Text(subtitle)
                        .appChromeFont(size: 13)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }
}

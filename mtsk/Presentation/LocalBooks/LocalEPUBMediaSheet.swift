//
//  LocalEPUBMediaSheet.swift
//  mtsk
//
//  Native AVKit fullscreen/expanded sheet sharing the live AVPlayer from LocalEPUBPlaybackController.
//

import AVFoundation
import AVKit
import SwiftUI

struct LocalEPUBMediaPresentation: Identifiable, Equatable {
    let media: LocalBookPublicationChapter.MediaData
    let url: URL
    let chapterPath: String

    var id: String { "\(chapterPath)|\(media.id)|\(url.path)" }
}

private struct NativeAVPlayerController: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = false
        controller.showsPlaybackControls = true
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: ()) {
        uiViewController.player = nil
    }
}

struct LocalEPUBMediaSheet: View {
    let presentation: LocalEPUBMediaPresentation
    let onOpenOriginal: () -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var playback = LocalEPUBPlaybackController.shared

    var body: some View {
        if presentation.media.kind == .audio, #available(iOS 16.0, *) {
            content.presentationDetents([.medium, .large])
        } else {
            content
        }
    }

    private var content: some View {
        CompatibleNavigationRoot {
            Group {
                if let failureMessage = playback.failureMessage {
                    AppPageStateView(
                        kind: .error,
                        title: presentation.media.kind == .audio ? "无法直接播放音频" : "无法直接播放视频",
                        message: failureMessage,
                        systemImage: presentation.media.kind == .audio ? "waveform.slash" : "video.slash",
                        actionTitle: "在原书中打开",
                        action: onOpenOriginal
                    )
                    .padding(AppSpacing.standard)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let player = playback.player {
                    if presentation.media.kind == .video {
                        NativeAVPlayerController(player: player)
                            .background(Color.black)
                            .ignoresSafeArea(edges: .bottom)
                    } else {
                        NativeAVPlayerController(player: player)
                            .frame(height: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .padding(AppSpacing.standard)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    AppPageStateView(kind: .loading, title: "正在加载媒体…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(presentation.media.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("原书页面", action: onOpenOriginal)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .accessibilityIdentifier("local.reader.media.close")
                }
            }
        }
    }
}

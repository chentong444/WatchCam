import AVKit
import SwiftUI

/// 录像列表：播放、分享、删除保存在本机的录像。
struct RecordingsView: View {
    @EnvironmentObject private var server: CameraServer
    @Environment(\.dismiss) private var dismiss
    @State private var playing: RecordingItem?
    @State private var pendingDelete: RecordingItem?

    var body: some View {
        ZStack {
            Color.wcBg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("录像")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(Color.wcText)
                        Text(server.recordings.isEmpty ? "还没有录像" : "共 \(server.recordings.count) 个 · 保存在本机")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.wcText3)
                    }
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Text("完成")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.wcAccentInk)
                            .frame(height: 36)
                            .padding(.horizontal, 14)
                            .background(Color.wcAccentSoft)
                            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 12)

                if server.recordings.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "film.stack")
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(Color.wcText3)
                        Text("在网页端点击「开始录像」")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.wcText)
                        Text("录像会保存在这台手机的 Documents/Recordings 目录，可在这里播放、分享或删除。")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.wcText3)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 36)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(server.recordings) { item in
                                recordingRow(item)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 28)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .fullScreenCover(item: $playing) { item in
            RecordingPlayerView(item: item)
        }
        .alert(
            "删除这段录像？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            )
        ) {
            Button("删除", role: .destructive) {
                if let item = pendingDelete {
                    server.deleteRecording(item)
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text(pendingDelete.map { "\($0.displayName) · \($0.sizeText)，删除后无法恢复。" } ?? "")
        }
    }

    private func recordingRow(_ item: RecordingItem) -> some View {
        HStack(spacing: 10) {
            Button {
                playing = item
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color.wcSurface2)
                        Image(systemName: "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.wcAccentInk)
                    }
                    .frame(width: 42, height: 42)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.displayName)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Color.wcText)
                        Text("\(item.durationText) · \(item.sizeText)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color.wcText3)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ShareLink(item: item.url) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.wcText2)
                    .frame(width: 38, height: 38)
                    .background(Color.wcSurface2)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                pendingDelete = item
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.wcRec)
                    .frame(width: 38, height: 38)
                    .background(Color.wcRec.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .wcCard(radius: 16)
    }
}

/// 全屏播放一段录像。
struct RecordingPlayerView: View {
    let item: RecordingItem
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer

    init(item: RecordingItem) {
        self.item = item
        _player = State(initialValue: AVPlayer(url: item.url))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VideoPlayer(player: player)
                .ignoresSafeArea()
            VStack {
                HStack {
                    Button {
                        player.pause()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Text(item.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.55))
                        .clipShape(Capsule())
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                Spacer()
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { player.play() }
        .onDisappear { player.pause() }
    }
}

import SwiftUI
import UIKit

struct UploadRowView: View {
    @EnvironmentObject private var manager: UploadManager
    let item: UploadItem

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            thumbnail

            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Text(item.kind.displayName)
                    Text("·")
                    Text(ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file))
                    Text("·")
                    Text(Self.statusText(item.status, progress: item.progress))
                        .foregroundStyle(statusColor)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

                if item.status == .uploading || item.status == .paused || item.status == .failed {
                    ProgressView(value: item.progress)
                        .tint(statusColor)
                }

                if let error = item.lastError, item.status == .failed || item.status == .uploading {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 0)

            actionButton
        }
        .padding(.vertical, 2)
    }

    private var thumbnail: some View {
        Group {
            if let url = manager.thumbnailURL(for: item),
               let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: item.kind == .image ? "photo" : "video")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 56, height: 56)
        .background(Color.secondary.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private var actionButton: some View {
        switch item.status {
        case .uploading:
            Button {
                manager.pause(item.id)
            } label: {
                Image(systemName: "pause.circle.fill")
                    .font(.title2)
            }
            .buttonStyle(.borderless)
        case .queued, .paused:
            Button {
                manager.start(item.id)
            } label: {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
            }
            .buttonStyle(.borderless)
        case .failed:
            Button {
                manager.start(item.id)
            } label: {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .font(.title2)
            }
            .buttonStyle(.borderless)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(.green)
        }
    }

    private var statusColor: Color {
        switch item.status {
        case .uploading: return .blue
        case .queued: return .secondary
        case .paused: return .orange
        case .failed: return .red
        case .completed: return .green
        }
    }

    private static func statusText(_ status: UploadStatus, progress: Double) -> String {
        switch status {
        case .queued:
            return "等待中"
        case .uploading:
            return "上传中 \(Int(progress * 100))%"
        case .paused:
            return "已暂停"
        case .failed:
            return "失败"
        case .completed:
            return "已完成"
        }
    }
}

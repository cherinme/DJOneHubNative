import SwiftUI

/// 通话记录弹窗
struct CallHistoryView: View {
    @EnvironmentObject private var store: DashboardStore
    @EnvironmentObject private var attentionStore: AttentionStore
    @EnvironmentObject private var callRecorder: CallRecorderStore
    @Environment(\.dismiss) private var dismiss

    /// 待确认删除的单条记录
    @State private var pendingDelete: CallRecord?
    /// 是否确认清空全部
    @State private var confirmClear = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("通话记录").font(.headline)
                Spacer()
                if !store.callHistory.isEmpty {
                    Button("清空", role: .destructive) {
                        confirmClear = true
                    }
                    .controlSize(.small)
                }
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }
            .padding(14)

            Divider()

            if store.callHistory.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "phone")
                        .font(.largeTitle)
                        .foregroundStyle(.tertiary)
                    Text("暂无通话记录")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(store.callHistory) { record in
                    let matchedRecording = callRecorder.recording(matching: record)
                    CallHistoryRow(
                        record: record,
                        recording: matchedRecording,
                        isPlayingRecording: matchedRecording != nil
                            && callRecorder.playingRecordingID == matchedRecording?.id
                            && callRecorder.isPlaying,
                        onToggleRecording: {
                            if let matchedRecording {
                                callRecorder.togglePlayback(matchedRecording)
                            }
                        },
                        onDelete: {
                            pendingDelete = record
                        }
                    )
                }
                .listStyle(.inset)
            }
        }
        .frame(width: 480, height: 440)
        .confirmationDialog(
            "删除这条通话记录？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { record in
            Button("删除", role: .destructive) {
                store.deleteCallRecord(record.id)
            }
            Button("取消", role: .cancel) {}
        } message: { record in
            Text("号码：\(record.callbackNumber ?? "未知号码")")
        }
        .confirmationDialog("清空全部通话记录？", isPresented: $confirmClear) {
            Button("清空", role: .destructive) {
                store.clearCallHistory()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除全部 \(store.callHistory.count) 条通话记录，此操作不可恢复。")
        }
        .onAppear {
            attentionStore.setViewingCalls(true)
            store.loadCallHistory()
            callRecorder.reloadRecordings()
        }
        .onDisappear {
            attentionStore.setViewingCalls(false)
            callRecorder.stopPlayback()
        }
    }
}

/// 单条通话记录
struct CallHistoryRow: View {
    let record: CallRecord
    var recording: CallRecordingItem? = nil
    var isPlayingRecording: Bool = false
    var onToggleRecording: (() -> Void)? = nil
    var onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(record.callbackNumber ?? "未知号码")
                    .font(.callout)
                    .textSelection(.enabled)
                Text(record.startedAt.formatted(date: .abbreviated, time: .standard))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if recording != nil, let onToggleRecording {
                Button {
                    onToggleRecording()
                } label: {
                    Image(systemName: isPlayingRecording ? "pause.circle.fill" : "waveform.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help(isPlayingRecording ? "暂停通话录音" : "播放本次通话录音")
            }

            if record.isIncoming {
                Text(record.isMissed ? "未接" : "已接")
                    .font(.caption.bold())
                    .foregroundStyle(record.isMissed ? Color.red : Color.green)
            }

            Text(durationText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            Button {
                onDelete()
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("删除这条记录")
        }
        .padding(.vertical, 2)
    }

    private var iconName: String {
        if record.isMissed { return "phone.arrow.down.left.fill" }
        return record.isIncoming ? "phone.arrow.down.left" : "phone.arrow.up.right"
    }

    private var iconColor: Color {
        if record.isMissed { return .red }
        return record.isIncoming ? .green : .orange
    }

    private var durationText: String {
        guard record.duration > 0 else { return "-" }
        let minutes = record.duration / 60
        let seconds = record.duration % 60
        return minutes > 0 ? "\(minutes)分\(seconds)秒" : "\(seconds)秒"
    }
}

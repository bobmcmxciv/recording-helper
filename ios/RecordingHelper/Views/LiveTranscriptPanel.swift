import SwiftUI

struct LiveTranscriptPanel: View {
    let recorder: Recorder
    @State private var followLatest = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("实时转写 · 草稿", systemImage: "text.bubble")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !followLatest {
                    Button("回到最新") { followLatest = true }
                        .font(.caption)
                }
            }
            Text(recorder.liveStatus)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("live-transcript-status")
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(recorder.liveText.isEmpty ? "开始说话后，文字会显示在这里。停止录音后会生成最终转写。" : recorder.liveText)
                            .font(.body)
                            .lineSpacing(5)
                            .foregroundStyle(recorder.liveText.isEmpty ? .secondary : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("live-transcript")
                        Color.clear.frame(height: 1).id("transcript-end")
                    }
                }
                .defaultScrollAnchor(.bottom)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 48
                } action: { _, atBottom in
                    followLatest = atBottom
                }
                .onChange(of: recorder.liveText) { _, _ in
                    if followLatest { proxy.scrollTo("transcript-end", anchor: .bottom) }
                }
                .onChange(of: followLatest) { _, follow in
                    if follow { proxy.scrollTo("transcript-end", anchor: .bottom) }
                }
            }
            .frame(minHeight: 100)
        }
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 20)
    }
}

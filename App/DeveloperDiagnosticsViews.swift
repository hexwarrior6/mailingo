import EmailCore
import SwiftUI

/// 开发者模式专属控件：调试引擎控制条、保真度与缓存指标条、以及可折叠的分段明细表。
///
/// 从 `EmailInspectionView` 拆出，让主阅读界面保持紧凑清晰。
extension EmailInspectionView {

    var developerControlStrip: some View {
        HStack(spacing: 10) {
            Picker("引擎", selection: $model.engineChoice) {
                ForEach(InspectorModel.EngineChoice.allCases) { choice in
                    Text(choice.label).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(minWidth: 190, idealWidth: 220, maxWidth: 250)

            if let message = model.currentMessage {
                Text("id \(message.id)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button("导入 .eml…") { isImporting = true }
                .controlSize(.small)

            Button("自检") {
                Task { await model.runDiagnostics(allowDownloadTrigger: true) }
            }
            .controlSize(.small)
            .disabled(model.inspection == nil)
            .help("运行翻译链路自检并写入 translation-selftest.log")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    func developerSummaryBar(_ inspection: EmailInspection) -> some View {
        developerSummary(inspection)
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func developerSummary(_ inspection: EmailInspection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip("原始 MIME \(model.sourceBytes) B", color: .blue)
                    chip("提取 \(inspection.segments.count) 段", color: .blue)
                    chip("改动 \(inspection.fidelity.changedSegmentCount) 段", color: .blue)
                    chip(
                        inspection.fidelity.nonTextBytesIdentical ? "非文本字节一致" : "非文本字节被改动",
                        color: inspection.fidelity.nonTextBytesIdentical ? .green : .red
                    )
                    chip(
                        inspection.fidelity.tagSequenceIdentical ? "标签序列一致" : "标签序列被改动",
                        color: inspection.fidelity.tagSequenceIdentical ? .green : .red
                    )
                    if inspection.usedPlainTextFallback {
                        chip("纯文本回退", color: .orange)
                    }

                    let orphanCount = inspection.segments.filter(\.isContextlessOrphan).count
                    if orphanCount > 0 {
                        chip(orphanChipLabel(count: orphanCount), color: .orange)
                    }

                    if let cache = cacheChip {
                        chip(cache.label, color: cache.color)
                    }
                }
            }

            Text(inspection.fidelity.detail)
                .font(.caption)
                .foregroundStyle(.secondary)

            if !inspection.decoded.structureSummary.isEmpty {
                Text(inspection.decoded.structureSummary.joined(separator: "   |   "))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }
        }
    }

    private var cacheChip: (label: String, color: Color)? {
        switch model.cacheStatus {
        case .unknown: nil
        case .hit: ("缓存命中", .green)
        case .missed: ("缓存未命中", .secondary)
        case .stored: ("已写入缓存", .blue)
        case .bypassed: ("已绕过缓存", .orange)
        case .skippedSameLanguage: ("已是目标语言（跳过）", .teal)
        }
    }

    private func orphanChipLabel(count: Int) -> String {
        model.skipsContextlessOrphans
            ? "跳过 \(count) 段孤立片段"
            : "\(count) 段孤立片段（交给引擎翻）"
    }

    func segmentsTable(_ inspection: EmailInspection) -> some View {
        Table(inspection.segments) {
            TableColumn("#") { segment in
                Text("\(segment.id)").monospacedDigit()
            }
            .width(36)

            TableColumn("类型") { segment in
                Text(segment.kind.rawValue)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .width(80)

            TableColumn("上下文") { segment in
                Text(segment.ancestorTags.suffix(3).joined(separator: " › "))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .width(140)

            TableColumn("原文") { segment in
                Text(segment.sourceText).lineLimit(2).textSelection(.enabled)
            }
        }
    }

    func segmentsToggleBar(count: Int) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                isSegmentsVisible.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isSegmentsVisible ? "chevron.down" : "chevron.up")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)

                Text("片段明细")
                    .font(.system(size: 12, weight: .semibold))
                Text("\(count)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Spacer()

                Text(isSegmentsVisible ? "收起" : "展开")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .buttonStyle(.plain)
        .background(Color(nsColor: .controlBackgroundColor))
        .help(isSegmentsVisible ? "收起片段明细" : "展开片段明细")
    }

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}

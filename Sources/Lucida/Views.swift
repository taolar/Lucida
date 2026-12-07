import SwiftUI
import UniformTypeIdentifiers
import LucidaCore

private enum Layout {
    static let windowWidth: CGFloat = 736
    static let labelWidth: CGFloat = 86
    static let fieldWidth: CGFloat = 492
    static let actionWidth: CGFloat = 96
    static let colGap: CGFloat = 10
    static let rowSpacing: CGFloat = 7
    static let pairFieldWidth: CGFloat = (fieldWidth - labelWidth - colGap * 2) / 2
}

struct LucidaMainView: View {
    @ObservedObject var vm: AppViewModel
    @State private var isDropTargeted = false

    var body: some View {
        Group {
            if vm.isRunning || vm.isFinished {
                progressView
            } else {
                configFormView
            }
        }
        .frame(width: Layout.windowWidth)
        .background(Color(nsColor: .windowBackgroundColor))
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard !vm.isRunning, let first = providers.first else { return false }
            _ = first.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    Task { @MainActor in vm.selectStandaloneFolder(url) }
                }
            }
            return true
        }
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.accentColor.opacity(isDropTargeted ? 0.75 : 0), lineWidth: 2)
                .padding(3)
                .allowsHitTesting(false)
        )
        .sheet(isPresented: $vm.showSelectionSheet) {
            SelectionListSheet(
                title: vm.isLightroomConnected ? "Lightroom 本次选中的 \(vm.previewPhotoPaths.count) 张照片" : "本场共 \(vm.previewPhotoPaths.count) 张原片",
                paths: vm.previewPhotoPaths,
                isLightroomConnected: vm.isLightroomConnected,
                onRefresh: { vm.refreshFromLightroom() }
            )
        }
    }

    // MARK: - 自上而下三列对齐配置表单（仿照旧版 Panel.lua 人体工学流，零隐藏设置弹窗）
    private var configFormView: some View {
        VStack(alignment: .leading, spacing: Layout.rowSpacing) {
            // 顶部基础信息区：项目目录 + 当前选片
            pathRow(
                label: "项目目录",
                text: Binding(
                    get: { vm.projectDirectory },
                    set: { vm.updateProjectDirectoryFromInput($0) }
                ),
                placeholder: "选择或拖入 CreatingVault 场次目录…",
                enabled: true
            ) {
                if let u = vm.chooseFolderPanel(title: "选择项目目录") {
                    vm.selectStandaloneFolder(u)
                }
            }

            formRow(label: "当前选片") {
                HStack(spacing: 8) {
                    if vm.isLightroomConnected {
                        Text("Lightroom 已选 \(vm.selectedCount) 张")
                            .font(.system(size: 12.5, weight: .medium))
                        if let cam = vm.project?.cameraName {
                            Text(cam)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
                        }
                        Button("同步选片") {
                            vm.refreshFromLightroom()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11.5))
                    } else if let proj = vm.project {
                        Text("独立目录模式 · \(proj.cameraName)（\(vm.previewPhotoPaths.count) 张原片）")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.primary)
                    } else {
                        Text("未选片（可从 Lightroom 唤起或直接拖入场次目录）")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    gpsStatusPill
                }
            } accessory: {
                Button("确认选片") {
                    vm.showSelectionSheet = true
                }
                .frame(width: Layout.actionWidth)
                .controlSize(.regular)
            }

            // 01 定位标签
            sectionHeader("01", "定位标签", isOn: $vm.config.geotagEnabled)
            pathRow(
                label: "GPX 轨迹",
                text: $vm.gpxPath,
                placeholder: "自动匹配场次根目录 .gpx，或手动选择…",
                enabled: vm.config.geotagEnabled
            ) {
                if let u = vm.chooseGpxPanel() {
                    vm.gpxPath = u.path
                    vm.runGPSPrecheck()
                }
            }
            formRow(label: "处理范围", enabled: vm.config.geotagEnabled) {
                Picker("", selection: $vm.config.geotagScope) {
                    Text(vm.selectedCount > 0 ? "当前选片（\(vm.selectedCount) 张）" : "当前选片").tag(GeotagScope.selected)
                    Text("本场全部原片").tag(GeotagScope.projectAll)
                }
                .labelsHidden()
                .frame(width: Layout.fieldWidth, alignment: .leading)
                .disabled(!vm.config.geotagEnabled)
            } accessory: {
                Text(vm.config.timezone)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: Layout.actionWidth, alignment: .leading)
            }

            // 02 智能降噪
            sectionHeader("02", "智能降噪", isOn: $vm.config.denoiseEnabled)
            formRow(label: "降噪模型", enabled: vm.config.denoiseEnabled) {
                Picker("", selection: $vm.config.denoiseModel) {
                    ForEach(DenoiseModel.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .labelsHidden()
                .frame(width: Layout.fieldWidth, alignment: .leading)
                .disabled(!vm.config.denoiseEnabled)
            } accessory: {
                Text("光学矫正关闭")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: Layout.actionWidth, alignment: .leading)
            }
            formRow(label: "明亮度", enabled: vm.config.denoiseEnabled) {
                HStack(spacing: Layout.colGap) {
                    numericField(value: $vm.config.denoiseLuminance, range: 0...100, step: 5, enabled: vm.config.denoiseEnabled)
                        .frame(width: Layout.pairFieldWidth)
                    Text("增强细节")
                        .font(.system(size: 12.5))
                        .foregroundStyle(vm.config.denoiseEnabled ? .primary : .secondary)
                        .frame(width: Layout.labelWidth, alignment: .trailing)
                    numericField(value: $vm.config.denoiseDetails, range: -100...100, step: 5, enabled: vm.config.denoiseEnabled)
                        .frame(width: Layout.pairFieldWidth)
                }
            } accessory: {
                Text("0–100 / ±100")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .frame(width: Layout.actionWidth, alignment: .leading)
            }
            pathRow(
                label: "DNG 目录",
                text: $vm.denoisedDirectory,
                placeholder: "<器材>/denoised",
                enabled: vm.config.denoiseEnabled
            ) {
                if let u = vm.chooseFolderPanel(title: "选择 DNG 降噪目录", initial: URL(fileURLWithPath: vm.denoisedDirectory), canCreate: true) {
                    vm.denoisedDirectory = u.path
                }
            }

            // 03 导出成片
            sectionHeader("03", "导出成片", isOn: $vm.config.exportEnabled)
            formRow(label: "色彩空间", enabled: vm.config.exportEnabled) {
                HStack(spacing: Layout.colGap) {
                    Picker("", selection: $vm.config.colorSpace) {
                        ForEach(OutputColorSpace.allCases) { cs in
                            Text(cs.label).tag(cs)
                        }
                    }
                    .labelsHidden()
                    .frame(width: Layout.pairFieldWidth)
                    .disabled(!vm.config.exportEnabled)

                    Text("HEIC 质量")
                        .font(.system(size: 12.5))
                        .foregroundStyle(vm.config.exportEnabled ? .primary : .secondary)
                        .frame(width: Layout.labelWidth, alignment: .trailing)

                    numericField(value: $vm.config.heicQuality, range: 1...100, step: 5, enabled: vm.config.exportEnabled)
                        .frame(width: Layout.pairFieldWidth)
                }
            } accessory: {
                Text("% · 1:1 原色")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: Layout.actionWidth, alignment: .leading)
            }
            pathRow(
                label: "输出目录",
                text: $vm.finalDirectory,
                placeholder: "<器材>/final",
                enabled: vm.config.exportEnabled || vm.config.importPhotosEnabled
            ) {
                if let u = vm.chooseFolderPanel(title: "选择成片输出目录", initial: URL(fileURLWithPath: vm.finalDirectory), canCreate: true) {
                    vm.finalDirectory = u.path
                }
            }

            // 04 刷新实例 ID
            sectionHeader("04", "刷新实例 ID", isOn: $vm.config.refreshInstanceIDEnabled)
            formRow(label: "应用范围", enabled: vm.config.refreshInstanceIDEnabled) {
                Picker("", selection: $vm.config.instanceIDScope) {
                    ForEach(InstanceIDScope.allCases) { scope in
                        Text(scope.label).tag(scope)
                    }
                }
                .labelsHidden()
                .frame(width: Layout.fieldWidth, alignment: .leading)
                .disabled(!vm.config.refreshInstanceIDEnabled)
            } accessory: {
                Text("保纳秒时间")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: Layout.actionWidth, alignment: .leading)
            }
            let customFolderOn = vm.config.refreshInstanceIDEnabled && vm.config.instanceIDScope == .customFolder
            pathRow(
                label: "自定义目录",
                text: $vm.customInstanceIDFolder,
                placeholder: "仅当应用范围选择「自定义文件夹」时生效…",
                enabled: customFolderOn
            ) {
                if let u = vm.chooseFolderPanel(title: "选择要刷新实例 ID 的文件夹") {
                    vm.customInstanceIDFolder = u.path
                }
            }

            // 05 导入照片与 iCloud
            sectionHeader("05", "导入照片", isOn: $vm.config.importPhotosEnabled)
            formRow(label: "入库选项", enabled: vm.config.importPhotosEnabled) {
                HStack(spacing: 14) {
                    Toggle(isOn: $vm.config.autoAddToImportsAlbum) {
                        Text("正序归入 imports/\(vm.project?.shootName ?? "场次")")
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(!vm.config.importPhotosEnabled)
                    Spacer(minLength: 4)
                    Toggle("监看 iCloud 上云", isOn: $vm.config.monitorCloudEnabled)
                        .toggleStyle(.checkbox)
                }
                .font(.system(size: 12.5))
            } accessory: {
                Color.clear.frame(width: Layout.actionWidth, height: 1)
            }

            Divider().padding(.top, 4)

            // 底部操作栏
            HStack(spacing: 10) {
                if let err = vm.errorMessage {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                } else {
                    Text("已勾选 \(vm.config.enabledStages.count) 项处理步骤")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("取消") {
                    vm.shutdown()
                    NSApp.terminate(nil)
                }
                .keyboardShortcut(.cancelAction)
                .frame(minWidth: 78)

                Button("开始处理") {
                    vm.startPipeline()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .frame(minWidth: 104)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    // MARK: - 进度视图（仿照旧版「成片助手 · 处理进度」清晰直观布局）
    private var progressView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(vm.project?.shootName ?? "Lucida · 明室")
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(vm.statusHeadline)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(vm.isFinished ? (vm.runSucceeded ? Color.primary : Color.red) : Color.primary)
                Spacer()
                Text("总用时 \(formatDuration(vm.elapsedSeconds))")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
            }

            ForEach(vm.stages, id: \.stage) { item in
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(item.stage.numberLabel)  \(item.stage.title)")
                        .font(.system(size: 13, weight: .semibold))

                    ProgressBarTrack(fraction: item.fraction, state: item.state)
                        .frame(height: 7)

                    Text(metricLine(for: item))
                        .font(.system(size: 12))
                        .foregroundStyle(item.state == .skipped ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 8) {
                        Text("位置")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, alignment: .leading)
                        Text(item.destination.isEmpty ? "—" : item.destination)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
            }

            if let err = vm.errorMessage {
                Divider()
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                    Text(err)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
            }

            HStack(spacing: 10) {
                Spacer()
                if vm.isRunning {
                    Button("停止后续步骤") {
                        vm.cancelPipeline()
                    }
                    .frame(minWidth: 124)
                } else {
                    Button("返回配置") {
                        vm.isFinished = false
                        vm.errorMessage = nil
                        vm.runGPSPrecheck()
                    }
                    .frame(minWidth: 92)
                    Button("关闭") {
                        vm.shutdown()
                        NSApp.terminate(nil)
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .frame(minWidth: 92)
                }
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    // MARK: - 对齐行构造器
    private func sectionHeader(_ number: String, _ title: String, isOn: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider().padding(.top, 2)
            Toggle(isOn: isOn) {
                Text("\(number)  \(title)")
                    .font(.system(size: 13, weight: .semibold))
            }
            .toggleStyle(.checkbox)
        }
    }

    private func formRow<Content: View, Accessory: View>(
        label: String,
        enabled: Bool = true,
        @ViewBuilder content: () -> Content,
        @ViewBuilder accessory: () -> Accessory
    ) -> some View {
        HStack(alignment: .center, spacing: Layout.colGap) {
            Text(label)
                .font(.system(size: 12.5))
                .foregroundStyle(enabled ? .primary : .secondary)
                .frame(width: Layout.labelWidth, alignment: .trailing)
            content()
                .frame(width: Layout.fieldWidth, alignment: .leading)
            accessory()
                .frame(width: Layout.actionWidth, alignment: .leading)
        }
    }

    private func pathRow(
        label: String,
        text: Binding<String>,
        placeholder: String,
        enabled: Bool,
        onBrowse: @escaping () -> Void
    ) -> some View {
        formRow(label: label, enabled: enabled) {
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .disabled(!enabled)
        } accessory: {
            Button("选择…", action: onBrowse)
                .frame(width: Layout.actionWidth)
                .disabled(!enabled)
        }
    }

    private func numericField(value: Binding<Int>, range: ClosedRange<Int>, step: Int, enabled: Bool) -> some View {
        HStack(spacing: 4) {
            TextField("", value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .multilineTextAlignment(.trailing)
                .disabled(!enabled)
            Stepper("", value: value, in: range, step: step)
                .labelsHidden()
                .disabled(!enabled)
        }
    }

    @ViewBuilder
    private var gpsStatusPill: some View {
        if vm.project != nil {
            if vm.gpsPrecheck.checking {
                Text("扫描定位中…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else if vm.gpsPrecheck.total > 0 {
                let allTagged = vm.gpsPrecheck.missing == 0
                let color: Color = allTagged ? .green : (vm.gpxPath.isEmpty ? .secondary : .orange)
                let text = allTagged
                    ? "定位完整 \(vm.gpsPrecheck.tagged)/\(vm.gpsPrecheck.total)"
                    : "缺 \(vm.gpsPrecheck.missing) 张定位"
                Text(text)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(color)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(color.opacity(0.12), in: Capsule())
            }
        }
    }

    private func metricLine(for item: StageProgress) -> String {
        if item.state == .skipped { return "本次关闭" }
        if item.state == .pending { return "等待开始" }
        var parts: [String] = [item.state.label]
        if item.total > 0 {
            let pct = Int((item.fraction * 100.0).rounded())
            parts.append("\(pct)%")
        }
        if let start = item.startedAt {
            let elapsed = max(0, Int((item.endedAt ?? Date()).timeIntervalSince(start)))
            parts.append("已用 \(formatDuration(elapsed))")
            if item.state == .done || item.state == .warning {
                parts.append("剩余 00:00")
            } else if item.done > 0 && item.total > item.done {
                let rate = Double(item.done) / max(0.5, Double(elapsed))
                let eta = Int(ceil(Double(item.total - item.done) / max(0.01, rate)))
                parts.append("剩余 \(formatDuration(eta))")
            }
        }
        if !item.throughput.isEmpty {
            parts.append(item.throughput)
        }
        if !item.detail.isEmpty && item.detail != item.state.label {
            parts.append(item.detail)
        }
        return parts.joined(separator: "  ·  ")
    }

    private func formatDuration(_ sec: Int) -> String {
        let s = max(0, sec)
        if s >= 3600 {
            return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
        }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

private struct ProgressBarTrack: View {
    let fraction: Double
    let state: StageState

    var body: some View {
        GeometryReader { geo in
            let fillColor: Color = {
                switch state {
                case .done: return Color(red: 0.20, green: 0.78, blue: 0.35)
                case .warning: return .orange
                case .failed, .cancelled: return .red
                case .running: return .accentColor
                default: return .clear
                }
            }()
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.11))
                Capsule()
                    .fill(fillColor)
                    .frame(width: max(0, geo.size.width * min(1, max(0, fraction))))
                    .animation(.easeOut(duration: 0.2), value: fraction)
            }
        }
    }
}

private struct SelectionListSheet: View {
    let title: String
    let paths: [String]
    let isLightroomConnected: Bool
    let onRefresh: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if isLightroomConnected {
                    Button("同步 Lightroom 最新选片") {
                        onRefresh()
                    }
                    .controlSize(.small)
                }
            }

            Divider()

            if paths.isEmpty {
                Text("当前没有可显示的照片。")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(paths.enumerated()), id: \.offset) { idx, path in
                            HStack(spacing: 8) {
                                Text(String(format: "%03d", idx + 1))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28, alignment: .trailing)
                                Text(path)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .textSelection(.enabled)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                    .padding(4)
                }
                .frame(minHeight: 160, maxHeight: 360)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.10)))
            }

            HStack {
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .frame(minWidth: 80)
            }
        }
        .padding(18)
        .frame(width: 660)
    }
}

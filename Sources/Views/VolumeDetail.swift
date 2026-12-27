import SwiftUI

struct VolumeDetail: View {
    let disk: DiskInfo
    let operating: Bool
    let batch: Bool
    let result: VolumeOperationResult?
    let openFolder: (MountedFolder) -> Void
    let onOperation: (VolumeOperation) -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    let showSettings: () -> Void
    let drive: ExternalDrive?
    let location: String?
    let showDrive: (ExternalDrive) -> Void

    private var metadata: String {
        guard disk.hasConfirmedInformation else { return "名称取自目标文件夹" }
        var parts = [disk.fileSystemType, disk.device].compactMap { $0 }.filter { !$0.isEmpty }
        if disk.canUnmount, disk.fileSystemType == "NTFS" {
            parts.append(disk.isVolumeWritable.map { $0 ? "可读写" : "只读" } ?? "写入状态未确认")
        }
        return (disk.isStateConfirmed ? "" : "上次查询  ·  ") + parts.joined(separator: "  ·  ")
    }

    var body: some View {
        let remount = disk.needsRemount
        ScrollView {
            VStack(alignment: .leading, spacing: remount || !disk.isStateConfirmed ? 18 : 28) {
                HStack(spacing: 20) {
                    DriveArtwork(active: disk.canUnmount)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(disk.displayName)
                            .font(.system(size: 25, weight: .bold))
                            .lineLimit(1).truncationMode(.middle).help(disk.displayName)
                        Text(metadata).font(.system(size: 13, weight: .medium))
                            .foregroundColor(.secondary).lineLimit(1).help(metadata)
                        status
                    }
                    Spacer(minLength: 0)
                    actions(remount: remount)
                }
                if let reason = disk.queryFailureMessage {
                    Label(reason + (disk.hasConfirmedInformation ? "。上次查询结果仅供参考。" : ""),
                          systemImage: "info.circle")
                        .foregroundColor(.secondary).textSelection(.enabled)
                } else if remount {
                    Label {
                        Text("卷已挂载到其他位置。重新挂载会先卸载，再尝试挂载到目标目录。")
                    } icon: {
                        Image(systemName: "arrow.triangle.2.circlepath").foregroundColor(.orange)
                    }
                }
                if let usage = disk.usage, disk.hasConfirmedInformation {
                    VolumeUsage(usage: usage, historical: !disk.isStateConfirmed)
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("挂载信息").font(.system(size: 15, weight: .semibold))
                    VStack(spacing: 0) {
                        infoRow("target", "目标挂载点", disk.mountPoint) {
                            Button(action: onEdit) { Text("编辑").buttonHitArea() }
                                .buttonStyle(.link)
                                .disabled(operating || batch).accessibilityLabel("编辑目标挂载点")
                        }
                        Divider()
                        infoRow("folder", disk.isStateConfirmed || !disk.hasConfirmedInformation ? "实际挂载点" : "上次挂载点",
                                actualMount, muted: !disk.canUnmount) {
                            if let folder = MountedFolder(disk, drive: drive) {
                                OpenMountedFolderButton(folder: folder, action: openFolder)
                                    .disabled(operating || batch)
                            } else if disk.canUnmount {
                                Button {} label: { Text("打开").buttonHitArea() }
                                    .buttonStyle(.link).disabled(true)
                                    .help("无法核实卷与硬盘的对应关系，请刷新外置硬盘。")
                            }
                        }
                        Divider()
                        infoRow("number", "卷 UUID", disk.uuid) {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(disk.uuid, forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .frame(width: 36, height: 36)
                                    .buttonSurface()
                            }
                            .buttonStyle(.plain).foregroundColor(.secondary)
                            .help("复制卷 UUID").accessibilityLabel("复制卷 UUID")
                        }
                    }
                    .padding(.horizontal, 18)
                    .background(Color.secondary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.17)))
                }
                if let drive = drive {
                    Button { showDrive(drive) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "externaldrive").foregroundColor(.blue)
                            Text("所在硬盘").foregroundColor(.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(drive.name).lineLimit(1).truncationMode(.middle)
                                if let location = location {
                                    Text(location).font(.caption).foregroundColor(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                            Text(drive.capacity).foregroundColor(.secondary)
                            Image(systemName: "chevron.right").foregroundColor(.secondary)
                        }
                        .padding(14)
                        .background(Color.secondary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                        .buttonSurface(cornerRadius: 12)
                    }.buttonStyle(.plain)
                }
                if let result = result {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("上次操作").font(.headline)
                        Label(result.message, systemImage: result.success ? "checkmark.circle" : "exclamationmark.circle")
                            .foregroundColor(result.success ? .secondary : .orange)
                            .textSelection(.enabled)
                        if result.authorizationDenied {
                            Button(action: showSettings) { Text("检查挂载授权").buttonHitArea() }
                                .buttonStyle(.link)
                        }
                    }
                }
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 24)
        }
    }

    private var actualMount: String {
        guard disk.hasConfirmedInformation else { return disk.offline ? "离线" : "未确认" }
        return disk.currentMount.isEmpty || disk.currentMount == "-" ? "未挂载" : disk.currentMount
    }

    private var status: some View {
        HStack(spacing: 5) {
            Circle().fill(disk.stateColor).frame(width: 6, height: 6)
            Text(disk.stateLabel).font(.system(size: 12, weight: .medium))
        }
        .fixedSize()
        .padding(.vertical, 3).padding(.horizontal, 9)
        .background(disk.stateColor.opacity(0.12), in: Capsule())
    }

    @ViewBuilder private func actions(remount: Bool) -> some View {
        HStack(spacing: 12) {
            if operating {
                ProgressView().controlSize(.small)
                Text("处理中…").foregroundColor(.secondary)
            } else if disk.canMount || remount {
                Button { onOperation(remount ? .remount : .mount) } label: {
                    Label(remount ? "重新挂载" : "挂载", systemImage: remount ? "arrow.triangle.2.circlepath" : "externaldrive")
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
            } else if disk.canUnmount {
                Button { onOperation(.unmount) } label: {
                    Label("卸载", systemImage: "eject.fill").contentShape(Rectangle())
                }
                .buttonStyle(.bordered).controlSize(.large)
            }
            Menu {
                if remount { Button("卸载") { onOperation(.unmount) } }
                Button("编辑目标挂载点…", action: onEdit)
                Divider()
                Button("移除挂载配置…", role: .destructive, action: onDelete)
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 19))
                    .frame(width: 30, height: 30)
                    .buttonSurface()
            }
            .actionMenuStyle()
            .menuIndicator(.hidden)
            .help("更多操作").accessibilityLabel("更多操作")
        }
        .disabled(operating || batch)
        .fixedSize()
    }

    private func infoRow<Trailing: View>(_ icon: String, _ label: String, _ value: String, muted: Bool = false,
                                         @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 15)).frame(width: 19).foregroundColor(.secondary)
            Text(label).foregroundColor(.secondary).frame(width: 82, alignment: .leading)
            Text(value).font(.system(.body, design: .monospaced))
                .foregroundColor(muted ? .secondary : .primary)
                .lineLimit(2).truncationMode(.middle).help(value).textSelection(.enabled)
            Spacer(minLength: 0)
            trailing().fixedSize()
        }
        .frame(minHeight: 52)
    }
}

struct OpenMountedFolderButton: View {
    let folder: MountedFolder
    let action: (MountedFolder) -> Void

    var body: some View {
        Button { action(folder) } label: { Text("打开").buttonHitArea() }
            .buttonStyle(.link)
            .fixedSize()
            .help("在 Finder 中打开 " + folder.path)
            .accessibilityLabel("在 Finder 中打开实际挂载点")
            .accessibilityValue(folder.path)
    }
}

private struct VolumeUsage: View {
    let usage: String
    let historical: Bool

    // df -h may use different units for each value. Use its reported percentage directly.
    private var percent: Int? {
        guard let suffix = usage.split(separator: " ").last,
              suffix.hasPrefix("("), suffix.hasSuffix("%)"),
              let value = Int(suffix.dropFirst().dropLast(2)), (0...100).contains(value) else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(historical ? "上次空间用量" : "存储空间").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let percent = percent, let range = usage.range(of: " (", options: .backwards) {
                    Text("已用 " + usage[..<range.lowerBound]).foregroundColor(.secondary).monospacedDigit()
                    Text("\(percent)%").fontWeight(.semibold).foregroundColor(historical ? .secondary : .blue)
                } else {
                    Text(usage).foregroundColor(.secondary)
                }
            }
            if let percent = percent {
                StorageUsageBar(fraction: Double(percent) / 100, historical: historical).frame(height: 8)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct StorageUsageBar: View {
    let fraction: Double
    var historical = false

    var body: some View {
        GeometryReader { size in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.13))
                Capsule().fill(LinearGradient(colors: historical ? [.gray] : [.blue, .cyan], startPoint: .leading, endPoint: .trailing))
                    .frame(width: size.size.width * CGFloat(fraction))
            }
        }
        .accessibilityHidden(true)
    }
}

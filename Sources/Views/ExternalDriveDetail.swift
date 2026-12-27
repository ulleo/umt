import SwiftUI

struct ExternalDriveDetail: View {
    let drive: ExternalDrive
    let inventory: ExternalInventory
    let addedUUIDs: Set<String>
    let busy: Bool
    let loading: Bool
    let mountingDevice: String?
    let mount: (DriveVolume) -> Void
    let openFolder: (MountedFolder) -> Void
    let openVolume: (String) -> Void
    let addVolume: (String) -> Void
    let locate: () -> Void
    @State private var metrics = false

    private var health: DriveHealth? { drive.health }
    private var enclosure: DriveEnclosure? { inventory.enclosure(of: drive) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 18) {
                    if enclosure == nil {
                        PortableArtwork(solidState: drive.solidState)
                    } else {
                        DriveArtwork(active: true)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(drive.name).font(.title2.bold()).textSelection(.enabled)
                        let kind = drive.solidState.map { $0 ? "固态硬盘" : "机械硬盘" }
                        Text([drive.capacity, kind, health?.rpm.map { "\($0) RPM" }, drive.device]
                            .compactMap { $0 }.joined(separator: " · "))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
                if drive.mountState == .mounted {
                    DriveUsage(drive: drive)
                }
                if drive.mountState != .unmounted {
                    HStack {
                        heading("硬盘健康")
                        Spacer()
                        if loading && health == nil {
                            ProgressView().controlSize(.small)
                        } else {
                            DriveStatus(status: drive.status)
                        }
                    }
                    panel { healthPanel }
                }
                heading("包含的卷")
                panel {
                    if let volumes = drive.visibleVolumes, !volumes.isEmpty {
                        ForEach(volumes) { volume in
                            if volume.id != volumes.first?.id { Divider() }
                            volumeRow(volume)
                        }
                    } else {
                        Text(drive.volumes == nil ? "暂时无法读取卷信息" : "未检测到可识别的卷")
                            .foregroundColor(.secondary).padding(.vertical, 14)
                    }
                }
                heading("设备信息")
                panel {
                    if enclosure != nil {
                        HStack {
                            Image(systemName: "externaldrive.connected.to.line.below")
                            Text(inventory.location(of: drive))
                            Spacer()
                            Button(action: locate) { Text("定位硬盘").buttonHitArea() }
                                .buttonStyle(.link)
                        }
                        .padding(.vertical, 11)
                        Divider()
                    } else if let usb = drive.usb {
                        info("USB 设备", usb.name)
                        Divider()
                    }
                    info("连接协议", drive.connection)
                    if let firmware = health?.firmware {
                        Divider()
                        info("固件版本", firmware)
                    }
                }
            }
            .padding(.horizontal, 30).padding(.vertical, 20)
        }
    }

    @ViewBuilder private var healthPanel: some View {
        if let health = health {
            let details: [(String, String?)] = [
                ("重映射扇区", health.reallocatedSectors.map { $0.formatted() }),
                ("待处理扇区", health.pendingSectors.map { $0.formatted() }),
                ("离线不可校正扇区", health.offlineUncorrectableSectors.map { $0.formatted() }),
                ("接口 CRC 错误", health.interfaceCRCErrors.map { $0.formatted() }),
                ("累计读取量", health.bytesRead.map { "约 " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .decimal) }),
                ("累计写入量", health.bytesWritten.map { "约 " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .decimal) })
            ]
            let hasDetails = health.status != .unknown || details.contains { $0.1 != nil }
            let hasSummary = health.temperature != nil || health.hours != nil || health.powerCycles != nil
            if hasSummary {
                HStack(spacing: 0) {
                    metric(health.temperature, unit: "°C", label: "温度")
                    Divider()
                    metric(health.hours, unit: "小时", label: "累计通电")
                    Divider()
                    metric(health.powerCycles, unit: "次", label: "通电次数")
                }
                .padding(.vertical, 12)
            } else if !hasDetails {
                Text("当前连接未提供可用的 S.M.A.R.T. 数据").foregroundColor(.secondary).padding(.vertical, 14)
            }
            if health.status == .warning {
                Label("设备报告 S.M.A.R.T. 警告", systemImage: "exclamationmark.triangle")
                    .foregroundColor(.orange).padding(.vertical, 8)
            }
            if let pending = health.pendingSectors, pending > 0 {
                Label("检测到 \(pending) 个待处理扇区", systemImage: "exclamationmark.triangle")
                    .foregroundColor(.orange).padding(.vertical, 8)
            }
            if hasDetails {
                if hasSummary || drive.status == .warning { Divider() }
                Button { metrics.toggle() } label: {
                    HStack(spacing: 6) {
                        Text("S.M.A.R.T. 指标").fontWeight(.medium)
                        Spacer()
                        Text(metrics ? "收起" : "展开").foregroundColor(.accentColor)
                        Image(systemName: metrics ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold)).foregroundColor(.accentColor)
                    }
                    .padding(.horizontal, 6)
                    .frame(minHeight: 40)
                    .buttonSurface()
                }
                .buttonStyle(.plain)
                .padding(.horizontal, -6)
                .accessibilityLabel("S.M.A.R.T. 指标")
                .accessibilityValue(metrics ? "已展开" : "已收起")
                if metrics {
                    Divider()
                    info("设备报告", health.status.label)
                    ForEach(details, id: \.0) { label, value in
                        if let value = value {
                            Divider()
                            info(label, value)
                        }
                    }
                }
            }
        } else {
            Text(loading ? "正在读取健康信息…" : "健康信息未确认").foregroundColor(.secondary).padding(.vertical, 14)
        }
    }

    private func volumeRow(_ volume: DriveVolume) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "folder").font(.title3).foregroundColor(.blue)
            VStack(alignment: .leading, spacing: 4) {
                Text(volume.name).font(.headline).lineLimit(1).help(volume.name)
                let state = volume.mounted.map { $0 ? "已挂载" : "未挂载" } ?? "状态未确认"
                Text([volume.fileSystem, volume.device, state].compactMap { $0 }.joined(separator: " · "))
                    .foregroundColor(.secondary).font(.caption)
            }
            Spacer()
            if let folder = MountedFolder(volume, driveID: drive.id) {
                OpenMountedFolderButton(folder: folder, action: openFolder)
                    .disabled(busy)
            } else if drive.mountCandidates.contains(volume) {
                if mountingDevice == volume.device {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("正在挂载“\(volume.name)”")
                } else {
                    Button { mount(volume) } label: { Text("挂载").buttonHitArea() }
                        .buttonStyle(.link).fixedSize()
                        .disabled(busy || loading)
                        .help("将“\(volume.name)”挂载到 macOS 选择的默认位置，不更改挂载配置。")
                        .accessibilityLabel("挂载“\(volume.name)”（\(volume.device)）")
                }
            }
            if let uuid = volume.uuid {
                if !inventory.hasCompleteVolumes {
                    Text("卷归属未确认").foregroundColor(.secondary)
                } else if inventory.owner(of: uuid) == nil {
                    Text("卷 UUID 重复").foregroundColor(.orange)
                } else if addedUUIDs.contains(uuid) {
                    Button { openVolume(uuid) } label: { Text("查看卷详情").buttonHitArea() }
                        .buttonStyle(.link)
                } else if volume.format != nil {
                    Button("添加到我的卷…") { addVolume(uuid) }.disabled(busy || loading)
                } else {
                    Text("暂不支持添加").foregroundColor(.secondary)
                }
            } else {
                Text("缺少卷 UUID").foregroundColor(.secondary)
            }
        }.padding(.vertical, 12)
    }

    private func metric(_ number: Int?, unit: String, label: String) -> some View {
        VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(number.map { $0.formatted() } ?? "—").font(.title2.weight(.semibold)).monospacedDigit()
                if number != nil { Text(unit).font(.caption).foregroundColor(.secondary) }
            }
            Text(label).font(.caption).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: 15, weight: .semibold)).padding(.top, 5)
    }

    private func info(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundColor(.secondary)
            Spacer()
            Text(value).textSelection(.enabled)
        }.padding(.vertical, 10)
    }

    private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 15)
            .background(Color.secondary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.17)))
    }
}

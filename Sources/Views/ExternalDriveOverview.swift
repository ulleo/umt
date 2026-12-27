import SwiftUI

private let mountControlWidth: CGFloat = 52
private let cardActionSize: CGFloat = 30
private let cardActionInset: CGFloat = 2
private let mountActionInset: CGFloat = 5

struct ExternalDriveOverview: View {
    enum Reveal: Hashable { case top, drive(UInt64) }

    let inventory: ExternalInventory
    let loading: Bool
    let error: String?
    let delayed: Bool
    @Binding var reveal: Reveal?
    let canRequestDriveAction: Bool
    let ejectingDriveID: UInt64?
    let mountingDevice: String?
    let mount: (ExternalDrive, DriveVolume) -> Void
    let eject: (ExternalDrive) -> Void
    let select: (ExternalDrive) -> Void
    @State private var expanded: Set<UInt64> = []

    private var groups: [DriveEnclosure] { inventory.enclosures }
    private var groupIDs: [UInt64] { groups.map(\.id) }

    var body: some View {
        if inventory.drives.isEmpty {
            VStack(spacing: 12) {
                if loading {
                    ProgressView("正在读取外置硬盘…")
                } else {
                    DriveArtwork(active: false)
                    Text(error ?? "未检测到外置硬盘").font(.title3.bold())
                    Text("请检查设备连接后刷新。").foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if delayed {
                            Label("健康信息读取超时或正在占用，本轮已停止查询。", systemImage: "clock")
                                .font(.callout).foregroundColor(.secondary)
                        }
                        if !groups.isEmpty {
                            HStack {
                                heading("硬盘柜", count: groups.count)
                                Spacer()
                                if groups.count > 1 {
                                    let all = expanded.count == groups.count
                                    Button {
                                        expanded = all ? [] : Set(groupIDs)
                                    } label: {
                                        Text(all ? "全部收起" : "全部展开").buttonHitArea()
                                    }
                                    .buttonStyle(.link)
                                }
                            }
                            VStack(spacing: 0) {
                                ForEach(groups) { group in
                                    if group.id != groups.first?.id { Divider() }
                                    enclosure(group, reader: reader).id(group.id)
                                }
                            }
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.25)))
                            if groups.contains(where: { $0.portCount != nil }) {
                                Label("USB 端口编号可能与机身盘位不同。灰色虚线表示未检测到设备。", systemImage: "info.circle")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                        }
                        if !inventory.direct.isEmpty {
                            heading("直连硬盘", count: inventory.direct.count)
                                .padding(.top, groups.isEmpty ? 0 : 8)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 178), spacing: 10)], spacing: 10) {
                                ForEach(inventory.direct) { drive in
                                    tile(drive, portable: true)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 24).padding(.vertical, 20)
                    .id(Reveal.top)
                }
                .task(id: reveal) {
                    guard let target = reveal else { return }
                    guard case .drive(let id) = target, let drive = inventory.drives.first(where: { $0.id == id }),
                          let group = inventory.enclosure(of: drive) else {
                        if target == .top { reader.scrollTo(Reveal.top, anchor: .top) }
                        reveal = nil
                        return
                    }
                    expanded.insert(group.id)
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    reader.scrollTo(id, anchor: .center)
                    do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
                    reveal = nil
                }
            }
            .onAppear { updateGroups(groupIDs) }
            .onChange(of: groupIDs, perform: updateGroups)
        }
    }

    private func updateGroups(_ ids: [UInt64]) {
        expanded = ids.count == 1 ? Set(ids) : expanded.intersection(ids)
    }

    private func heading(_ name: String, count: Int) -> some View {
        HStack(spacing: 8) {
            Text(name).font(.system(size: 15, weight: .semibold))
            Text("\(count)").monospacedDigit().foregroundColor(.secondary)
        }
    }

    private func enclosure(_ group: DriveEnclosure, reader: ScrollViewProxy) -> some View {
        let open = expanded.contains(group.id)
        let duplicate = inventory.hasDuplicateName(group)
        return VStack(spacing: 0) {
            Button {
                if open {
                    expanded.remove(group.id)
                } else {
                    expanded.insert(group.id)
                    DispatchQueue.main.async { reader.scrollTo(group.id, anchor: .top) }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.caption.bold()).foregroundColor(.secondary).frame(width: 12)
                    EnclosureArtwork(ports: group.portCount)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(group.name).font(.system(size: 14, weight: .semibold)).lineLimit(1).help(group.name)
                        let drive = group.drives.first
                        let detail = duplicate ? drive?.device : drive?.usb?.enclosureLink
                        Text("\(group.drives.count) 块硬盘" + (detail.map { " · " + $0 } ?? ""))
                            .font(.caption).foregroundColor(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if group.portCount != nil {
                        portMap(group).frame(minWidth: 143, maxWidth: 210)
                    }
                    summary(group).frame(width: 92, alignment: .trailing)
                }
                .padding(.horizontal, 13).padding(.vertical, 14)
                .buttonSurface(cornerRadius: 10)
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "已展开" : "已收起")
            if open {
                let slots = group.slots
                let columns = slots.count == 6 || slots.count == 3 ? 3 : 4
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 9), count: columns), spacing: 9) {
                    ForEach(slots.indices, id: \.self) { index in
                        if let drive = slots[index] {
                            tile(drive, port: group.portCount == nil ? nil : index + 1)
                                .id(drive.id)
                        } else {
                            tile(nil, port: index + 1)
                        }
                    }
                }
                .padding(.horizontal, 13).padding(.bottom, 14)
            }
        }
    }

    private func tile(_ drive: ExternalDrive?, port: Int? = nil, portable: Bool = false) -> some View {
        let candidates = drive?.mountState == .unmounted ? drive?.mountCandidates ?? [] : []
        return DriveTile(drive: drive, port: port, portable: portable, hasMountControl: !candidates.isEmpty,
                         highlighted: drive.map { reveal == .drive($0.id) } ?? false, select: select)
            .overlay(alignment: .topTrailing) {
                if let drive, drive.mountState == .mounted {
                    Button { eject(drive) } label: {
                        if ejectingDriveID == drive.id {
                            ProgressView().controlSize(.small).frame(width: cardActionSize, height: cardActionSize)
                        } else {
                            Image(systemName: "eject.fill").font(.caption)
                                .frame(width: cardActionSize, height: cardActionSize).buttonSurface()
                        }
                    }
                    .buttonStyle(.plain).foregroundColor(.secondary)
                    .disabled(!canRequestDriveAction)
                    .help("推出“\(drive.name)”")
                    .accessibilityLabel("推出“\(drive.name)”（\(drive.device)）")
                    .padding(cardActionInset)
                } else if let drive, !candidates.isEmpty {
                    mountControl(drive, candidates: candidates)
                        .controlSize(.small)
                        .disabled(!canRequestDriveAction)
                        .padding(.horizontal, mountActionInset)
                        .padding(.vertical, cardActionInset)
                }
            }
    }

    @ViewBuilder private func mountControl(_ drive: ExternalDrive, candidates: [DriveVolume]) -> some View {
        if let volume = candidates.first(where: { $0.device == mountingDevice }) {
            ProgressView().frame(width: mountControlWidth, height: cardActionSize)
                .accessibilityLabel("正在挂载“\(volume.name)”")
        } else if candidates.count == 1, let volume = candidates.first {
            Button { mount(drive, volume) } label: {
                Text("挂载").font(.callout.weight(.medium)).foregroundColor(.accentColor)
                    .frame(width: mountControlWidth, height: cardActionSize).buttonSurface()
            }
            .buttonStyle(.plain)
            .help("将“\(volume.name)”挂载到 macOS 选择的默认位置，不更改挂载配置。")
            .accessibilityLabel("挂载“\(volume.name)”（\(volume.device)）")
        } else {
            Menu {
                ForEach(candidates) { volume in
                    Button("\(volume.name) · \(volume.device)") { mount(drive, volume) }
                }
            } label: {
                Text("挂载")
                    .menuLabelWithIndicator()
                    .frame(width: mountControlWidth, height: cardActionSize)
                    .buttonSurface()
            }
            .actionMenuStyle()
            .frame(width: mountControlWidth, height: cardActionSize)
            .help("选择要挂载的卷。macOS 将使用默认位置，不更改挂载配置。")
            .accessibilityLabel("选择“\(drive.name)”中要挂载的卷")
        }
    }

    private func portMap(_ group: DriveEnclosure) -> some View {
        let slots = group.slots
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 8), spacing: 3) {
            ForEach(slots.indices, id: \.self) { index in
                let drive = slots[index]
                let inactive = drive?.mountState.inactiveLabel
                let color = inactive != nil ? Color.secondary : drive?.status.tint ?? .secondary
                VStack(spacing: 3) {
                    Text("\(index + 1)").monospacedDigit().font(.caption)
                    if drive == nil {
                        Text("╌").frame(height: 3)
                    } else {
                        Capsule().frame(width: 9, height: 3)
                    }
                }
                .foregroundColor(color)
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("端口 \(index + 1)，" + (inactive ?? drive?.status.label ?? "未检测到设备"))
            }
        }
    }

    private func summary(_ enclosure: DriveEnclosure) -> some View {
        let group = enclosure.summary
        return VStack(alignment: .trailing, spacing: 5) {
            if group.warnings > 0 {
                Label("\(group.warnings) 块需关注", systemImage: "exclamationmark.triangle").foregroundColor(.orange)
            } else if group.unknown > 0 {
                Text("\(group.unknown) 块健康未知").foregroundColor(.secondary)
            } else if group.unmounted > 0 {
                Text("\(group.unmounted) 块未挂载").foregroundColor(.secondary)
            } else {
                DriveStatus(status: .normal)
            }
            if let temp = group.highestTemperature {
                Text("最高 \(temp) °C").foregroundColor(.secondary).monospacedDigit()
            }
        }
        .font(.system(size: 12, weight: .medium))
    }
}

/// Leave the action corner out of the detail button, even when a spinner replaces the action.
private struct DriveTileHitArea: Shape {
    let actionWidth: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        if actionWidth > 0 {
            path.addRect(CGRect(x: rect.maxX - actionWidth, y: rect.minY,
                                width: actionWidth, height: cardActionSize + 2 * cardActionInset))
        }
        return path
    }
}

private struct DriveTile: View {
    let drive: ExternalDrive?
    var port: Int?
    var portable = false
    let hasMountControl: Bool
    var highlighted = false
    let select: (ExternalDrive) -> Void
    @State private var hovered = false

    var body: some View {
        if let drive = drive {
            Button { select(drive) } label: { card }
                .buttonStyle(.plain)
                .onHover { hovered = $0 }
                .help(drive.name + " · " + drive.device)
        } else {
            card
        }
    }

    private var actionWidth: CGFloat {
        if hasMountControl { return mountControlWidth + 2 * mountActionInset }
        return drive?.mountState == .mounted ? cardActionSize + 2 * cardActionInset : 0
    }

    private var card: some View {
        let warning = drive?.status == .warning
        let color = hovered ? Color.blue : warning ? .orange : .secondary
        return VStack(spacing: 6) {
            HStack(spacing: 0) {
                if let port = port {
                    Text("端口 \(port)")
                } else if let drive = drive {
                    Text(portable ? drive.connection : drive.device)
                }
                if hasMountControl { Spacer(minLength: mountControlWidth) }
            }
            .font(.caption).foregroundColor(.secondary).lineLimit(1)
            .padding(.horizontal, hasMountControl ? 6 : 24)
            if portable {
                PortableArtwork(solidState: drive?.solidState)
            } else {
                PortArtwork(connected: drive != nil, warning: warning)
            }
            if let drive = drive {
                title(drive.name)
                Text(drive.capacity + " · " + drive.volumeSummary).lineLimit(1).font(.caption).foregroundColor(.secondary)
                if let label = drive.mountState.inactiveLabel {
                    Text(label).font(.system(size: 12, weight: .medium)).foregroundColor(.secondary)
                } else {
                    DriveUsage(drive: drive, compact: true)
                        .frame(maxWidth: 190, minHeight: 21).padding(.horizontal, 7)
                }
                if drive.mountState == .mounted || warning {
                    DriveStatus(status: drive.status, temperature: drive.health?.temperature)
                }
            } else {
                Text("未检测到设备").foregroundColor(.secondary).font(.caption).frame(height: 30)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 5).padding(.vertical, 11)
        .frame(maxWidth: .infinity, minHeight: portable ? 208 : 188, maxHeight: .infinity, alignment: .top)
        .background(color.opacity(hovered || warning ? 0.07 : drive == nil ? 0.045 : 0), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(color.opacity(hovered || warning ? 0.76 : 0.23)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: highlighted ? 2 : 0))
        .contentShape(DriveTileHitArea(actionWidth: actionWidth), eoFill: true)
    }

    private func title(_ name: String) -> some View {
        GeometryReader { area in
            let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
            let width = (name as NSString).size(withAttributes: [.font: font]).width
            let fits = width * 0.9 <= area.size.width
            Text(fits ? name : wrapped(name))
                .font(Font(font)).multilineTextAlignment(.center)
                .lineLimit(fits ? 1 : 2).minimumScaleFactor(0.9)
                .frame(width: area.size.width, height: area.size.height)
                .accessibilityLabel(name)
        }
        .frame(height: 30).padding(.horizontal, name.contains(" ") ? 7 : 0)
    }

    // Prefer a break near the middle so a short capacity suffix doesn't sit alone.
    private func wrapped(_ name: String) -> String {
        let middle = name.count / 2
        let breaks = name.indices.filter { name[$0] == " " || name[$0] == "-" }
        func distance(_ index: String.Index) -> Int {
            abs(name.distance(from: name.startIndex, to: index) - middle)
        }
        guard let index = breaks.min(by: { distance($0) < distance($1) }),
              distance(index) <= middle / 2 else {
            let split = name.index(name.startIndex, offsetBy: middle)
            return name[..<split] + "\n" + name[split...]
        }
        let next = name.index(after: index)
        return name[..<(name[index] == "-" ? next : index)] + "\n" + name[next...]
    }
}

struct DriveUsage: View {
    let drive: ExternalDrive
    var compact = false

    var body: some View {
        let usage = drive.usage
        VStack(spacing: compact ? 4 : 10) {
            HStack(alignment: .firstTextBaseline, spacing: compact ? 3 : 8) {
                if !compact {
                    Text("存储空间").font(.system(size: 15, weight: .semibold))
                    Spacer()
                }
                if let usage {
                    Text("已用 " + usage.usedText + (compact ? "" : " / " + drive.capacity))
                        .foregroundColor(.secondary)
                    if compact { Spacer(minLength: 0) }
                    Text(usage.percent).fontWeight(.semibold).foregroundColor(.blue)
                } else {
                    let partial = drive.visibleVolumes?.contains { $0.mounted == false } == true
                    Text(partial ? "部分卷未挂载" : "用量未确认").foregroundColor(.secondary)
                }
            }
            .font(compact ? .caption : .body).monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
            if let usage {
                StorageUsageBar(fraction: usage.fraction).frame(height: compact ? 5 : 8)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

extension ExternalDrive.MountState {
    var inactiveLabel: String? {
        switch self {
        case .mounted: return nil
        case .unmounted: return "未挂载"
        case .unknown: return "挂载状态未确认"
        }
    }
}

extension DriveHealth.Status {
    private var presentation: (tint: Color, label: String) {
        switch self {
        case .normal: return (.green, "正常")
        case .warning: return (.orange, "需关注")
        case .unknown: return (.secondary, "健康未知")
        }
    }

    var tint: Color { presentation.tint }
    var label: String { presentation.label }
}

struct DriveStatus: View {
    let status: DriveHealth.Status
    var temperature: Int?

    var body: some View {
        HStack(spacing: 4) {
            if status == .warning {
                Image(systemName: "exclamationmark.triangle")
            } else {
                Circle().frame(width: 6, height: 6)
            }
            if temperature == nil || status != .normal { Text(status.label) }
            if let temperature = temperature { Text("\(temperature) °C").monospacedDigit() }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundColor(status.tint)
    }
}

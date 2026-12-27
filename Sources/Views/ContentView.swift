import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var manager: DiskManager
    @EnvironmentObject private var permissionSetup: PermissionSetup
    @EnvironmentObject private var login: LoginPreferences
    @StateObject private var external = ExternalDriveStore()
    private struct AddRequest: Identifiable {
        let id = UUID()
        var uuid: String?
    }

    @State private var navigation = DriveNavigation()
    @State private var revealDrive: ExternalDriveOverview.Reveal?
    @State private var showingSettings = false
    @State private var addRequest: AddRequest?

    private var showingDrives: Bool { navigation.browsing && !showingSettings }
    @State private var notice: OperationNotice?
    @State private var pendingNoticeID: UUID?
    @State private var loginNotice: LoginNotice?
    @State private var editingDisk: DiskInfo?
    @State private var deletingDisk: DiskInfo?
    @State private var ejectRequest: ExternalDrive?

    private var selectedDisk: DiskInfo? {
        let selection: String?
        if case .volume(let uuid) = navigation.page { selection = uuid } else { selection = nil }
        return manager.disks.first { $0.uuid == selection }
            ?? manager.disks.first(where: \.isStateConfirmed)
            ?? manager.disks.first
    }

    private var busy: Bool { permissionSetup.isConfiguring || manager.isOperating }
    private var canRequestDriveAction: Bool { !busy && !manager.isLoading && !external.isLoading }

    private var focusedDrive: ExternalDrive? {
        guard case .drive(let id) = navigation.page else { return nil }
        return external.inventory.drives.first { $0.id == id }
    }

    private var pageTitle: String {
        if showingSettings { return "设置与权限" }
        if showingDrives { return focusedDrive == nil ? "外置硬盘" : "硬盘详情" }
        return "卷详情"
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Color(nsColor: .separatorColor).frame(width: 1)
            VStack(spacing: 0) {
                toolbar
                Divider()
                notices
                ZStack {
                    if navigation.hasOverview || navigation.browsing {
                        driveBrowser
                            .opacity(showingDrives ? 1 : 0)
                            .allowsHitTesting(showingDrives)
                            .accessibilityHidden(!showingDrives)
                    }
                    if showingSettings {
                        SettingsView(permissions: permissionSetup, authorizationFailures: manager.authorizationFailures)
                    } else if !showingDrives {
                        volumePage
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
        }
        .frame(minWidth: 820, idealWidth: 920, minHeight: 500, idealHeight: 568)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: manager.disks) { _ in reconcilePages() }
        .onChange(of: external.inventory.drives.map(\.id)) { _ in reconcilePages() }
        .onChange(of: showingDrives) { external.setBrowsing($0) }
        .task(id: notice?.id) {
            guard let current = notice else { return }
            do {
                try await Task.sleep(nanoseconds: current.isError ? 10_000_000_000 : 4_000_000_000)
                if notice?.id == current.id { notice = nil }
            } catch { /* Closing the window or a newer result cancels dismissal. */ }
        }
        .sheet(item: $addRequest) { request in
            AddDiskSheet(preselection: request.uuid, onSave: { uuid, target in
                let result = manager.addDisk(uuid: uuid, mountPoint: target)
                if result.success, let added = manager.disks.last {
                    let destination = DriveNavigation.Page.volume(added.uuid)
                    if request.uuid == added.uuid { navigation.open(destination) }
                    else { navigation.select(destination) }
                    showingSettings = false
                    addRequest = nil
                }
                return result
            }, onCancel: { addRequest = nil }, addedUUIDs: manager.addedUUIDs)
            .id(request.id)
        }
        .sheet(item: $editingDisk) { disk in
            EditMountPointSheet(diskInfo: manager.disks.first { $0.uuid == disk.uuid }, onSave: { newMountPoint in
                let result = manager.updateMountPoint(uuid: disk.uuid, newMountPoint: newMountPoint)
                if result.success { editingDisk = nil }
                return result
            }, onCancel: { editingDisk = nil })
        }
        .alert("移除挂载配置？", isPresented: Binding(get: { deletingDisk != nil },
            set: { if !$0 { deletingDisk = nil } }), presenting: deletingDisk) { disk in
            Button("取消", role: .cancel) {}
            Button("移除配置", role: .destructive) {
                if !manager.deleteDisk(uuid: disk.uuid) {
                    showNotice("移除挂载配置失败，请刷新后重试", isError: true)
                }
            }
        } message: { disk in
            Text("将停止管理“\(disk.displayName)”的目标挂载点 \(disk.mountPoint)。当前挂载状态和卷内文件会保留。")
        }
        .alert("推出硬盘？", isPresented: Binding(get: { ejectRequest != nil },
            set: { if !$0 { ejectRequest = nil } }), presenting: ejectRequest) { drive in
            Button("取消", role: .cancel) {}
            Button("推出") { eject(drive) }
        } message: { drive in
            Text("将卸载“\(drive.name)”（\(drive.device)）上的所有卷并推出这块硬盘。请先保存文件。挂载配置会保留。")
        }
        .onAppear {
            if let pending = login.openWindow() { loginNotice = pending }
            refreshSettings()
            manager.loadConfig(recheckStopped: false)
            external.manager = manager
            external.start()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshSettings()
        }
    }

    private func reconcilePages() {
        navigation.update(drives: external.inventory.drives.map(\.id), volumes: manager.disks.map(\.uuid),
                          preferredVolume: selectedDisk?.uuid)
    }

    @ViewBuilder private var volumePage: some View {
        if let disk = selectedDisk {
            let drive = external.inventory.owner(of: disk.uuid)
            VolumeDetail(disk: disk, operating: manager.operatingUUIDs.contains(disk.uuid),
                         batch: manager.isBatchOperating || manager.ejectingDriveID != nil ||
                            manager.mountingDevice != nil || permissionSetup.isConfiguring,
                         result: manager.operationResults[disk.uuid],
                         openFolder: openFolder,
                         onOperation: { operate(disk, operation: $0) },
                         onEdit: { editingDisk = disk }, onDelete: { deletingDisk = disk },
                         showSettings: { showingSettings = true },
                         drive: drive, location: drive.map(external.inventory.location),
                         showDrive: { navigation.open(.drive($0.id)) })
                .id(disk.uuid)
        } else {
            emptyState
        }
    }

    private func openFolder(_ folder: MountedFolder) {
        guard folder.isCurrent() else {
            showNotice("无法确认当前挂载点，请刷新后重试。", isError: true)
            return
        }
        if !NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path) {
            showNotice("无法在 Finder 中打开实际挂载点。", isError: true)
        }
    }

    private func mountDefault(_ drive: ExternalDrive, _ volume: DriveVolume) {
        guard canRequestDriveAction, external.snapshot != nil else {
            showNotice("硬盘状态已变化或正在操作中，请刷新后重试。", isError: true)
            return
        }
        manager.mountDefault(drive, volume: volume) { result in
            switch result {
            case .mounted(let mount):
                external.refresh()
                let mode = mount.writable ? "" : "（只读）"
                showNotice("“\(volume.name)”已挂载到 \(mount.path)\(mode)。", isError: false)
            case .failed(let reason):
                external.refresh()
                showNotice("“\(volume.name)”挂载未确认。\(reason)", isError: true)
            case .timedOut:
                showNotice("挂载“\(volume.name)”超时，请稍后刷新核实。", isError: true)
            case .rejected(let reason):
                showNotice(reason, isError: true)
            }
        }
    }

    private func eject(_ requested: ExternalDrive) {
        guard canRequestDriveAction,
              let drive = external.snapshot?.drives.first(where: {
            $0.id == requested.id && $0.device == requested.device && $0.mountState == .mounted &&
                $0.volumes == requested.volumes
        }) else {
            showNotice("硬盘状态已变化或正在操作中，请刷新后重试。", isError: true)
            return
        }
        manager.eject(drive) { result in
            switch result {
            case .ejected:
                external.refresh()
                showNotice("系统已接受“\(drive.name)”的推出请求，正在刷新。", isError: false)
            case .failed(let reason):
                external.refresh()
                showNotice("“\(drive.name)”未能推出。\(reason)", isError: true)
            case .timedOut:
                showNotice("推出“\(drive.name)”超时。请勿拔出硬盘，稍后刷新核实。", isError: true)
            case .rejected(let reason):
                showNotice(reason, isError: true)
            }
        }
    }

    private func openVolume(_ uuid: String) {
        guard let disk = manager.disks.first(where: { $0.uuid == uuid }) else { return }
        navigation.open(.volume(uuid))
        refreshVolumeIfNeeded(disk)
    }

    private func refreshVolumeIfNeeded(_ disk: DiskInfo) {
        // Reconcile a hot-plug with the configured volume only when the user visits it.
        // USB device events never initiate capacity queries or mounting.
        if !busy, let snapshot = external.snapshot, !external.healthDelayed,
           snapshot.needsVolumeRefresh(disk, configured: manager.disks) {
            manager.loadConfig(recheckStopped: false)
        }
    }

    private var driveBrowser: some View {
        ZStack {
            ExternalDriveOverview(inventory: external.inventory, loading: external.isLoading,
                                  error: external.error, delayed: external.healthDelayed, reveal: $revealDrive,
                                  canRequestDriveAction: canRequestDriveAction, ejectingDriveID: manager.ejectingDriveID,
                                  mountingDevice: manager.mountingDevice, mount: mountDefault,
                                  eject: { ejectRequest = $0 }) { drive in
                navigation.open(.drive(drive.id))
            }
            .opacity(focusedDrive == nil ? 1 : 0)
            .allowsHitTesting(focusedDrive == nil)
            .accessibilityHidden(focusedDrive != nil)
            if let drive = focusedDrive {
                ExternalDriveDetail(drive: drive, inventory: external.inventory, addedUUIDs: manager.addedUUIDs,
                                    busy: busy || manager.isLoading,
                                    loading: external.isLoading,
                                    mountingDevice: manager.mountingDevice, mount: { mountDefault(drive, $0) },
                                    openFolder: openFolder,
                                    openVolume: openVolume, addVolume: { addRequest = AddRequest(uuid: $0) },
                                    locate: {
                                        revealDrive = .drive(drive.id)
                                        navigation.select(.overview)
                                    })
                    .id(drive.id)
            }
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                UMTIcon()
                Text("umt").font(.system(size: 19, weight: .bold))
                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 25)

            let active = showingDrives
            Button {
                revealDrive = .top
                navigation.select(.overview)
                showingSettings = false
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: "externaldrive").font(.system(size: 16)).frame(width: 22)
                    Text("外置硬盘").font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text(external.snapshot.map { String($0.drives.count) } ?? "—")
                        .monospacedDigit().padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                }
                .foregroundColor(active ? .blue : .primary)
                .padding(.horizontal, 12)
                .frame(height: 43)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.blue.opacity(active ? 0.13 : 0)))
                .buttonSurface(cornerRadius: 10)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(active ? .isSelected : [])
            .padding(.horizontal, 13).padding(.bottom, 16)

            HStack {
                Text("我的卷").fontWeight(.medium)
                Spacer()
                Text("\(manager.disks.count)").monospacedDigit()
            }
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .padding(.horizontal, 24)
            .padding(.bottom, 9)

            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(manager.disks) { disk in
                        DiskRow(disk: disk,
                                selected: !showingSettings && !showingDrives && disk.uuid == selectedDisk?.uuid,
                                operating: manager.operatingUUIDs.contains(disk.uuid),
                                failed: manager.operationResults[disk.uuid]?.success == false) {
                            navigation.select(.volume(disk.uuid))
                            showingSettings = false
                            refreshVolumeIfNeeded(disk)
                        }
                    }
                    Button { addRequest = AddRequest() } label: {
                        Label("添加卷", systemImage: "plus")
                            .font(.system(size: 13, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 33)
                            .background(Color(nsColor: .textBackgroundColor).opacity(0.64))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.2)))
                            .buttonSurface(cornerRadius: 8)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(busy)
                    .padding(.top, 9)
                }
                .padding(.horizontal, 13)
                .padding(.bottom, 12)
            }

            VStack(spacing: 13) {
                LoginToggle(showSettings: { showingSettings = true })
                    .padding(.horizontal, 9)
                Divider()
                Button { showingSettings = true } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "gearshape").font(.system(size: 16)).frame(width: 19)
                        Text("设置与权限").fontWeight(.medium)
                        Spacer()
                        if permissionSetup.isConfiguring {
                            ProgressView().controlSize(.small)
                        } else if permissionSetup.needsAttention {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundColor(.orange).help("检查挂载授权")
                                .accessibilityLabel("检查挂载授权")
                        } else {
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundColor(.secondary)
                        }
                    }
                    .foregroundColor(showingSettings ? .blue : .primary)
                    .padding(.horizontal, 9)
                    .frame(height: 36)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.blue.opacity(showingSettings ? 0.11 : 0)))
                    .buttonSurface(cornerRadius: 8)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(",", modifiers: .command)
                .accessibilityAddTraits(showingSettings ? .isSelected : [])
            }
            .padding(.horizontal, 13)
            .padding(.bottom, 14)
        }
        .frame(width: 232)
        .background(Color(nsColor: .windowBackgroundColor).overlay(Color.blue.opacity(0.023)))
    }

    private var toolbar: some View {
        HStack(spacing: 16) {
            if showingSettings || navigation.canGoBack {
                Button {
                    if showingSettings { showingSettings = false }
                    else { navigation.back() }
                    if !showingDrives, let disk = selectedDisk { refreshVolumeIfNeeded(disk) }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.headline)
                        .frame(width: 44, height: 44)
                        .buttonSurface(cornerRadius: 8)
                }
                .buttonStyle(.plain)
                .help("返回")
                .accessibilityLabel("返回")
                .padding(.horizontal, -11) // Use the existing margins without shifting the arrow or title.
            }
            Text(pageTitle).font(.system(size: 16, weight: .semibold))
            Spacer()
            if showingDrives, let drive = focusedDrive {
                if let message = drive.mountState.inactiveLabel {
                    Text(message).foregroundColor(.secondary)
                } else {
                    Button { ejectRequest = drive } label: {
                        Label(manager.ejectingDriveID == drive.id ? "正在推出…" : "推出", systemImage: "eject.fill")
                            .buttonHitArea(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canRequestDriveAction)
                }
            }
            let refreshing = showingSettings ? login.updating : manager.isLoading || (showingDrives && external.isLoading)
            Button {
                if showingSettings { refreshSettings() }
                else if showingDrives { external.refresh(manual: true) }
                else { manager.loadConfig() }
            } label: {
                HStack(spacing: 5) {
                    if refreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text("刷新")
                }
                .buttonHitArea(minHeight: 44)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("r", modifiers: .command)
            .disabled(refreshing || (showingSettings ? permissionSetup.isConfiguring : busy))

            if !showingSettings && !showingDrives {
                Divider().frame(height: 15)
                Menu {
                    if manager.disks.contains(where: \.canMount) {
                        Button("全部挂载") { runBatch(operation: .mount) }
                    }
                    if manager.disks.contains(where: \.canUnmount) {
                        Button("全部卸载") { runBatch(operation: .unmount) }
                    }
                } label: {
                    Label(manager.isBatchOperating ? "批量处理中…" : "批量操作", systemImage: "square.stack")
                        .menuLabelWithIndicator()
                        .buttonHitArea(minHeight: 44)
                }
                .actionMenuStyle()
                .fixedSize()
                .disabled(busy || !manager.disks.contains(where: \.isStateConfirmed))
            }
        }
        .padding(.horizontal, 27)
        .frame(height: 60)
    }

    @ViewBuilder private var notices: some View {
        if let pending = loginNotice {
            OperationNoticeView(notice: OperationNotice(message: "登录后自动挂载异常\n" + pending.message, isError: true),
                                onDismiss: { loginNotice = nil })
                .padding(.horizontal, 20).padding(.top, 10)
                .onAppear { login.didPresent(pending) }
        }
        if let notice = notice {
            OperationNoticeView(notice: notice, onDismiss: { self.notice = nil })
                .padding(.horizontal, 20).padding(.top, 10)
        }
        if let error = manager.refreshError {
            HStack {
                Text("刷新失败：" + error).font(.callout).foregroundColor(.red)
                    .lineLimit(3).help(error)
                if showingDrives {
                    Button("重新读取配置") { manager.loadConfig(recheckStopped: false) }.disabled(busy).fixedSize()
                }
            }
            .padding(.horizontal, 20).padding(.top, 10)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            if manager.isLoading {
                ProgressView("正在读取挂载配置…")
            } else if manager.refreshError == nil {
                DriveArtwork(active: false)
                Text("添加第一个卷").font(.title2.bold())
                Text("连接外置硬盘，选择要管理的卷并设置目标挂载点。")
                    .foregroundColor(.secondary)
                Button("添加卷") { addRequest = AddRequest() }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(busy)
            } else {
                Button("重新读取挂载配置") { manager.loadConfig() }.disabled(busy)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func refreshSettings() {
        permissionSetup.refreshStatus()
        login.refresh()
    }

    private func showNotice(_ message: String, isError: Bool) {
        pendingNoticeID = nil
        notice = OperationNotice(message: message, isError: isError)
    }

    private func operate(_ disk: DiskInfo, operation: VolumeOperation) {
        guard !manager.isBatchOperating else { return }
        manager.performOperation(uuid: disk.uuid, operation: operation) { result in
            func present(_ outcome: VolumeOperationResult) {
                showNotice(disk.displayName + "：" + outcome.message, isError: !outcome.success)
            }
            guard result.success && manager.isLoading else { return present(result) }
            // Join the existing refresh. Only announce success once the details agree.
            let request = UUID()
            pendingNoticeID = request
            manager.loadConfig {
                guard pendingNoticeID == request, let latest = manager.operationResults[disk.uuid],
                      latest.operation == operation else { return }
                present(latest)
            }
        }
    }

    private func runBatch(operation: VolumeOperation) {
        manager.performBatch(operation: operation, onBusy: { message in
            showNotice(message, isError: true)
        }) { result in
            showNotice(result.message, isError: result.hasFailures)
        }
    }
}

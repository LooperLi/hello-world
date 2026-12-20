import SwiftUI
import PhotosUI

enum ItemFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case active = "进行中"
    case done = "已完成"

    var id: String { rawValue }
}

struct ContentView: View {
    @EnvironmentObject private var manager: UploadManager
    @Environment(\.scenePhase) private var scenePhase
    @State private var filter: ItemFilter = .all
    @State private var selectedItems: [PhotosPickerItem] = []
    @State private var showSettings = false

    private var filteredItems: [UploadItem] {
        switch filter {
        case .all:
            return manager.items
        case .active:
            return manager.items.filter { $0.status != .completed }
        case .done:
            return manager.items.filter { $0.status == .completed }
        }
    }

    private var activeCount: Int {
        manager.items.filter { $0.status == .uploading || $0.status == .queued }.count
    }

    var body: some View {
        NavigationStack {
            List {
                if let banner = manager.bannerMessage {
                    Section {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(.orange)
                            Text(banner)
                                .font(.footnote)
                            Spacer(minLength: 0)
                            Button("知道了") {
                                manager.bannerMessage = nil
                            }
                            .font(.footnote)
                        }
                    }
                }

                if manager.isImporting {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(manager.importMessage ?? "正在导入…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if filteredItems.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("还没有内容", systemImage: "photo.on.rectangle.angled")
                        } description: {
                            Text(filter == .done ? "上传完成的照片和视频会显示在这里" : "点击下方按钮选择照片或视频")
                        }
                        .listRowBackground(Color.clear)
                    }
                } else {
                    Section(header: Text(headerTitle)) {
                        ForEach(filteredItems) { item in
                            UploadRowView(item: item)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        manager.remove(item.id)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                        }
                    }
                }
            }
            .navigationTitle("照片视频上传")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        withAnimation { filter = .all }
                    } label: {
                        Image(systemName: "photo.stack")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            manager.startAllQueued()
                        } label: {
                            Label("全部开始", systemImage: "play.fill")
                        }
                        Button {
                            manager.pauseAll()
                        } label: {
                            Label("全部暂停", systemImage: "pause.fill")
                        }
                        Divider()
                        Button(role: .destructive) {
                            manager.clearCompleted()
                        } label: {
                            Label("清除已完成记录", systemImage: "checkmark.circle")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                bottomBar
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
                    .environmentObject(manager)
            }
            .task {
                manager.handleAppBecameActive()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    manager.handleAppBecameActive()
                }
            }
        }
    }

    private var headerTitle: String {
        switch filter {
        case .all:
            return "全部（\(manager.items.count)）"
        case .active:
            return "进行中（\(filteredItems.count)）"
        case .done:
            return "已完成（\(filteredItems.count)）"
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            Picker("筛选", selection: $filter) {
                ForEach(ItemFilter.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)

            PhotosPicker(
                selection: $selectedItems,
                maxSelectionCount: 50,
                matching: .any(of: [.images, .videos]),
                photoLibrary: .shared()
            ) {
                Label("选择照片或视频", systemImage: "plus.circle.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .disabled(manager.isImporting)
            .onChange(of: selectedItems) { _, newItems in
                guard !newItems.isEmpty else { return }
                let items = newItems
                selectedItems = []
                manager.importMedia(items)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(.bar)
    }
}

#Preview {
    ContentView()
        .environmentObject(UploadManager.shared)
}

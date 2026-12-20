import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var manager: UploadManager
    @Environment(\.dismiss) private var dismiss

    @State private var draft = AppSettings()
    @State private var testResult: String?
    @State private var testing = false
    @State private var loaded = false

    private let chunkOptions: [Int] = [
        1 * 1024 * 1024,
        2 * 1024 * 1024,
        4 * 1024 * 1024,
        8 * 1024 * 1024
    ]

    private var urlIsValid: Bool {
        draft.normalizedServerURL.isEmpty || draft.serverBaseURL != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("http://192.168.1.10:8000", text: $draft.serverURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.URL)

                    if !urlIsValid {
                        Text("地址需要以 http:// 或 https:// 开头，例如 http://192.168.1.10:8000")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("服务器地址")
                } footer: {
                    Text("填运行 start-server.bat 的电脑的局域网 IP 和端口。手机与电脑需要连接同一个 Wi-Fi。")
                }

                Section {
                    SecureField("可选，留空表示不启用", text: $draft.token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("访问令牌")
                } footer: {
                    Text("如果启动服务器时加了 --token，请把同一个令牌填在这里。")
                }

                Section {
                    Button {
                        testing = true
                        testResult = nil
                        Task { @MainActor in
                            let result = await manager.testConnection(draft)
                            testResult = result
                            testing = false
                        }
                    } label: {
                        HStack {
                            if testing {
                                ProgressView()
                                    .padding(.trailing, 4)
                            }
                            Text(testing ? "正在测试…" : "测试连接")
                        }
                    }
                    .disabled(testing || !urlIsValid || draft.normalizedServerURL.isEmpty)

                    if let result = testResult {
                        Text(result)
                            .font(.footnote)
                            .foregroundStyle(result.hasPrefix("连接成功") ? Color.green : Color.red)
                    }
                } header: {
                    Text("连接测试")
                }

                Section {
                    Toggle("选择后自动开始上传", isOn: $draft.autoUpload)

                    Picker("分片大小", selection: $draft.chunkSize) {
                        ForEach(chunkOptions, id: \.self) { size in
                            Text("\(size / (1024 * 1024)) MB").tag(size)
                        }
                    }
                } header: {
                    Text("上传")
                } footer: {
                    Text("分片越小，弱网下更容易续传；默认 4 MB。")
                }

                Section {
                    Toggle("上传完成后删除本地缓存", isOn: $draft.deleteCacheAfterUpload)
                } header: {
                    Text("存储")
                } footer: {
                    Text("只删除 App 内部缓存，不会删除相册里的原始照片和视频。")
                }

                Section {
                    Button("全部开始", systemImage: "play.fill") {
                        manager.startAllQueued()
                    }
                    Button("全部暂停", systemImage: "pause.fill") {
                        manager.pauseAll()
                    }
                    Button("清除已完成记录", systemImage: "checkmark.circle", role: .destructive) {
                        manager.clearCompleted()
                    }
                } header: {
                    Text("队列操作")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        var value = draft
                        value.serverURL = value.normalizedServerURL
                        manager.updateSettings(value)
                        dismiss()
                    }
                    .disabled(!urlIsValid)
                }
            }
            .onAppear {
                guard !loaded else { return }
                draft = manager.settings
                loaded = true
            }
        }
    }
}

#Preview {
    SettingsView()
        .environmentObject(UploadManager.shared)
}

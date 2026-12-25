import SwiftUI
import SwiftData

struct GatewayView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer
    @ObservedObject var bonjourBrowser: BonjourServiceBrowser
    @Query(sort: \GatewayEndpoint.name) private var endpoints: [GatewayEndpoint]

    @State private var showingAddGateway = false
    @State private var probeResults: [UUID: GatewayHealthResult] = [:]
    @State private var probingIDs: Set<UUID> = []

    var body: some View {
        NavigationStack {
            List {
                Section("局域网发现 (Bonjour)") {
                    Button {
                        if bonjourBrowser.isSearching {
                            bonjourBrowser.stop()
                        } else {
                            bonjourBrowser.start()
                        }
                    } label: {
                        Label(
                            bonjourBrowser.isSearching ? "停止搜索" : "搜索局域网网关",
                            systemImage: "dot.radiowaves.left.and.right"
                        )
                    }

                    if let err = bonjourBrowser.lastError {
                        Text(err).font(.caption).foregroundStyle(.red)
                    }

                    if bonjourBrowser.services.isEmpty {
                        Text("暂未发现 _simdeck._tcp 或 _http._tcp 服务")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(bonjourBrowser.services) { svc in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(svc.name).font(.subheadline.weight(.medium))
                                Text("\(svc.type) · \(svc.domain)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("已保存的网关") {
                    if endpoints.isEmpty {
                        Text("点击右上角 + 添加读卡器网关或蜂窝模块地址")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(endpoints) { endpoint in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(endpoint.name).font(.headline)
                                    Spacer()
                                    if probingIDs.contains(endpoint.id) {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Button("测速") {
                                            Task { await probe(endpoint) }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                }
                                Text(endpoint.baseURLString)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                if let result = probeResults[endpoint.id] {
                                    Text(result.message)
                                        .font(.caption)
                                        .foregroundStyle(result.isReachable ? .green : .red)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .onDelete(perform: deleteEndpoints)
                    }
                }
            }
            .navigationTitle("网关")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingAddGateway = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showingAddGateway) {
                AddGatewaySheet()
            }
            .onDisappear {
                bonjourBrowser.stop()
            }
        }
    }

    private func probe(_ endpoint: GatewayEndpoint) async {
        probingIDs.insert(endpoint.id)
        let result = await container.gatewayClient.probe(endpoint: endpoint)
        probeResults[endpoint.id] = result
        if result.isReachable {
            endpoint.lastConnectedAt = Date()
        }
        probingIDs.remove(endpoint.id)
    }

    private func deleteEndpoints(at offsets: IndexSet) {
        for idx in offsets {
            let endpoint = endpoints[idx]
            container.gatewayClient.saveToken("", for: endpoint.id)
            modelContext.delete(endpoint)
        }
    }
}

private struct AddGatewaySheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer

    @State private var name = ""
    @State private var urlString = "http://192.168.1.1:8080"
    @State private var token = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("名称（如：家里软路由网关）", text: $name)
                TextField("服务地址 (URL)", text: $urlString)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField("Bearer Token（可选，存 Keychain）", text: $token)
            }
            .navigationTitle("添加网关")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let endpoint = GatewayEndpoint(
                            name: name.trimmingCharacters(in: .whitespaces),
                            baseURLString: urlString.trimmingCharacters(in: .whitespaces),
                            requiresToken: !token.isEmpty
                        )
                        modelContext.insert(endpoint)
                        if !token.isEmpty {
                            container.gatewayClient.saveToken(token, for: endpoint.id)
                        }
                        dismiss()
                    }
                    .disabled(
                        name.trimmingCharacters(in: .whitespaces).isEmpty ||
                        urlString.trimmingCharacters(in: .whitespaces).isEmpty
                    )
                }
            }
        }
    }
}

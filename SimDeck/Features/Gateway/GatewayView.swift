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
                        HStack(spacing: 12) {
                            SimDeckIconBadge(
                                systemImage: "dot.radiowaves.left.and.right",
                                colors: bonjourBrowser.isSearching ? [.green, .teal] : [.blue, .indigo],
                                size: 34
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bonjourBrowser.isSearching ? "正在搜索局域网网关…" : "搜索局域网网关")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text("_simdeck._tcp · _http._tcp")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if bonjourBrowser.isSearching {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    if let err = bonjourBrowser.lastError {
                        Text(err).font(.caption).foregroundStyle(.red)
                    }

                    if !bonjourBrowser.services.isEmpty {
                        ForEach(bonjourBrowser.services) { svc in
                            HStack(spacing: 10) {
                                Image(systemName: "wifi.router")
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(svc.name).font(.subheadline.weight(.medium))
                                    Text("\(svc.type) · \(svc.domain)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("已保存的网关 (\(endpoints.count))") {
                    if endpoints.isEmpty {
                        ContentUnavailableView(
                            "暂无网关",
                            systemImage: "network",
                            description: Text("点击右上角 + 添加读卡器网关或蜂窝模块地址。")
                        )
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(endpoints) { endpoint in
                            HStack(alignment: .top, spacing: 12) {
                                let res = probeResults[endpoint.id]
                                SimDeckIconBadge(
                                    systemImage: "server.rack",
                                    colors: res == nil ? [.indigo, .blue] : (res!.isReachable ? [.green, .teal] : [.red, .orange]),
                                    size: 38
                                )
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(endpoint.name)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)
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
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if let result = res {
                                        SimDeckStatusPill(
                                            title: result.message,
                                            color: result.isReachable ? .green : .red
                                        )
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .onDelete(perform: deleteEndpoints)
                    }
                }
            }
            .listStyle(.insetGrouped)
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

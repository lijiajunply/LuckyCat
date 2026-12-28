import SwiftUI
import NetworkExtension
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct ProxyShareView: View {
    let vpn: PrototypeVPN
    @State private var port = 7890
    @State private var requiresAuthentication = true
    @State private var username = ""
    @State private var password = ""
    /// Ephemeral in-memory credentials for generating the shell export command
    /// during the current view session; never persisted or logged.
    @State private var activeUsername = ""
    @State private var activePassword = ""
    @State private var status: ProxyShareStatus?
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                if let status, status.enabled {
                    LabeledContent("状态", value: runningStatusText)
                    LabeledContent("端口", value: "\(status.port)")
                    LabeledContent("协议", value: status.protocols.joined(separator: " / "))
                    LabeledContent("身份验证", value: status.authenticationRequired ? "已开启" : "未开启")
                    Button("停止共享", role: .destructive) { Task { await stop() } }
                        .disabled(busy)
                } else {
                    TextField("端口", value: $port, format: .number.grouping(.never))
                        .platformKeyboardType(.numberPad)
                    Toggle("需要用户名和密码", isOn: $requiresAuthentication)
                    if requiresAuthentication {
                        TextField("用户名", text: $username)
                            .platformAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("密码", text: $password)
                        if !username.isEmpty && !ProxyShareCredentials.validUsername(username) {
                            Text("用户名不能包含冒号、控制字符或首尾空白，长度最多 255 字节。")
                                .font(.footnote).foregroundStyle(.red)
                        }
                        if !password.isEmpty && !ProxyShareCredentials.validPassword(password) {
                            Text("密码不能包含控制字符，长度最多 255 字节。")
                                .font(.footnote).foregroundStyle(.red)
                        }
                    } else {
                        Text("关闭验证后，局域网中的其他设备无需密码即可使用代理。")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    Button("启动共享") { Task { await start() } }
                        .disabled(busy || vpn.status != .connected || !(1024...65535).contains(port)
                                  || (requiresAuthentication && (!ProxyShareCredentials.validUsername(username) || !ProxyShareCredentials.validPassword(password))))
                }
            } footer: {
                Text("共享提供 HTTP 和 SOCKS 代理。")
            }

            if let status, status.enabled {
                let interfaces = LANInterfaceEnumerator.activeIPv4Interfaces()
                Section("本机局域网地址") {
                    if interfaces.isEmpty {
                        Text("未检测到活跃的局域网 IPv4 接口。").foregroundStyle(.secondary)
                    } else {
                        ForEach(interfaces) { item in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.displayLabel)
                                        .font(.platformCaption)
                                        .foregroundStyle(.secondary)
                                    Text("\(item.address):\(status.port)")
                                        .font(.system(.body, design: .monospaced))
                                        .textSelection(.enabled)
                                }
                                Spacer()
                                Button("复制") {
                                    copyToClipboard("\(item.address):\(status.port)", hint: "已复制地址 \(item.address):\(status.port)")
                                }
                                .buttonStyle(.bordered)
                                Button("终端命令") {
                                    let command = shellCommand(host: item.address, port: status.port, status: status)
                                    copyToClipboard(command, hint: "已复制终端代理命令")
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }
            }

            #if os(macOS)
            Section("防火墙与网络说明") {
                Text("macOS 如开启应用防火墙，请在系统设置中允许 LuckyClash（或系统扩展）接受传入网络连接；切换 TUN 与本地代理模式时需确认共享状态。")
                    .font(.platformFootnote)
                    .foregroundStyle(.secondary)
                Button("打开系统网络设置") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            #endif

            if vpn.status != .connected { Text("连接 VPN 后可使用共享。").foregroundStyle(.secondary) }
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .platformGroupedForm()
        .navigationTitle("局域网共享")
        .task(id: refreshTaskKey) { await refresh() }
        .onDisappear {
            activeUsername = ""
            activePassword = ""
        }
    }

    private var refreshTaskKey: String {
        #if os(macOS)
        "\(vpn.status.rawValue)-\(vpn.tunEnabled)-\(vpn.systemProxyEnabled)"
        #else
        "\(vpn.status.rawValue)"
        #endif
    }

    private var runningStatusText: String {
        #if os(macOS)
        if vpn.tunEnabled && vpn.systemProxyEnabled {
            return "共享中（TUN + 系统代理模式）"
        } else if vpn.tunEnabled {
            return "共享中（TUN 模式）"
        } else {
            return "共享中（本地代理模式）"
        }
        #else
        return "共享中"
        #endif
    }

    private func shellCommand(host: String, port: Int, status: ProxyShareStatus) -> String {
        if status.authenticationRequired {
            if !activeUsername.isEmpty && !activePassword.isEmpty {
                return ProxyShareShellCommand.exportCommand(
                    host: host,
                    port: port,
                    username: activeUsername,
                    password: activePassword
                )
            }
            return ProxyShareShellCommand.exportCommand(
                host: host,
                port: port,
                username: activeUsername.isEmpty ? "USERNAME" : activeUsername,
                password: "PASSWORD"
            )
        }
        return ProxyShareShellCommand.exportCommand(host: host, port: port)
    }

    private func copyToClipboard(_ text: String, hint: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
        vpn.showToast(hint, isSuccess: true)
    }

    private func refresh() async {
        guard vpn.status == .connected else {
            status = nil
            activeUsername = ""
            activePassword = ""
            return
        }
        do { status = try await vpn.live.proxyShareStatus(); message = nil }
        catch { message = error.localizedDescription }
    }

    private func start() async {
        busy = true
        defer { busy = false }
        let user = requiresAuthentication ? username : ""
        let pass = requiresAuthentication ? password : ""
        do {
            try await vpn.live.startProxyShare(port: port, username: user, password: pass)
            activeUsername = user
            activePassword = pass
            password = ""
            await refresh()
        } catch { message = ProxyShareFailure.startMessage(for: error, port: port) }
    }

    private func stop() async {
        busy = true
        defer { busy = false }
        do {
            try await vpn.live.stopProxyShare()
            activeUsername = ""
            activePassword = ""
            await refresh()
        } catch { message = error.localizedDescription }
    }
}

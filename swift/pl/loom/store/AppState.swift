// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Foundation
import SwiftUI

/// Top-level connection state: server address + token, health handshake,
/// and the root list store once connected. Address/token persist in
/// UserDefaults; the token is additionally pre-filled from
/// ~/.loom/sessions/serve.token when `loom serve` wrote one.
@MainActor
@Observable
final class AppState {
    enum Status: Equatable {
        case disconnected
        case connecting
        case connected(version: String)
        case failed(String)
    }

    var serverAddress: String {
        didSet { defaults.set(serverAddress, forKey: Self.addressKey) }
    }

    var token: String {
        didSet { defaults.set(token, forKey: Self.tokenKey) }
    }

    private(set) var status: Status = .disconnected
    private(set) var sessionList: SessionListStore?

    /// Current connection progress, including local server startup.
    private(set) var statusDetail: String?

    /// The bundled `loom serve` lifecycle (reuse-or-spawn, kill on quit).
    let server = ServerManager()

    private let defaults = UserDefaults.standard
    private static let addressKey = "loom.serverAddress"
    private static let tokenKey = "loom.token"
    private var didAutoStart = false
    /// Invalidates any startup or handshake suspended across an await.
    private var connectionGeneration: UInt64 = 0

    init() {
        serverAddress = defaults.string(forKey: Self.addressKey) ?? ServerManager.defaultAddress
        token = defaults.string(forKey: Self.tokenKey) ?? ServerManager.readServeToken() ?? ""
    }

    /// Automatic startup, called once when the UI first appears: if the saved
    /// server address is empty or points to the bundled localhost endpoint,
    /// reuse/spawn the bundled CLI; otherwise honor the user's saved remote
    /// endpoint without overwriting it.
    func start() {
        guard !didAutoStart, status == .disconnected else { return }
        didAutoStart = true
        let trimmedAddress = serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isBundledLocalAddress(trimmedAddress) {
            startLocalServer()
        } else {
            connect()
        }
    }

    static func isBundledLocalAddress(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return true
        }
        let normalized = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        return normalized == ServerManager.defaultAddress
    }

    /// Reuses a healthy local `loom serve` or spawns the bundled CLI, then connects.
    func startLocalServer() {
        guard status != .connecting else { return }
        connectionGeneration &+= 1
        let generation = connectionGeneration
        status = .connecting
        statusDetail = "正在启动 loom serve…"
        Task {
            do {
                let endpoint = try await server.ensureRunning()
                guard generation == connectionGeneration else { return }
                serverAddress = endpoint.address
                if !endpoint.token.isEmpty {
                    token = endpoint.token
                }
            } catch {
                guard generation == connectionGeneration else { return }
                statusDetail = nil
                status = .failed(error.localizedDescription)
                return
            }
            statusDetail = nil
            let managedLocally = if case .managed = server.mode {
                true
            } else {
                false
            }
            beginConnect(generation: generation, prefersLocalWorkspacePicker: managedLocally)
        }
    }

    func connect() {
        guard status != .connecting else { return }
        connectionGeneration &+= 1
        let managedLocally = if case .managed = server.mode, Self.isBundledLocalAddress(serverAddress) {
            true
        } else {
            false
        }
        beginConnect(generation: connectionGeneration, prefersLocalWorkspacePicker: managedLocally)
    }

    func cancelConnect() {
        guard status == .connecting else { return }
        connectionGeneration &+= 1
        statusDetail = nil
        status = .disconnected
    }

    private func beginConnect(generation: UInt64, prefersLocalWorkspacePicker: Bool = false) {
        let trimmedAddress = serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedAddress), url.host != nil else {
            status = .failed("服务器地址无效。")
            return
        }
        if trimmedAddress != serverAddress {
            serverAddress = trimmedAddress
        }
        status = .connecting
        let api = APIClient(baseURL: url, token: token.trimmingCharacters(in: .whitespacesAndNewlines))
        Task {
            do {
                let meta = try await api.metaVersion()
                guard generation == connectionGeneration else { return }
                guard meta.protocolField == 1 else {
                    status = .failed("服务器协议版本为 v\(meta.protocolField)，当前客户端仅支持 v1。")
                    return
                }
                sessionList?.stop()
                let list = SessionListStore(api: api, prefersLocalWorkspacePicker: prefersLocalWorkspacePicker)
                sessionList = list
                status = .connected(version: meta.version)
                await list.load()
            } catch {
                guard generation == connectionGeneration else { return }
                status = .failed("无法连接服务器：\(error.localizedDescription)")
            }
        }
    }

    func disconnect() {
        connectionGeneration &+= 1
        sessionList?.stop()
        sessionList = nil
        statusDetail = nil
        status = .disconnected
    }

    /// Synchronous app-level cleanup before the process exits.
    func shutdown() {
        disconnect()
        server.stop()
    }

    @discardableResult
    func refetchTokenFromDisk() -> Bool {
        if let disk = ServerManager.readServeToken() {
            token = disk
            return true
        }
        return false
    }
}

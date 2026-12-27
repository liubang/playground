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

import SwiftUI

/// Connection form shown while the bundled server starts or when attaching to a remote server.
struct ConnectView: View {
    @Bindable var appState: AppState

    @FocusState private var focusedField: Field?

    private enum Field { case server, token }

    var body: some View {
        LoomWelcomeViewport(gutter: Theme.compactConversationGutter) {
            VStack(alignment: .leading, spacing: Theme.sectionGap) {
                LoomWelcomeHeading(
                    title: "连接服务器",
                    message: "连接远程或手动启动的 Loom 服务。",
                )
                connectionForm
            }
        }
        .background { Theme.bg0.ignoresSafeArea().windowDragSurface() }
        .onAppear {
            focusedField = appState.serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .server
                : .token
        }
    }

    private var connectionForm: some View {
        VStack(alignment: .leading, spacing: Theme.moduleGap) {
            fieldLabel("服务器地址") {
                input("服务器地址", prompt: "http://127.0.0.1:7680", text: $appState.serverAddress, field: .server)
            }
            fieldLabel("连接令牌") {
                HStack(spacing: 8) {
                    input("连接令牌", prompt: "输入连接令牌", text: $appState.token, field: .token)
                    GhostButton {
                        if appState.refetchTokenFromDisk() {
                            ToastCenter.shared.post("已读取本地 serve.token", info: true)
                        } else {
                            ToastCenter.shared.post("未找到本地 serve.token，请确认 loom serve 已启动。")
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(appState.status == .connecting)
                    .help("重新读取 Loom 数据目录中的 serve.token")
                    .accessibilityLabel("重新读取本地连接令牌")
                }
            }

            if case let .failed(message) = appState.status {
                connectionError(message)
            }

            Hairline(axis: .horizontal)
            if case .connecting = appState.status {
                HStack(spacing: 10) {
                    InlineProgressLabel(title: appState.statusDetail ?? LoomCopy.connecting)
                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                    Button("取消") {
                        appState.cancelConnect()
                    }
                    .buttonStyle(OutlineButtonStyle())
                }
            } else {
                HStack(spacing: 10) {
                    Button {
                        appState.connect()
                    } label: {
                        Label("连接", systemImage: "link")
                            .frame(minHeight: 20)
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(
                        appState.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || appState.serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    )
                    Button {
                        appState.startLocalServer()
                    } label: {
                        Label("启动本地服务", systemImage: "bolt.horizontal")
                            .frame(minHeight: 20)
                    }
                    .buttonStyle(OutlineButtonStyle())
                    .help("自动复用或启动本机随附的 loom serve（\(ServerManager.defaultAddress)）")
                }
            }

            Text("启动 `loom serve` 时会输出令牌，也可从 Loom 数据目录的 `serve.token` 读取。")
                .font(.system(size: Theme.textSm))
                .foregroundStyle(Theme.muted)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Theme.moduleInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.cardSurface, in: .rect(cornerRadius: Theme.radiusLg))
    }

    private func fieldLabel(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(Theme.sectionLabelFont)
                .foregroundStyle(Theme.fg)
                .accessibilityHidden(true)
            content()
        }
    }

    private func input(_ title: String, prompt: String, text: Binding<String>, field: Field) -> some View {
        let placeholder = Text(prompt).foregroundStyle(Theme.muted)
        return Group {
            if field == .token {
                SecureField(title, text: text, prompt: placeholder)
            } else {
                TextField(title, text: text, prompt: placeholder)
            }
        }
        .textFieldStyle(.plain)
        .font(.system(size: Theme.textMd))
        .foregroundStyle(Theme.fg)
        .focused($focusedField, equals: field)
        .disabled(appState.status == .connecting)
        .padding(.horizontal, Theme.chromeInset)
        .padding(.vertical, 8)
        .background(Theme.fieldSurface, in: .rect(cornerRadius: Theme.radiusSm))
        .controlOutline(in: .rect(cornerRadius: Theme.radiusSm), focused: focusedField == field, border: Theme.borderStrong)
    }

    private func connectionError(_ message: String) -> some View {
        let detail = Text(message)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.circle")
                .accessibilityHidden(true)
            ViewThatFits(in: .vertical) {
                detail.fixedSize(horizontal: false, vertical: true)
                ScrollView { detail }
                    .frame(height: 88)
            }
            .frame(maxHeight: 88)
        }
        .font(.system(size: Theme.textSm))
        .foregroundStyle(Theme.errorText)
    }
}

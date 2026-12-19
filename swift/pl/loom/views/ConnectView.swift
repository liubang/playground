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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Field { case server, token }

    var body: some View {
        ZStack {
            Theme.bg0
                .ignoresSafeArea()
                .windowDragSurface()

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    LoomMark(size: 40)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("连接到 Loom")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(Theme.heading)
                            .accessibilityAddTraits(.isHeader)
                        Text("输入服务器地址和连接令牌。")
                            .font(.system(size: Theme.textMd))
                            .foregroundStyle(Theme.muted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 20)

                VStack(spacing: 14) {
                    gateField(
                        text: $appState.serverAddress,
                        prompt: "http://127.0.0.1:7680",
                        field: .server,
                        secure: false,
                    )

                    HStack(spacing: 8) {
                        gateField(
                            text: $appState.token,
                            prompt: "连接令牌",
                            field: .token,
                            secure: true,
                        )
                        GhostButton {
                            appState.refetchTokenFromDisk()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .help("重新读取 Loom 数据目录中的 serve.token")
                        .accessibilityLabel("重新读取本地连接令牌")
                    }
                }

                if case let .failed(message) = appState.status {
                    // .gate-error
                    let errorText = Text(message)
                        .font(.system(size: Theme.textSm))
                        .foregroundStyle(Theme.errorText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ViewThatFits(in: .vertical) {
                        errorText
                        ScrollView {
                            errorText
                        }
                        .frame(height: 96)
                    }
                    .frame(maxHeight: 96)
                    .padding(.top, 10)
                }

                Group {
                    if case .connecting = appState.status {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(appState.statusDetail ?? LoomCopy.connecting)
                                .font(.system(size: Theme.textSm))
                                .foregroundStyle(Theme.muted)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    } else {
                        Button {
                            appState.connect()
                        } label: {
                            Text("连接")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PrimaryButtonStyle())
                        .keyboardShortcut(.defaultAction)
                        .disabled(
                            appState.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || appState.serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        )
                    }
                }
                .padding(.top, 14)

                // .hint
                Text("首次启动 `loom serve` 时会输出令牌，也可在 Loom 数据目录的 `serve.token` 中找到。仅在连接远程或手动启动的服务器时需要填写此表单。")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
                    .lineSpacing(3.6) // line-height 1.55 at textXs
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 14)
            }
            .padding(28)
            .frame(width: 432)
            .background(Theme.cardSurface, in: .rect(cornerRadius: Theme.radiusXl))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.radiusXl)
                    .strokeBorder(Theme.lineSoft)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            focusedField = appState.serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .server
                : .token
        }
    }

    /// .gate input: bg0 field with a subtle bg2 border that swaps to
    /// the primary + ring halo on focus (gate.css input:focus).
    @ViewBuilder
    private func gateField(
        text: Binding<String>, prompt: String, field: Field, secure: Bool,
    ) -> some View {
        let focused = focusedField == field
        Group {
            if secure {
                SecureField("", text: text, prompt: Text(prompt))
            } else {
                TextField("", text: text, prompt: Text(prompt))
            }
        }
        .textFieldStyle(.plain)
        .accessibilityLabel(field == .server ? "服务器地址" : "连接令牌")
        .font(.system(size: Theme.textMd))
        .foregroundStyle(Theme.fg)
        .focused($focusedField, equals: field)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Theme.bg0, in: RoundedRectangle(cornerRadius: Theme.radiusSm))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusSm)
                .strokeBorder(focused ? Theme.primary : Theme.bg2, lineWidth: 1),
        )
        .shadow(color: focused ? Theme.ring : .clear, radius: 2)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: focused)
    }
}

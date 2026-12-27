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

import AppKit
import SwiftUI

/// Loom (Swift) — a pure-SwiftUI peer client of `loom serve`'s REST+SSE
/// protocol (SERVE_DESIGN §3.1: every frontend is an equal pure-rendering
/// client). No Go code is linked; the Go backend is untouched.
@main
struct LoomApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var appState = AppState()
    @AppStorage(LoomAppearance.storageKey) private var appearance = LoomAppearance.defaultAppearance
    /// Mirrors RootView's key: the menu's Toggle Sidebar flips it
    /// directly (AppStorage shares the UserDefaults value, so the
    /// sidebar reacts without a notification hop).
    @AppStorage("loom.sidebarCollapsed") private var sidebarCollapsed = false
    /// Mirrors RootView's key: the View menu's Workspace Panel entry
    /// flips the right explorer panel the same way (⌥⌘0).
    @AppStorage("loom.explorerCollapsed") private var explorerCollapsed = true

    var body: some Scene {
        // Single-window scene: WindowGroup's "New Window" spawned
        // mirror windows sharing this one AppState — confusing for a
        // single-connection client.
        Window("Loom", id: "main") {
            let content = RootView(appState: appState)
                .onAppear {
                    delegate.appState = appState
                    NSApp.appearance = appearance.nsAppearance
                }
                .onChange(of: appearance) { _, next in
                    NSApp.appearance = next.nsAppearance
                }
                .frame(minWidth: 780, minHeight: 560)
                .preferredColorScheme(appearance.colorScheme)
                .tint(Theme.primaryText)
            if #available(macOS 15, *) {
                content.containerBackground(Theme.bg0, for: .window)
            } else {
                content
            }
        }
        // The desktop split view continues under the native traffic lights.
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1220, height: 790)
        .commands {
            CommandGroup(after: .newItem) {
                Button(LoomCopy.newSession) {
                    NotificationCenter.default.post(name: .loomNewSession, object: nil)
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(appState.sessionList?.isCreatingSession != false)
            }
            // The stock Settings… entry (⌘,) — opens the same config
            // sheet as the sidebar gear.
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    NotificationCenter.default.post(name: .loomOpenSettings, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(appState.sessionList == nil)
            }
            // View menu = navigation: sidebar toggle (the macOS ⌃⌘S
            // idiom) plus keyboard session switching (⌘[ / ⌘]) — the
            // sidebar list itself has no focus/arrow-key navigation.
            CommandGroup(after: .sidebar) {
                Button(sidebarCollapsed ? "显示侧栏" : "隐藏侧栏") {
                    sidebarCollapsed.toggle()
                }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .disabled(appState.sessionList == nil)
                // Right workspace explorer (Xcode's ⌥⌘0 inspector idiom).
                Button(explorerCollapsed ? "显示工作区面板" : "隐藏工作区面板") {
                    explorerCollapsed.toggle()
                }
                .keyboardShortcut("0", modifiers: [.option, .command])
                .disabled(appState.sessionList == nil)
                Picker("外观", selection: $appearance) {
                    ForEach(LoomAppearance.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                Divider()
                Button("搜索会话") {
                    NotificationCenter.default.post(name: .loomSearchSessions, object: nil)
                }
                .keyboardShortcut("f", modifiers: [.option, .command])
                .disabled(appState.sessionList == nil)
                Button("在当前视图中查找") {
                    NotificationCenter.default.post(name: .loomFindInCurrentView, object: nil)
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(appState.sessionList == nil)
                Button("聚焦输入框") {
                    NotificationCenter.default.post(name: .loomFocusComposer, object: nil)
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(appState.sessionList == nil)
                Button("上一个会话") {
                    NotificationCenter.default.post(name: .loomPrevSession, object: nil)
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(appState.sessionList == nil)
                Button("下一个会话") {
                    NotificationCenter.default.post(name: .loomNextSession, object: nil)
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(appState.sessionList == nil)
            }
            // Keep the system Help menu (including its searchable menu
            // commands) even though Loom does not ship a help book.
        }
    }
}

extension Notification.Name {
    static let loomNewSession = Notification.Name("loom.newSession")
    static let loomPrevSession = Notification.Name("loom.prevSession")
    static let loomNextSession = Notification.Name("loom.nextSession")
    static let loomOpenSettings = Notification.Name("loom.openSettings")
    static let loomSearchSessions = Notification.Name("loom.searchSessions")
    static let loomFindInCurrentView = Notification.Name("loom.findInCurrentView")
    static let loomFocusComposer = Notification.Name("loom.focusComposer")
}

/// Window dragging on a hiddenTitleBar window: macOS 15+ uses explicit
/// WindowDragGesture surfaces (window toolbar, statusbar, landing states)
/// instead of the movable-by-background flag — that flag claims every
/// mouseDown as a potential window drag and raced SwiftUI's own hit
/// tracking, which is why header buttons (sidebar/theme toggles)
/// intermittently ignored clicks. macOS 14 has no WindowDragGesture;
/// keep the old flag there as a fallback (and the divider's
/// NonDraggableStrip still covers its worst symptom).
final class AppDelegate: NSObject, NSApplicationDelegate {
    var appState: AppState?

    func applicationWillTerminate(_: Notification) {
        appState?.shutdown()
    }

    func applicationDidFinishLaunching(_: Notification) {
        enableBackgroundDragFallback()
    }

    func applicationDidBecomeActive(_: Notification) {
        enableBackgroundDragFallback()
    }

    private func enableBackgroundDragFallback() {
        if #unavailable(macOS 15) {
            NSApp.windows.forEach { $0.isMovableByWindowBackground = true }
        }
    }
}

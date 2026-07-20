//  LauncherAppListView.swift
//  MacTool
//  启动器「应用启动」设置页。
//  SwiftUI List:拖拽排序(.onMove)、添加应用(.fileImporter)、删除(.alert 确认)、
//  每行内嵌 KeyboardShortcuts.Recorder 录制启动热键。

import SwiftUI
import KeyboardShortcuts
import UniformTypeIdentifiers

struct LauncherAppListView: View {
  @State private var manager = AppsManager.manager
  @State private var isImporting = false
  @State private var appPendingDeletion: AppModel?

  var body: some View {
    MTSettingsScaffold {
      MTSettingsSection(
        "应用启动",
        footer: "为每个应用设置一个全局快捷键:按下即启动或切到前台,再次按下则隐藏。拖动可调整顺序。"
      ) {
        if manager.selectedApps.isEmpty {
          emptyState
        } else {
          appList
        }
        toolbar
      }
    }
    .fileImporter(
      isPresented: $isImporting,
      allowedContentTypes: [.application, .applicationBundle],
      allowsMultipleSelection: false
    ) { result in
      handleImport(result)
    }
    .alert(
      "移除应用",
      isPresented: Binding(
        get: { appPendingDeletion != nil },
        set: { if !$0 { appPendingDeletion = nil } }
      ),
      presenting: appPendingDeletion
    ) { app in
      Button("移除", role: .destructive) {
        manager.delete(app)
        appPendingDeletion = nil
      }
      Button("取消", role: .cancel) { appPendingDeletion = nil }
    } message: { app in
      Text("确定移除「\(app.appDisplayName)」及其快捷键吗?")
    }
  }

  private var emptyState: some View {
    HStack {
      Spacer()
      Text("尚未添加应用")
        .foregroundStyle(.secondary)
        .font(.system(size: 12))
      Spacer()
    }
    .padding(.vertical, 12)
  }

  private var appList: some View {
    List {
      ForEach(manager.selectedApps) { app in
        LauncherAppRow(app: app) {
          appPendingDeletion = app
        }
      }
      .onMove { source, destination in
        manager.move(fromOffsets: source, toOffset: destination)
      }
    }
    .listStyle(.inset)
    .frame(height: 320)
    .scrollContentBackground(.hidden)
  }

  private var toolbar: some View {
    HStack {
      Button {
        isImporting = true
      } label: {
        Label("添加应用", systemImage: "plus")
      }
      Spacer()
    }
  }

  private func handleImport(_ result: Result<[URL], Error>) {
    guard case let .success(urls) = result, let url = urls.first else { return }
    // 安全作用域访问(sandbox 环境下需要;非 sandbox 也无害)。
    let needsStop = url.startAccessingSecurityScopedResource()
    defer { if needsStop { url.stopAccessingSecurityScopedResource() } }

    if let app = AppModel(bundleURL: url) {
      manager.add(app)
    }
  }
}

/// 单行:图标 + 名称 + 快捷键录制器 + 删除按钮。
private struct LauncherAppRow: View {
  let app: AppModel
  let onDelete: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      if let icon = app.icon {
        Image(nsImage: icon)
          .resizable()
          .frame(width: 28, height: 28)
      } else {
        Image(systemName: "app.dashed")
          .frame(width: 28, height: 28)
          .foregroundStyle(.secondary)
      }

      Text(app.appDisplayName)
        .lineLimit(1)
        .truncationMode(.middle)

      Spacer(minLength: 12)

      KeyboardShortcuts.Recorder(for: app.shortcutName)

      Button(role: .destructive, action: onDelete) {
        Image(systemName: "trash")
      }
      .buttonStyle(.borderless)
      .help("移除")
    }
    .padding(.vertical, 4)
  }
}

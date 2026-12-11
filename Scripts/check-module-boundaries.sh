#!/usr/bin/env bash
#
# check-module-boundaries.sh — 插件平台模块依赖边界检查（T01）
#
# 检查内容（依据 docs/plugin-architecture.md 第 8、11 节）：
#   1. 源码导入边界：对每个 Swift 文件做整个文件的有状态词法扫描——
#      跳过行注释、嵌套块注释（Swift 块注释可嵌套）、普通字符串、三引号
#      多行字符串与原始字符串（#"..."# 等）；被跳过的注释/字符串内容替换为
#      空格（不把相邻 token 拼接）。import 识别覆盖分号或换行之后的语句、
#      任意缩进、重复属性（@_exported/@testable/@preconcurrency 等）、
#      import kind（import struct/class/...）与子路径（取首段为模块根）。
#      策略：
#        - CoreTypes/ServiceContracts/PluginSDK/PluginKernel/ExtensionTransport
#          禁止 AppKit 与 SwiftUI；
#        - PluginUI 允许 AppKit 与 SwiftUI；
#        - PlatformServices 允许 AppKit（系统适配），禁止 SwiftUI；
#        - 任何平台模块禁止导入宿主应用/测试模块；
#        - 平台模块间 import 必须属于允许的依赖边。
#   2. 项目配置边界：用真实 YAML 解析 project.yml（Ruby/Psych，本机与 CI 均可用），
#      校验 target 类型、依赖边完全一致、平台模块不得依赖宿主应用；
#      独立测试入口 MacToolPlatformTests 的 TEST_HOST/BUNDLE_LOADER 按
#      "target.configs.<Cfg> → target.base → global.configs.<Cfg> → global.base"
#      的继承链计算每个配置（Debug/Release/自定义）的有效值：
#        - 任何配置的有效 TEST_HOST 非空 → 拒绝；
#        - 任何配置的有效 BUNDLE_LOADER 非空且不是 $(TEST_HOST) 透传 → 拒绝；
#        - BUNDLE_LOADER=$(TEST_HOST) 而 TEST_HOST 为空 → 不误报。
#   3. 生成工程边界：用 plutil 将 MacTool.xcodeproj/project.pbxproj 转为 JSON，
#      解析 PBXNativeTarget/PBXTargetDependency/PBXContainerItemProxy，校验
#      xcodegen 真实生成的构建依赖图与预期一致（需要先 xcodegen generate）。
#
# 用法：
#   Scripts/check-module-boundaries.sh                # 检查当前仓库
#   Scripts/check-module-boundaries.sh --self-test    # 先检查当前仓库，再逐个
#                                                     # 验证正例与负例（每个用例
#                                                     # 使用独立干净副本）
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

exec ruby - "$ROOT" "$@" <<'RB'
require "yaml"
require "json"
require "fileutils"
require "tmpdir"

root = ARGV.shift
self_test_mode = ARGV.delete("--self-test")

MODULES = %w[
  CoreTypes ServiceContracts PluginSDK PluginKernel
  PluginUI PlatformServices ExtensionTransport FeaturePlugins ProviderPlugins
].freeze

# 真实配置中预期的依赖边（不含传递依赖）；同时作为模块间 import 的允许集。
EXPECTED_DEPS = {
  "MacTool" => %w[PluginKernel PluginSDK PlatformServices ExtensionTransport CoreTypes ServiceContracts PluginUI],
  "NativeFeatureContracts" => ["PluginSDK"],
  "NativeFeatureRuntime" => %w[PluginSDK PluginUI ExtensionTransport NativeFeatureContracts],
  "NativeFeatureClipboardRuntime" => %w[PluginSDK PluginUI ExtensionTransport NativeFeatureContracts],
  "NativeFeatureScreenshotRuntime" => %w[PluginSDK PluginUI ExtensionTransport NativeFeatureContracts],
  "NativeFeatureLauncherRuntime" => %w[PluginSDK PluginUI ExtensionTransport NativeFeatureContracts],
  "NativeFeatureScrollRuntime" => %w[PluginSDK PluginUI ExtensionTransport NativeFeatureContracts],
  "CoreTypes" => [],
  "ServiceContracts" => ["CoreTypes"],
  "PluginSDK" => ["ServiceContracts", "CoreTypes"],
  "PluginKernel" => ["PluginSDK"],
  "ProviderPlugins" => ["PluginSDK"],
  "FeaturePlugins" => ["PluginSDK"],
  "PluginUI" => ["PluginSDK"],
  "PlatformServices" => ["PluginSDK"],
  "ExtensionTransport" => ["PluginSDK"],
  "MacToolPlatformTests" => MODULES,
}.freeze

APPKIT_ALLOWED = %w[PluginUI PlatformServices].freeze
SWIFTUI_ALLOWED = %w[PluginUI].freeze
HOST_MODULES = %w[MacTool MacToolCoreTests MacToolPlatformTests MacToolUITests].freeze

# ---- 源码词法扫描 ----------------------------------------------------------

# 整个文件的有状态扫描：注释（含嵌套块注释）与字符串（普通/三引号/原始）
# 的内容替换为空格（保留代码换行边界），返回只含"代码骨架"的文本。
def strip_code(text)
  out = +""
  i = 0
  n = text.length
  block_depth = 0
  while i < n
    c = text[i]
    if block_depth > 0
      if text[i, 2] == "/*"
        block_depth += 1
        out << "  "
        i += 2
      elsif text[i, 2] == "*/"
        block_depth -= 1
        out << "  "
        i += 2
      else
        out << (c == "\n" ? "\n" : " ")
        i += 1
      end
      next
    end
    if c == "/" && text[i, 2] == "//"
      j = text.index("\n", i) || n
      out << (" " * (j - i))
      i = j
      next
    end
    if c == "/" && text[i, 2] == "/*"
      block_depth += 1
      out << "  "
      i += 2
      next
    end
    if c == '"'
      hashes = 0
      hashes += 1 while i - hashes - 1 >= 0 && text[i - hashes - 1] == "#"
      i = consume_string(text, i, hashes, out)
      next
    end
    out << c
    i += 1
  end
  out
end

# 消费一个字符串字面量（含定界符），内容替换为空格（换行也替换，
# 避免多行字符串正文形成语句边界）；返回消费后的新下标。
def consume_string(text, start, hashes, out)
  i = start
  n = text.length
  triple = text[i, 3] == '"""'
  finish = nil
  if triple
    if hashes.positive?
      closer = '"""' + ("#" * hashes)
      j = text.index(closer, i + 3)
      finish = j.nil? ? n : j + closer.length
    else
      j = i + 3
      loop do
        j = text.index('"""', j)
        break if j.nil? || text[j - 1] != "\\"
        j += 3
      end
      finish = j.nil? ? n : j + 3
    end
  elsif hashes.positive?
    closer = '"' + ("#" * hashes)
    j = text.index(closer, i + 1)
    finish = j.nil? ? n : j + closer.length
  else
    j = i + 1
    j += 1 while j < n && !(text[j] == '"' && text[j - 1] != "\\")
    finish = j < n ? j + 1 : n
  end
  out << (" " * (finish - start))
  finish
end

# import 识别：分号或换行（或文件头）之后，任意缩进、重复属性、
# 可选 import kind，随后是模块根（允许子路径，只取首段）。
IMPORT_SCAN_RE = /
  (?:\A|[\n;])
  \s*
  (?:@[A-Za-z_]\w*\s+)*
  import\s+
  (?:(?:struct|class|enum|protocol|func|var|let|typealias|extension|subtype)\s+)?
  ([A-Za-z_][A-Za-z0-9_]*)
/x.freeze

def scan_imports(dir)
  mods = []
  Dir.glob(File.join(dir, "**", "*.swift")).sort.each do |path|
    strip_code(File.read(path)).scan(IMPORT_SCAN_RE).each do |m|
      name = Array(m).first.to_s.split(".").first
      mods << name if name && !name.empty? && !mods.include?(name)
    end
  end
  mods
end

def check_sources(base)
  errors = []
  %w[PluginKernel/BusinessPlugins PluginKernel/ClipboardDomain PluginKernel/ScreenshotSession PluginKernel/ScreenshotEditor PlatformServices/Providers].each do |path|
    if File.directory?(File.join(base, "MacTool", path))
      errors << "边界错误：业务实现不得放在基础模块 #{path}"
    end
  end
  MODULES.each do |mod|
    dir = File.join(base, "MacTool", mod)
    unless File.directory?(dir)
      errors << "边界错误：缺少模块目录 #{dir}"
      next
    end
    scan_imports(dir).each do |imp|
      if HOST_MODULES.include?(imp)
        errors << "边界错误：模块 #{mod} 导入了宿主/测试模块 #{imp}"
      elsif imp == "AppKit"
        unless APPKIT_ALLOWED.include?(mod)
          errors << "边界错误：模块 #{mod} 导入了 AppKit（仅 PluginUI/PlatformServices 允许）"
        end
      elsif imp == "SwiftUI"
        unless SWIFTUI_ALLOWED.include?(mod)
          errors << "边界错误：模块 #{mod} 导入了 SwiftUI（仅 PluginUI 允许）"
        end
      elsif MODULES.include?(imp)
        allowed = EXPECTED_DEPS[mod] || []
        unless allowed.include?(imp)
          errors << "边界错误：模块 #{mod} 导入了未声明的平台模块 #{imp}"
        end
      end
    end
  end
  host_dir = File.join(base, "MacTool", "App")
  forbidden = %w[FeaturePlugins ProviderPlugins NativeFeatureRuntime NativeFeatureClipboardRuntime NativeFeatureScreenshotRuntime NativeFeatureLauncherRuntime NativeFeatureScrollRuntime NativeFeatureContracts]
  scan_imports(host_dir).each do |imp|
    errors << "边界错误：空宿主不得导入业务模块 #{imp}" if forbidden.include?(imp)
  end
  Dir.glob(File.join(host_dir, "**", "*.swift")).each do |path|
    code = strip_code(File.read(path))
    if code.match?(/\b(ClipboardController|ScreenshotController|LauncherController|ScrollController|BuiltInFeatureComposition)\b/)
      errors << "边界错误：空宿主不得引用业务 Controller：#{path}"
    end
  end
  errors
end

# ---- 项目配置（真实 YAML）-------------------------------------------------

def load_project_yaml(path)
  begin
    YAML.safe_load(File.read(path), aliases: true)
  rescue Psych::SyntaxError, ArgumentError, TypeError, NoMethodError
    YAML.load_file(path)
  end
end

# 把 settings（base + configs.*）展平为 { "base"|"cfg 名" => {key => value} }。
def settings_pairs(settings)
  result = {}
  return result unless settings.is_a?(Hash)
  if settings["base"].is_a?(Hash)
    base = {}
    settings["base"].each { |k, v| base[k.to_s] = v }
    result["base"] = base
  end
  if settings["configs"].is_a?(Hash)
    settings["configs"].each do |cfg, s|
      next unless s.is_a?(Hash)
      h = {}
      s.each { |k, v| h[k.to_s] = v }
      result[cfg.to_s] = h
    end
  end
  result
end

# 继承链：target.configs[cfg] → target.base → global.configs[cfg] → global.base。
# 区分 nil（未设置）与空字符串（显式置空，视为有效覆盖）。
def effective_setting(target_pairs, global_pairs, cfg, key)
  if cfg == "__base__"
    return target_pairs.dig("base", key) unless target_pairs.dig("base", key).nil?
    return global_pairs.dig("base", key)
  end
  v = target_pairs.dig(cfg, key)
  v = target_pairs.dig("base", key) if v.nil?
  v = global_pairs.dig(cfg, key) if v.nil?
  v = global_pairs.dig("base", key) if v.nil?
  v
end

def check_test_entry_settings(spec)
  errors = []
  targets = spec["targets"] || {}
  t = targets["MacToolPlatformTests"]
  return ["边界错误：project.yml 缺少 target MacToolPlatformTests"] unless t
  target_pairs = settings_pairs(t["settings"])
  global_pairs = settings_pairs(spec["settings"])
  config_names = (target_pairs.keys + global_pairs.keys).uniq - ["base"]
  config_names = ["__base__"] if config_names.empty?
  config_names.each do |cfg|
    th = effective_setting(target_pairs, global_pairs, cfg, "TEST_HOST")
    bl = effective_setting(target_pairs, global_pairs, cfg, "BUNDLE_LOADER")
    unless th.nil? || th.to_s.strip.empty?
      errors << "边界错误：独立测试入口 MacToolPlatformTests 在 #{cfg} 配置的" \
                "有效 TEST_HOST 非空（不得依赖应用宿主）"
    end
    next if bl.nil? || bl.to_s.strip.empty?
    unless bl.to_s =~ /\A\$\(?TEST_HOST\)?\z/
      errors << "边界错误：独立测试入口 MacToolPlatformTests 在 #{cfg} 配置设置了" \
                " BUNDLE_LOADER=#{bl.inspect}（无有效 TEST_HOST，不得依赖应用宿主）"
    end
  end
  errors
end

def check_project(base)
  path = File.join(base, "project.yml")
  return ["边界错误：未找到 #{path}"] unless File.file?(path)
  spec = load_project_yaml(path)
  targets = spec["targets"] || {}
  errors = []
  EXPECTED_DEPS.each do |name, want|
    t = targets[name]
    unless t
      errors << "边界错误：project.yml 缺少 target #{name}"
      next
    end
    got = Array(t["dependencies"]).map do |d|
      d.is_a?(Hash) ? d["target"] : d
    end.compact.map(&:to_s)
    unless got.sort == want.sort
      errors << "边界错误：target #{name} 的依赖为 #{got.sort.inspect}，" \
                "与依赖图不符（应为 #{want.sort.inspect}）"
    end
    if got.include?("MacTool")
      errors << "边界错误：target #{name} 不得依赖宿主应用 MacTool"
    end
  end
  MODULES.each do |name|
    t = targets[name]
    unless t && t["type"] == "library.static"
      actual = t ? t["type"].inspect : "缺失"
      errors << "边界错误：target #{name} 应为静态库（library.static），实际为 #{actual}"
    end
  end
  pt = targets["MacToolPlatformTests"]
  if pt.nil?
    errors << "边界错误：project.yml 缺少 target MacToolPlatformTests"
  elsif pt["type"] != "bundle.unit-test"
    errors << "边界错误：MacToolPlatformTests 应为 bundle.unit-test，实际为 #{pt["type"].inspect}"
  end
  errors + check_test_entry_settings(spec)
end

# ---- 生成工程（pbxproj 真实构建图）----------------------------------------

def check_generated(base)
  pbx = File.join(base, "MacTool.xcodeproj", "project.pbxproj")
  return ["边界错误：未找到生成的 #{pbx}，请先运行 xcodegen generate"] unless File.file?(pbx)
  raw = IO.popen(["plutil", "-convert", "json", "-o", "-", pbx], &:read)
  return ["边界错误：无法解析 #{pbx}（plutil 转换为空）"] if raw.nil? || raw.strip.empty?
  json = JSON.parse(raw)
  objects = json["objects"] || {}
  targets = {}
  proxies = {}
  objects.each do |id, o|
    next unless o.is_a?(Hash)
    case o["isa"]
    when "PBXNativeTarget" then targets[id] = o
    when "PBXContainerItemProxy"
      proxies[id] = o["remoteGlobalIDString"] if o["proxyType"] == 2
    end
  end
  graph = {}
  targets.each do |id, t|
    deps = Array(t["dependencies"]).map do |did|
      d = objects[did]
      next nil unless d.is_a?(Hash)
      tid = d["target"]
      tid = proxies[d["targetProxy"]] if tid.nil? || !targets.key?(tid)
      t2 = targets[tid]
      next nil unless t2.is_a?(Hash)
      t2["name"] || t2["productName"]
    end.compact
    graph[t["name"]] = deps
  end
  EXPECTED_DEPS.map do |name, want|
    got = graph[name]
    if got.nil?
      "边界错误：生成工程缺少 target #{name}"
    elsif got.sort != want.sort
      "边界错误：生成工程中 target #{name} 的依赖为 #{got.sort.inspect}，" \
        "与依赖图不符（应为 #{want.sort.inspect}）"
    end
  end.compact
end

def run_checks(base, include_generated: true)
  errors = check_sources(base) + check_project(base)
  errors += check_generated(base) if include_generated
  errors
end

# ---- 自检夹具 --------------------------------------------------------------

def copy_fixture(src_root, dst)
  FileUtils.cp_r(File.join(src_root, "MacTool"), File.join(dst, "MacTool"))
  FileUtils.cp(File.join(src_root, "project.yml"), dst)
  FileUtils.cp_r(File.join(src_root, "Plugins"), File.join(dst, "Plugins")) if File.directory?(File.join(src_root, "Plugins"))
end

def append(path, text)
  File.write(path, File.read(path) + text)
end

def edit_yaml(base)
  path = File.join(base, "project.yml")
  spec = load_project_yaml(path)
  result = yield spec["targets"] || {}, spec
  File.write(path, YAML.dump(spec))
  result
end

def report_case(ok, label, errors)
  if ok
    puts "#{label}：通过"
    []
  else
    errors.each { |e| puts e }
    ["#{label}：未达预期"]
  end
end

def self_test(root)
  failures = []

  # 正例 0：真实仓库与生成工程本身必须通过（含 pbxproj 真实构建图检查）。
  errors = run_checks(root, include_generated: true)
  failures.concat(report_case(errors.empty?, "正例 0（当前仓库 + 生成工程）", errors))

  Dir.mktmpdir("boundary-selftest") do |tmp|
    # 正例 1：PlatformServices 允许 AppKit（系统适配）。
    copy_fixture(root, tmp)
    append(File.join(tmp, "MacTool", "PlatformServices", "PlatformServices.swift"),
           "\nimport AppKit\n")
    errors = run_checks(tmp, include_generated: false)
    failures.concat(report_case(errors.empty?, "正例 1（PlatformServices 导入 AppKit）", errors))

    # 正例 2：合法 import 变体（@_exported/@testable、缩进、kind）与注释/字符串不误报。
    copy_fixture(root, tmp)
    append(File.join(tmp, "MacTool", "PluginSDK", "PluginSDK.swift"),
           "\n@_exported import CoreTypes\n    @testable import ServiceContracts\n" \
           "import struct ServiceContracts.ServiceContractsModule\n")
    append(File.join(tmp, "MacTool", "CoreTypes", "CoreTypes.swift"),
           "\n// import AppKit\n/* import SwiftUI */\nlet s = \"import AppKit\"\n")
    errors = run_checks(tmp, include_generated: false)
    failures.concat(report_case(errors.empty?, "正例 2（合法 import 变体与注释/字符串）", errors))

    # 正例 3：PluginUI 允许 AppKit 与 SwiftUI。
    copy_fixture(root, tmp)
    append(File.join(tmp, "MacTool", "PluginUI", "PluginUI.swift"), "\nimport SwiftUI\n")
    errors = run_checks(tmp, include_generated: false)
    failures.concat(report_case(errors.empty?, "正例 3（PluginUI 导入 SwiftUI）", errors))

    # 正例 4：三引号多行字符串正文中的 import 不误报（回归 2 的正例面）。
    copy_fixture(root, tmp)
    append(File.join(tmp, "MacTool", "CoreTypes", "CoreTypes.swift"),
           "\nlet template = \"\"\"\nimport AppKit\n\"\"\"\n")
    errors = run_checks(tmp, include_generated: false)
    failures.concat(report_case(errors.empty?, "正例 4（多行字符串正文含 import）", errors))

    # 正例 5：target configs.Debug 的 BUNDLE_LOADER=$(TEST_HOST) 且 TEST_HOST 缺省，不误报。
    copy_fixture(root, tmp)
    edit_yaml(tmp) do |targets|
      t = targets["MacToolPlatformTests"]
      t["settings"] ||= {}
      t["settings"]["configs"] ||= {}
      t["settings"]["configs"]["Debug"] ||= {}
      t["settings"]["configs"]["Debug"]["BUNDLE_LOADER"] = "$(TEST_HOST)"
    end
    errors = run_checks(tmp, include_generated: false)
    failures.concat(report_case(errors.empty?, "正例 5（configs.Debug BUNDLE_LOADER=$(TEST_HOST) 透传）", errors))

    # 正例 6：全局 settings.base 的 BUNDLE_LOADER=$(TEST_HOST) 且 TEST_HOST 缺省，不误报。
    copy_fixture(root, tmp)
    edit_yaml(tmp) do |_targets, spec|
      spec["settings"] ||= {}
      spec["settings"]["base"] ||= {}
      spec["settings"]["base"]["BUNDLE_LOADER"] = "$(TEST_HOST)"
    end
    errors = run_checks(tmp, include_generated: false)
    failures.concat(report_case(errors.empty?, "正例 6（全局 base BUNDLE_LOADER=$(TEST_HOST) 透传）", errors))
  end

  # 负例：每个用例使用独立干净副本，并核对报告的违规原因。
  negatives = [
    ["宿主重新依赖业务库",
     ->(t) { edit_yaml(t) { |targets| targets["MacTool"]["dependencies"] << {"target" => "NativeFeatureRuntime"} } },
     ["target MacTool", "与依赖图不符"]],
    ["宿主重新引用截图 Controller",
     ->(t) { append(File.join(t, "MacTool", "App", "MacToolAppDelegate.swift"), "\nlet invalidBusiness: ScreenshotController? = nil\n") },
     ["空宿主不得引用业务 Controller"]],
    ["业务插件放回 PluginKernel",
     ->(t) { FileUtils.mkdir_p(File.join(t, "MacTool", "PluginKernel", "BusinessPlugins")) },
     ["业务实现不得放在基础模块", "PluginKernel/BusinessPlugins"]],
    ["FeaturePlugins 越级导入 PluginKernel",
     ->(t) { append(File.join(t, "MacTool", "FeaturePlugins", "HostedFeaturePlugin.swift"), "\nimport PluginKernel\n") },
     ["模块 FeaturePlugins", "未声明的平台模块 PluginKernel"]],
    # 回归 1：同一行分号分隔的第二个 import。
    ["CoreTypes 同一行分号分隔导入 AppKit",
     ->(t) { append(File.join(t, "MacTool", "CoreTypes", "CoreTypes.swift"),
                    "\nimport Foundation; import AppKit\n") },
     ["模块 CoreTypes", "AppKit"]],
    # 回归 3：嵌套块注释结束后的真实导入。
    ["CoreTypes 嵌套块注释结束后导入 AppKit",
     ->(t) { append(File.join(t, "MacTool", "CoreTypes", "CoreTypes.swift"),
                    "\n/* outer /* inner */\n*/ import AppKit\n") },
     ["模块 CoreTypes", "AppKit"]],
    ["CoreTypes 以 @_exported 导入 AppKit",
     ->(t) { append(File.join(t, "MacTool", "CoreTypes", "CoreTypes.swift"),
                    "\n@_exported import AppKit\n") },
     ["模块 CoreTypes", "AppKit"]],
    ["ServiceContracts 缩进导入越级模块 PluginKernel",
     ->(t) { append(File.join(t, "MacTool", "ServiceContracts", "ServiceContracts.swift"),
                    "\n    import PluginKernel\n") },
     ["模块 ServiceContracts", "未声明的平台模块 PluginKernel"]],
    ["PluginKernel 以 @preconcurrency 导入 AppKit",
     ->(t) { append(File.join(t, "MacTool", "PluginKernel", "PluginKernel.swift"),
                    "\n@preconcurrency import AppKit\n") },
     ["模块 PluginKernel", "AppKit"]],
    ["ExtensionTransport 以 import kind 形式导入越级模块",
     ->(t) { append(File.join(t, "MacTool", "ExtensionTransport", "ExtensionTransport.swift"),
                    "\nimport struct PluginKernel.PluginKernelModule\n") },
     ["模块 ExtensionTransport", "PluginKernel"]],
    ["target CoreTypes 依赖宿主应用 MacTool",
     ->(t) { edit_yaml(t) { |targets| targets["CoreTypes"]["dependencies"] = [{ "target" => "MacTool" }] } },
     ["target CoreTypes", "不得依赖宿主应用 MacTool"]],
    # 回归 4：配置级与继承级 TEST_HOST/BUNDLE_LOADER。
    ["独立测试入口 target base 设置 TEST_HOST",
     ->(t) { edit_yaml(t) { |targets|
       targets["MacToolPlatformTests"]["settings"] ||= {}
       targets["MacToolPlatformTests"]["settings"]["base"] ||= {}
       targets["MacToolPlatformTests"]["settings"]["base"]["TEST_HOST"] =
         "$(BUILT_PRODUCTS_DIR)/MacTool.app/Contents/MacOS/MacTool"
     } },
     ["MacToolPlatformTests", "TEST_HOST"]],
    ["独立测试入口 configs.Debug 设置 TEST_HOST",
     ->(t) { edit_yaml(t) { |targets|
       targets["MacToolPlatformTests"]["settings"] ||= {}
       targets["MacToolPlatformTests"]["settings"]["configs"] ||= {}
       targets["MacToolPlatformTests"]["settings"]["configs"]["Debug"] ||= {}
       targets["MacToolPlatformTests"]["settings"]["configs"]["Debug"]["TEST_HOST"] =
         "$(BUILT_PRODUCTS_DIR)/MacTool.app/Contents/MacOS/MacTool"
     } },
     ["MacToolPlatformTests", "TEST_HOST"]],
    ["全局 configs.Debug 设置有效 BUNDLE_LOADER（无 TEST_HOST）",
     ->(t) { edit_yaml(t) { |_targets, spec|
       spec["settings"] ||= {}
       spec["settings"]["configs"] ||= {}
       spec["settings"]["configs"]["Debug"] ||= {}
       spec["settings"]["configs"]["Debug"]["BUNDLE_LOADER"] =
         "$(BUILT_PRODUCTS_DIR)/MacTool.app/Contents/MacOS/MacTool"
     } },
     ["MacToolPlatformTests", "BUNDLE_LOADER"]],
    ["独立测试入口全局继承 base TEST_HOST",
     ->(t) { edit_yaml(t) { |_targets, spec|
       spec["settings"] ||= {}
       spec["settings"]["base"] ||= {}
       spec["settings"]["base"]["TEST_HOST"] = "$(BUILT_PRODUCTS_DIR)/MacTool.app/Contents/MacOS/MacTool"
     } },
     ["MacToolPlatformTests", "TEST_HOST"]],
    ["PluginSDK 改为动态库",
     ->(t) { edit_yaml(t) { |targets| targets["PluginSDK"]["type"] = "library.dynamic" } },
     ["PluginSDK", "library.static"]],
  ]

  negatives.each_with_index do |(title, inject, expected_reasons), idx|
    Dir.mktmpdir("boundary-negative") do |tmp|
      copy_fixture(root, tmp)
      inject.call(tmp)
      errors = run_checks(tmp, include_generated: false)
      reasons_matched = expected_reasons.all? { |s| errors.any? { |e| e.include?(s) } }
      ok = !errors.empty? && reasons_matched
      if ok
        puts "负例 #{idx + 1} 通过：#{title}"
      else
        errors.each { |e| puts e }
        puts "负例 #{idx + 1} 失败：#{title}（预期原因 #{expected_reasons.inspect}）"
        failures << "负例 #{idx + 1} 失败：#{title}"
      end
    end
  end

  failures
end

if self_test_mode
  failures = self_test(root)
  if failures.empty?
    puts "边界检查自验证通过：正例均放行，负例均被检出且原因匹配"
  else
    failures.each { |f| puts "自检失败：#{f}" }
    exit 1
  end
else
  errors = run_checks(root, include_generated: true)
  if errors.empty?
    puts "模块边界检查通过"
  else
    errors.each { |e| puts e }
    exit 1
  end
end
RB

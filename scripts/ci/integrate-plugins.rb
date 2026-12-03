#!/usr/bin/env ruby
# 在瘦身 SDK 解压根目录执行（目录下有 HBuilder-Hello/ 与 SDK/）。
# 作用：把两个原生插件集成进 HBuilder-Hello 工程的 HBuilder target（xcodeproj 编辑）。
# 环境变量：IOS_BUNDLE_ID（由工作流从渠道 oem.json 动态注入，无默认明文值）
require 'pathname'
require 'xcodeproj'

bundle_id = ENV.fetch('IOS_BUNDLE_ID', '')
abort '!! IOS_BUNDLE_ID 未设置（应由工作流从渠道 oem.json 动态注入）' if bundle_id.empty?
proj_path = 'HBuilder-Hello/HBuilder-Hello.xcodeproj'

project = Xcodeproj::Project.open(proj_path)
# 用 product_type 找 app target，不依赖 target 名（SDK 工程实际 target 名是 HBuilder）
target = project.targets.find { |t| t.product_type == 'com.apple.product-type.application' }
abort '!! app target not found（工程结构异常）' if target.nil?
puts "Target: #{target.name}"

main = project.main_group

# PlugIns group 建在 main 根，path 相对工程根指向 target 源码目录下的 PlugIns
# 工程根 = sdk-root/HBuilder-Hello/，target 源码目录 = sdk-root/HBuilder-Hello/HBuilder-Hello/
plugins = main.find_subpath('PlugIns', true)
plugins.path = 'HBuilder-Hello/PlugIns'

def add_sources(group, dir, target)
  added = 0
  return added unless File.directory?(dir)
  Dir.glob(File.join(dir, '*')).sort.each do |f|
    next if File.directory?(f)
    base = File.basename(f)
    next if group.files.any? { |x| x.path == base }
    ref = group.new_file(base)
    if base.end_with?('.m', '.mm')
      target.add_file_references([ref])
      added += 1
    end
  end
  added
end

# 1) Monitor-Player 源码进编译
mon = plugins.find_subpath('DoorMasterMonitorPlayer', true)
mon.path = 'DoorMasterMonitorPlayer'
n = add_sources(mon, 'HBuilder-Hello/HBuilder-Hello/PlugIns/DoorMasterMonitorPlayer', target)
puts "Monitor-Player: #{n} 个源文件加入编译"

# 1.6) Jly-JPush：极光推送桥接（源码 + 极光 SDK）。
# 仅当渠道配置了极光 AppKey 时集成：未开通 iOS 推送的渠道（rongyifu /
# xinglianyun）保持与原构建完全一致，不引入极光 SDK 依赖（缺 SDK 也不会中止）。
jpush_enabled = !ENV['IOS_JPUSH_APP_KEY'].to_s.strip.empty?
push_src_rel = 'HBuilder-Hello/HBuilder-Hello/PlugIns/JlyPush'
jpush_sdk_rel = 'HBuilder-Hello/HBuilder-Hello/PlugIns/JPush'
jpush_dynamic = []
jpush_sdk = {}
if jpush_enabled
  abort "!! 未找到 JlyPush 源码目录: #{push_src_rel}" unless File.directory?(push_src_rel)

  push = plugins.find_subpath('JlyPush', true)
  push.path = 'JlyPush'
  pn = add_sources(push, push_src_rel, target)
  puts "JlyPush: #{pn} 个源文件加入编译"
  module_added = push.files.any? { |f| File.basename(f.path.to_s) == 'JlyPushModule.m' }
  abort '!! JlyPushModule.m 未加入编译（swizzling 与 JS 桥接会全部失效）' if pn.zero? && !module_added

  jpush_group = plugins.find_subpath('JPush', true)
  jpush_group.path = 'JPush'
  # 极光 5.x 起官方只发 xcframework，且是 library 型（不是 framework 型）：
  #   <name>.xcframework/Info.plist 里 LibraryPath=libJPush.a / HeadersPath=Headers
  #   <name>.xcframework/ios-arm64/{libJPush.a, Headers/, JPush.swiftmodule/}
  # 因此不能按 <name>.framework 引用，只能直接链接 device slice 里的 .a，
  # 并把 slice/Headers 加进 HEADER_SEARCH_PATHS（插件按 #import <JPUSHService.h> 引入）。
  { 'JPush' => ['jpush-ios-*.xcframework', 'libJPush.a'],
    'JCore' => ['jcore*-ios-*.xcframework', 'libJCore.a'] }.each do |name, (pattern, lib_name)|
    found = Dir.glob(File.join(jpush_sdk_rel, '**', pattern)).first
    abort "!! 缺少 #{pattern}（极光 iOS SDK 未下载或解压失败，目录 #{jpush_sdk_rel}）" if found.nil?

    base = File.basename(found)                     # jpush-ios-6.3.0.xcframework
    slice_rel = File.join(base, 'ios-arm64')        # archive 只出 arm64，只需设备切片
    lib_rel = File.join(slice_rel, lib_name)
    lib_full = File.join(jpush_sdk_rel, lib_rel)
    abort "!! #{base} 缺少设备切片 #{lib_rel}（资产不完整）" unless File.file?(lib_full)

    ref = jpush_group.files.find { |x| x.path == lib_rel } || jpush_group.new_file(lib_rel)
    unless target.frameworks_build_phase.files.any? { |bf| bf.file_ref == ref }
      target.frameworks_build_phase.add_file_reference(ref)
    end

    slice_path = "$(SRCROOT)/#{jpush_sdk_rel.sub(%r{\AHBuilder-Hello/}, '')}/#{slice_rel}"
    headers_rel = "#{slice_path}/Headers"
    jpush_sdk[name] = { xcframework: base, slice: File.join(jpush_sdk_rel, slice_rel),
                        slice_path: slice_path, headers: headers_rel }

    # 静态库（ar archive）：只 Link 不 Embed，嵌进 IPA 会让 App Store Connect 报 INVALID_BINARY。
    jpush_dynamic << ref if `file -b "#{lib_full}" 2>/dev/null`.include?('dynamically linked')
  end
  puts "JPush: #{jpush_sdk.values.map { |v| v[:xcframework] }.join(' + ')} 已链接（动态库 #{jpush_dynamic.size} 个）"

  # 极光 6.2.1+ 的静态库里含 Swift 代码（libJPush.a 内的 swiftCompatibility* 符号），
  # 纯 ObjC 宿主直接链接会报 Undefined symbols: swiftCompatibilityConcurrency 等。
  # 官方给的口径是给 target 加一个空 Swift 文件 + SWIFT_VERSION，让链接器带上 Swift 运行时。
  swift_bridge_rel = File.join(jpush_sdk_rel, 'JPushSwiftBridge.swift')
  File.write(swift_bridge_rel, "// 极光 SDK Swift 运行时桥接，内容空即可，勿删。\nimport Foundation\n")
  swift_ref = jpush_group.files.find { |f| File.basename(f.path.to_s) == 'JPushSwiftBridge.swift' } ||
              jpush_group.new_file('JPushSwiftBridge.swift')
  unless target.source_build_phase.files.any? { |bf| bf.file_ref == swift_ref }
    target.source_build_phase.add_file_reference(swift_ref)
  end
  puts 'JPush: 已加入空 Swift 桥接文件（规避 Swift 运行时未定义符号）'
else
  puts 'Jly-JPush: 渠道未配置 IOS_JPUSH_APP_KEY，跳过推送插件集成'
end

jpush_dynamic.each do |ref|
  embed_phase = target.copy_files_build_phases.find do |p|
    p.name.to_s == 'Embed Frameworks' || p.dst_subfolder_spec.to_s == '10'
  end
  if embed_phase.nil?
    embed_phase = target.new_copy_files_build_phase('Embed Frameworks')
    embed_phase.dst_subfolder_spec = '10'
  end
  next if embed_phase.files.any? { |bf| bf.file_ref == ref }
  added_file = embed_phase.add_file_reference(ref)
  added_file = added_file.first if added_file.is_a?(Array)
  if added_file.respond_to?(:settings=)
    added_file.settings = { 'ATTRIBUTES' => ['CodeSignOnCopy', 'RemoveHeadersOnCopy'] }
  end
end

# 1.2) ATT 屏蔽：SDK 启动会请求跟踪授权，App 不做追踪，
# Info.plist 已删除 NSUserTrackingUsageDescription（否则无法提交审核），
# 这里把请求固定为「拒绝」，避免系统以隐私违规终止进程。
require 'fileutils'
guard_dir = 'HBuilder-Hello/HBuilder-Hello/PlugIns/ATTGuard'
FileUtils.mkdir_p(guard_dir)
guard_src = File.join(ENV.fetch('GITHUB_WORKSPACE', File.expand_path('..')), 'scripts/ci/native/ATTGuard.m')
abort "!! 未找到 ATTGuard.m: #{guard_src}" unless File.file?(guard_src)
FileUtils.cp(guard_src, guard_dir)
guard = plugins.find_subpath('ATTGuard', true)
guard.path = 'ATTGuard'
already_added = guard.files.any? { |f| File.basename(f.path.to_s) == 'ATTGuard.m' }
gn = add_sources(guard, guard_dir, target)
abort '!! ATTGuard.m 未加入编译，ATT 请求将导致崩溃' if gn.zero? && !already_added
puts "ATTGuard: #{gn} 个源文件加入编译"

# 1.5) MobileVLCKit 高级播放内核（H265/RTMP/FLV/WSS-FLV）。
# 由 prepare 工作流把 MobileVLCKit.xcframework 放置到 PlugIns/MobileVLCKit/。
# 存在则 Link + Embed（该 framework 是动态库，必须同时 embed），并加 FRAMEWORK_SEARCH_PATHS。
vlc_src_rel = 'HBuilder-Hello/HBuilder-Hello/PlugIns/MobileVLCKit'
# 递归查找：tar 包可能带一层包装目录，只查一级会漏命中并静默跳过，
# 导致打出"没有 VLC 内核"的包（本项目 iOS 全部监控流都是 H265 TS/FMP4，缺它必黑屏）。
vlc_xcframework = Dir.glob(File.join(vlc_src_rel, '**', '*.xcframework')).first
if vlc_xcframework
  vlc = plugins.find_subpath('MobileVLCKit', true)
  vlc.path = 'MobileVLCKit'
  base = File.basename(vlc_xcframework)
  vlc_ref = vlc.files.find { |x| x.path == base } || vlc.new_file(base)
  # Link binary
  unless target.frameworks_build_phase.files.any? { |bf| bf.file_ref == vlc_ref }
    target.frameworks_build_phase.add_file_reference(vlc_ref)
  end
  # Embed Frameworks（动态库必须 embed 到产物，并随包签名）
  embed_phase = target.copy_files_build_phases.find do |p|
    p.name.to_s == 'Embed Frameworks' || p.dst_subfolder_spec.to_s == '10'
  end
  if embed_phase.nil?
    embed_phase = target.new_copy_files_build_phase('Embed Frameworks')
    embed_phase.dst_subfolder_spec = '10'
  end
  unless embed_phase.files.any? { |bf| bf.file_ref == vlc_ref }
    added_file = embed_phase.add_file_reference(vlc_ref)
    added_file = added_file.first if added_file.is_a?(Array)
    # 动态库必须 CodeSignOnCopy，否则 IPA 内 framework 可能未随宿主重签名。
    if added_file.respond_to?(:settings=)
      added_file.settings = { 'ATTRIBUTES' => ['CodeSignOnCopy', 'RemoveHeadersOnCopy'] }
    end
  end
  puts "MobileVLCKit: 已 Link+Embed #{base}"
else
  missing_message = 'MobileVLCKit: PlugIns/MobileVLCKit 下未找到 .xcframework（H265/TS/FMP4 高级流将不可用）'
  # CI 侧设置 REQUIRE_MOBILEVLCKIT=1：缺 VLC 直接失败，禁止再产出"能装上但播不了监控"的包。
  if ENV['REQUIRE_MOBILEVLCKIT'].to_s == '1'
    abort "#{missing_message}；已设置 REQUIRE_MOBILEVLCKIT=1，中止构建。请检查 MobileVLCKit 资产是否解压到 #{vlc_src_rel}。"
  end
  puts "::warning::#{missing_message}"
end

# 2) TRTC framework Link + Embed，bundle 进 Resources
# 【暂不使用 TRTC】临时禁用，排除第三方 SDK 导致 INVALID_BINARY 的嫌疑。恢复时取消下方注释。
# trtc = plugins.find_subpath('TRTC', true)
# trtc.path = 'TRTC'
# frameworks = %w[TXLiteAVSDK_TRTC.framework DMTRTCSDK.framework]
# frameworks.each do |fw|
#   next if trtc.files.any? { |x| x.path == fw }
#   target.frameworks_build_phase.add_file_reference(trtc.new_file(fw))
# end
# embed_phase = target.copy_files_build_phases.find { |p| p.name.to_s == 'Embed Frameworks' || p.dst_subfolder_spec.to_s == '10' }
# if embed_phase.nil?
#   embed_phase = target.new_copy_files_build_phase('Embed Frameworks')
#   embed_phase.dst_subfolder_spec = '10'
# end
# frameworks.each do |fw|
#   ref = trtc.files.find { |x| x.path == fw }
#   next if ref.nil?
#   next if embed_phase.files.any? { |bf| bf.file_ref == ref }
#   embed_phase.add_file_reference(ref)
# end
# unless trtc.files.any? { |x| x.path == 'dmtrtcresource.bundle' }
#   target.resources_build_phase.add_file_reference(trtc.new_file('dmtrtcresource.bundle'))
# end
# puts 'TRTC: framework Link+Embed + bundle Resources 完成'
puts 'TRTC 已禁用（暂不使用），未集成 framework'

# 3) 补系统库 AVKit/QuartzCore（工程已链 AVFoundation/CoreMedia/libresolv/libc++/Accelerate）
# 开通 iOS 推送时再补极光依赖的系统库（静态库里引用了这些符号）。
system_frameworks = %w[AVKit QuartzCore]
if jpush_enabled
  # 静态库符号实测（nm/strings 扫 slice 内 .a）：libJPush.a 引用 CLLocationManager、
  # WKWebView、SecItem*；libJCore.a 引用 CLLocationManager、CTTelephonyNetworkInfo、
  # SCNetworkReachability。缺哪个就会在 link 阶段 undefined symbol。
  system_frameworks += %w[UserNotifications CoreTelephony SystemConfiguration CFNetwork Security CoreLocation WebKit]
end
system_frameworks.each do |fw|
  exists = target.frameworks_build_phase.files.any? do |bf|
    bf.file_ref && bf.file_ref.display_name == "#{fw}.framework"
  end
  next if exists
  ref = main.new_file("#{fw}.framework")
  ref.source_tree = 'SDKROOT'
  ref.path = "System/Library/Frameworks/#{fw}.framework"
  ref.last_known_file_type = 'wrapper.framework'
  target.frameworks_build_phase.add_file_reference(ref)
end
puts '系统库 AVKit/QuartzCore 已确保链接'

# 4) PrivacyInfo.xcprivacy
# SDK 4.87 工程的 project.pbxproj 同时注册了 SDK/PrivacyInfo.xcprivacy 和
# HBuilder-Hello/HBuilder-Hello/PrivacyInfo.xcprivacy 两个 Copy Bundle Resources 条目，
# Xcode 26 报 Multiple commands produce。保留 SDK 自带的那份（workflow 已覆盖内容），
# 从构建阶段和文件引用中移除 HBuilder-Hello 下的那份。
target.resources_build_phase.files.reject! do |bf|
  next false unless bf.file_ref
  path = bf.file_ref.real_path.to_s
  if path.include?('HBuilder-Hello/PrivacyInfo.xcprivacy') || path.include?('HBuilder-Hello/HBuilder-Hello/PrivacyInfo.xcprivacy')
    puts "移除构建引用: #{path}"
    true
  else
    false
  end
end
# 从 main group 中移除 HBuilder-Hello 下的 PrivacyInfo 文件引用
main.recursive_children.select do |x|
  x.is_a?(Xcodeproj::Project::Object::PBXFileReference) &&
    x.real_path.to_s.include?('HBuilder-Hello/PrivacyInfo.xcprivacy') &&
    !x.real_path.to_s.include?('SDK')
end.each do |ref|
  puts "移除文件引用: #{ref.real_path}"
  ref.remove_from_project
end

# 5) build settings
# 定位 DCloud 原生插件头文件目录，加入 HEADER_SEARCH_PATHS。
#
# UNI_EXPORT_METHOD / UNI_EXPORT_METHOD_SYNC 宏定义在 DCUniDefine.h，
# DCUniModule.h 只是基类声明。DMMonitorPluginCompat.h 会同时 import 两者，
# 任一未命中真实头，宏就退化为空操作（桩实现），插件方法不注册到 uni 运行时，
# JS 端 requireNativePlugin 拿到 null（methods: none）。
# 因此必须同时把 DCUniDefine.h 与 DCUniModule.h 所在目录写入 HEADER_SEARCH_PATHS。
#
# Xcode 工程在 HBuilder-Hello/HBuilder-Hello.xcodeproj，所以
#   $(PROJECT_DIR) = $(SRCROOT) = sdk-root/HBuilder-Hello
# 头文件通常在 SDK/ 目录下（sdk-root/SDK/inc/...），在 PROJECT_DIR 之外，
# 必须用 $(SRCROOT)/.. 回到 sdk-root 再拼接，不能直接 reject 掉。
project_dir_real = File.expand_path('HBuilder-Hello')
sdk_root_real = File.expand_path('.')

# 同时搜集宏定义头(DCUniDefine.h)与基类头(DCUniModule.h)的所有命中目录
dcmodule_hdrs = []
%w[DCUniDefine.h DCUniModule.h].each do |hdr|
  dcmodule_hdrs.concat(Dir.glob(File.join('HBuilder-Hello', '**', hdr)))
  dcmodule_hdrs.concat(Dir.glob(File.join('SDK', '**', hdr)))
  dcmodule_hdrs.concat(Dir.glob(File.join('**', hdr)))
end
dcmodule_dirs = dcmodule_hdrs
  .map { |hdr| File.dirname(File.expand_path(hdr)) }
  .uniq

# 显式探测 DCloud iOS 离线 SDK 标准头目录（4.x SDK 通常在 SDK/inc/ 下，
# 含 DCUniDefine.h / DCUniModule.h）。glob 在 framework Headers 等场景
# 偶发漏命中时兜底，避免因搜索失败而放弃写入 HEADER_SEARCH_PATHS。
%w[
  SDK/inc
  SDK/inc/DCUni
  SDK/inc/include
  SDK/Headers
  SDK/inc/Weex
  HBuilder-Hello/HBuilder-Hello/inc
].each do |d|
  next unless File.directory?(d)
  dcmodule_dirs |= [File.expand_path(d)]
end

header_search = dcmodule_dirs.map do |dir|
  rel_to_project = Pathname.new(dir).relative_path_from(Pathname.new(project_dir_real)).to_s
  if rel_to_project.start_with?('..')
    # 路径在 PROJECT_DIR 之外（如 SDK/ 目录），用 $(SRCROOT)/.. 回到 sdk-root
    rel_to_sdkroot = Pathname.new(dir).relative_path_from(Pathname.new(sdk_root_real)).to_s
    "$(SRCROOT)/../#{rel_to_sdkroot}"
  else
    "$(PROJECT_DIR)/#{rel_to_project}"
  end
end

if header_search.empty?
  puts 'DCloud 头文件: 未定位到 DCUniDefine.h/DCUniModule.h，插件将回退 DMMonitorPluginCompat 兼容桩'
  puts 'DCloud 头文件: 这会导致 UNI_EXPORT_METHOD 宏失效，插件方法不注册，requireNativePlugin 返回 null'
  puts "DCloud 头文件: 搜索范围 DCUniDefine.h + DCUniModule.h（HBuilder-Hello/** + SDK/** + **）"
  puts "DCloud 头文件: sdk-root = #{sdk_root_real}"
  puts "DCloud 头文件: project_dir = #{project_dir_real}"
else
  puts "DCloud 头文件: 命中真实头，HEADER_SEARCH_PATHS += #{header_search.inspect}"
end

# MobileVLCKit.xcframework 所在目录，供链接器搜索（ld: framework not found）
framework_search = []
framework_search << '$(SRCROOT)/HBuilder-Hello/PlugIns/MobileVLCKit' if vlc_xcframework

# 极光 xcframework 是 library 型，头文件在 device slice 的 Headers/ 下；
# 插件源码按 #import <JPUSHService.h> 引入，需把 slice/Headers 加入搜索路径。
if jpush_enabled && jpush_sdk['JPush']
  jpush_sdk.each_value do |sdk|
    header_search << sdk[:headers] if File.directory?(File.join(sdk[:slice], 'Headers'))
  end
  puts "极光头文件: HEADER_SEARCH_PATHS += #{jpush_sdk.values.map { |sdk| sdk[:headers] }.inspect}"
end

# DCloud 离线打包模板的 OTHER_LDFLAGS 里预置了 -lJPush / -lJCore（可选模块占位），
# 不把设备切片目录加进 LIBRARY_SEARCH_PATHS 会报 ld: library 'JPush' not found。
library_search = []
if jpush_enabled && jpush_sdk['JPush']
  library_search = jpush_sdk.values.map { |sdk| sdk[:slice_path] }
  puts "极光静态库: LIBRARY_SEARCH_PATHS += #{library_search.inspect}"
end

target.build_configurations.each do |c|
  # Xcode 26 最低支持的 iOS 部署目标为 15.0（低于此值 xcodebuild 会直接报错）
  c.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.0'
  # 仅 iPhone：关闭 iPad 支持，App Store Connect 不再要求 iPad 截屏
  c.build_settings['TARGETED_DEVICE_FAMILY'] = '1'
  c.build_settings['ARCHS'] = 'arm64'
  c.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] = bundle_id

  unless header_search.empty?
    hsp = c.build_settings['HEADER_SEARCH_PATHS'] || ['$(inherited)']
    hsp = hsp.is_a?(Array) ? hsp.dup : [hsp]
    hsp |= header_search
    c.build_settings['HEADER_SEARCH_PATHS'] = hsp
  end

  unless framework_search.empty?
    fsp = c.build_settings['FRAMEWORK_SEARCH_PATHS'] || ['$(inherited)']
    fsp = fsp.is_a?(Array) ? fsp.dup : [fsp]
    fsp |= framework_search
    c.build_settings['FRAMEWORK_SEARCH_PATHS'] = fsp
  end

  unless library_search.empty?
    lsp = c.build_settings['LIBRARY_SEARCH_PATHS'] || ['$(inherited)']
    lsp = lsp.is_a?(Array) ? lsp.dup : [lsp]
    lsp |= library_search
    c.build_settings['LIBRARY_SEARCH_PATHS'] = lsp
  end

  # 极光静态库需要 -ObjC（加载 category/类）与 zlib、resolv 系统库。
  if jpush_enabled
    ldflags = c.build_settings['OTHER_LDFLAGS'] || ['$(inherited)']
    ldflags = ldflags.is_a?(Array) ? ldflags.dup : [ldflags]
    ldflags |= %w[-ObjC -lz -lresolv]
    c.build_settings['OTHER_LDFLAGS'] = ldflags
    # 工程里有空 Swift 桥接文件，必须有 SWIFT_VERSION，否则 xcodebuild 直接报错。
    # 宿主原本没有 Swift 代码，这里仅在未设置时补默认值。
    c.build_settings['SWIFT_VERSION'] = '5.0' if c.build_settings['SWIFT_VERSION'].to_s.empty?
  end
end

project.save
puts '✅ xcodeproj 集成完成并保存'

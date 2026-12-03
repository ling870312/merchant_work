#!/usr/bin/env python3
"""统一修改 iOS 工程 Info.plist，替代 macOS 专有的 PlistBuddy。

在 Linux (ubuntu runner) 上执行，把所有 Info.plist 修改一次性完成：
- dcloud_appkey（SDK 运行时校验）
- CFBundleName / CFBundleDisplayName（应用名）
- CFBundleIdentifier（包名）
- CFBundleIconName
- CFBundleShortVersionString / CFBundleVersion（版本号）
- 清理损坏的隐私键并补齐用途说明（保留 SDK 自带的其它隐私键）
- UISupportedInterfaceOrientations（放开竖屏 + 横屏，监控播放器需要）
- UIDeviceFamily=[1]（仅 iPhone，不声明 iPad 支持，避免 iPadOS 启动崩溃）
- JPUSH_APP_KEY / JPUSH_CHANNEL / JPUSH_APS_PRODUCTION（极光推送，JlyPushModule 从 Info.plist 读取）

用法: python3 inject-ios-config.py <Info.plist 路径> \
        --appkey <key> --display-name <name> --bundle-id <id> \
        --version-name <ver> --version-code <code> \
        [--jpush-app-key <key> --jpush-channel <channel> --jpush-aps-production true|false]
"""
import plistlib
import re
import sys
import argparse


def main():
    parser = argparse.ArgumentParser(description='Inject iOS config into Info.plist')
    parser.add_argument('plist', help='Path to Info.plist')
    parser.add_argument('--appkey', required=True, help='DCloud appkey')
    parser.add_argument('--display-name', required=True, help='CFBundleDisplayName')
    parser.add_argument('--bundle-id', required=True, help='CFBundleIdentifier')
    parser.add_argument('--version-name', required=True, help='CFBundleShortVersionString')
    parser.add_argument('--version-code', required=True, help='CFBundleVersion')
    parser.add_argument('--jpush-app-key', default='', help='极光 AppKey（空则不下发推送配置）')
    parser.add_argument('--jpush-channel', default='', help='极光渠道名（缺失时用 developer-default）')
    parser.add_argument('--jpush-aps-production', default='true', choices=['true', 'false'],
                        help='APNs 环境：App Store / Ad Hoc 传 true，Debug 传 false')
    args = parser.parse_args()

    with open(args.plist, 'rb') as f:
        pl = plistlib.load(f)

    # 1. DCloud appkey
    pl['dcloud_appkey'] = args.appkey
    print(f'dcloud_appkey={args.appkey}')

    # 2. 应用名
    pl['CFBundleDisplayName'] = args.display_name
    pl['CFBundleName'] = 'Merchant'
    print(f'CFBundleDisplayName={args.display_name}')
    print('CFBundleName=Merchant')

    # 3. Bundle Identifier
    pl['CFBundleIdentifier'] = args.bundle_id
    print(f'CFBundleIdentifier={args.bundle_id}')

    # 4. App Icon
    pl['CFBundleIconName'] = 'AppIcon'
    print('CFBundleIconName=AppIcon')

    # 5. 版本号
    pl['CFBundleShortVersionString'] = args.version_name
    pl['CFBundleVersion'] = args.version_code
    print(f'CFBundleShortVersionString={args.version_name}')
    print(f'CFBundleVersion={args.version_code}')

    # 6. 清理损坏的隐私键并补齐用途说明
    #    只删明显损坏的键（" - 2" 后缀、空值），SDK 模板自带的其它隐私键必须保留：
    #    一旦把 App/SDK 实际会调用的 UsageDescription 删掉，调用对应 API 时会被
    #    TCC 以 __TCC_CRASHING_DUE_TO_PRIVACY_VIOLATION__ 直接终止（SIGABRT）。
    privacy_pattern = re.compile(r'^NS.*(UsageDescription|WhenInUse|Always|Tracking)')
    removed = []
    for k in list(pl.keys()):
        if ' - ' in k:
            del pl[k]
            removed.append(k)
            continue
        if privacy_pattern.match(k):
            value = pl.get(k)
            if not isinstance(value, str) or not value.strip():
                del pl[k]
                removed.append(k)
    if removed:
        print(f'已删除损坏隐私键: {removed}')

    required_privacy = {
        'NSCameraUsageDescription': '用于扫描商品条码、识别商品',
        'NSMicrophoneUsageDescription': '用于门店远程对讲语音通话',
        'NSPhotoLibraryUsageDescription': '用于上传商品图片、门店资料图片',
        'NSBluetoothAlwaysUsageDescription': '用于连接门店蓝牙设备（打印机、门禁控制器等）',
        'NSLocationWhenInUseUsageDescription': '用于获取门店位置、展示周边服务',
    }
    for key, value in required_privacy.items():
        pl[key] = value
    print(f'隐私用途说明已补齐: {",".join(required_privacy)}')

    # 麦克风说明必须保留：DCloud/H5+ SDK 内含录音与音视频采集 API 引用，
    # 即使业务侧未启用对讲，缺键也会被上传校验判 ITMS-90683 拒绝。

    # ATT：App 不做跨 App 追踪，必须移除该键，否则 App Store Connect 要求
    # 在 App 隐私里声明「数据用于追踪」而无法提交审核。
    # SDK 启动的跟踪授权请求由编译进 App 的 ATTGuard.m 固定返回「拒绝」。
    if pl.pop('NSUserTrackingUsageDescription', None) is not None:
        print('已移除 NSUserTrackingUsageDescription（不做追踪）')

    # 7. 屏幕方向：放开竖屏 + 横屏（门店监控播放器"横屏"需要）。
    #    manifest.json 的 app-plus.screenOrientation 只对 DCloud 云打包生效；
    #    离线 SDK 的 Info.plist 才是 UIKit 读取的权威来源，必须在这里显式写入，
    #    否则监控播放页返回横屏掩码时与 App 级掩码无交集，present 会直接崩溃。
    pl['UISupportedInterfaceOrientations'] = [
        'UIInterfaceOrientationPortrait',
        'UIInterfaceOrientationLandscapeLeft',
        'UIInterfaceOrientationLandscapeRight',
    ]
    pl['UIDeviceFamily'] = [1]
    print('UISupportedInterfaceOrientations=' + ','.join(pl['UISupportedInterfaceOrientations']))
    print('UIDeviceFamily=' + str(pl['UIDeviceFamily']) + ' (iPhone only, no iPad)')

    # 8. 极光推送配置（AppKey 与 Android 共用同一极光应用）
    #    未配置时显式删除旧键，避免复用缓存工程时把上个渠道的 AppKey 带进包里。
    if args.jpush_app_key:
        pl['JPUSH_APP_KEY'] = args.jpush_app_key
        pl['JPUSH_CHANNEL'] = args.jpush_channel or 'developer-default'
        pl['JPUSH_APS_PRODUCTION'] = args.jpush_aps_production == 'true'
        print(f"JPUSH_APP_KEY={args.jpush_app_key[:8]}…（长度 {len(args.jpush_app_key)}）")
        print(f"JPUSH_CHANNEL={pl['JPUSH_CHANNEL']} JPUSH_APS_PRODUCTION={pl['JPUSH_APS_PRODUCTION']}")
    else:
        for key in ('JPUSH_APP_KEY', 'JPUSH_CHANNEL', 'JPUSH_APS_PRODUCTION'):
            if pl.pop(key, None) is not None:
                print(f'已移除 {key}（渠道未配置推送）')

    with open(args.plist, 'wb') as f:
        plistlib.dump(pl, f)
    print('✅ Info.plist 配置全部完成')


if __name__ == '__main__':
    main()

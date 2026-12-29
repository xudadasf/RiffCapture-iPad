# RiffCapture for iPad

RiffCapture 可以录演奏视频，也可以关闭摄像头只录音频。两种模式都会保留独立的原始演奏音轨。它支持 Guitar Pro 滚动跟谱、伴奏、节拍器、录后剪辑和 MP4 导出。工程面向横屏 iPad，最低支持 iPadOS 17，在 iPad mini 上测试。

## 录制与剪辑

- 在录制、回放、录制列表或剪辑页点「报告错误」，即可记录当时的页面、版本、音频路由和近期诊断事件。可补充复现步骤，点「保存报告」后可复制或分享。报告也可在「文件 → 我的 iPad → RiffCapture → 错误报告」中找到。

- 「音源 → 摄像头 → 关闭」只采集音频，成品为 M4A。选择前置或后置摄像头时导出 MP4。
- 点停止后可以先回放。关闭回放会回到选择窗口，点「保存」才加入资料库，点「放弃」还要再次确认。若退出 App，下次打开仍可处理已经收尾的待确认录制。
- 在「节拍器」设置录制节拍和预备拍。伴奏和节拍监听可调至 200%。在剪辑页选中演奏、伴奏或节拍轨，可以试听并单独调节整轨音量。

- 在「音源」选择 USB 声卡或内置麦克风。USB 模式会等待实际输入路由和首批音频帧，电平表分别显示左右声道。使用 UCA222 时，软件返听可搭配声卡的 MONITOR OFF。使用声卡自身的直听时，在 App 里选「硬件直听」。
- 录制页会在本机保留最近一次成功加载的 Guitar Pro 谱，重启后自动加载。在「素材」点「移除谱面」可清除这份副本。
- 导入 Guitar Pro 谱后，节拍器跟随演奏顺序、反复、变速与变拍。「预备拍」开启时总是先数完整一小节。例如 4/4 谱以一拍弱起，先数四拍，再按谱进入弱起。未选谱时可手设拍号，点「节拍器」里的 BPM 数字可输入 30–300，点「确定」保存，也可用加减按钮微调。
- 在时间线上可以分离音画、分割、拖动、修剪和对齐片段。录制时使用的谱会随素材保存。编辑时点选滚动谱面，拖动四角可等比缩放，拖动中间可移动。显示小节数、白底和音符文字的透明度可单独调整。导出编辑版会保留原片。

## 构建与验证

仓库附带 XcodeGen 工程描述。GitHub Actions 使用 macOS 15 和 Xcode 16.4，在 iPad mini 模拟器上运行 Swift 测试、时间线界面测试和导出检查。要在 Mac 上打开工程，可运行下面三条命令。

```sh
brew install xcodegen
xcodegen generate
open RiffCapture.xcodeproj
```

Windows、macOS 和 Linux 均可运行下列两项检查。第一项覆盖安装包校验和诊断解析，第二项使用随 App 分发的音色库实际渲染节拍，检查弱起、反复、变速与变拍。

```sh
python -B -m unittest discover -s scripts -p 'test_*.py'
node scripts/test-score-click.cjs
```

在已登记这台 iPad 的 Windows 电脑上，运行 `python -B scripts/read-audio-diagnostics.py --transport Network --latest-report` 可通过 Wi-Fi 读取最近一次保存的错误报告。

成功的主分支构建提供未签名的 arm64 IPA 和 `build-info.json`，其中记录源码提交、版本和 SHA-256。安装到真机需要在本地使用自己的 Apple 开发签名。 [构建与测试记录](https://github.com/xudadasf/RiffCapture-iPad/actions/workflows/ios.yml)

## 工程入口

| 目录 | 内容 |
| --- | --- |
| `RiffCapture/Capture/` | 音视频采集、软件返听、录制时钟和文件写入 |
| `RiffCapture/UI/` | 录制、诊断、时间线和谱面设置界面 |
| `RiffCapture/Resources/ScoreWeb/` | 离线谱面渲染、节拍生成、字体与音色库 |
| `RiffCaptureTests/` 和 `RiffCaptureUITests/` | 回归测试、短测试谱与合成媒体夹具 |

alphaTab、Bravura 和 Sonivox 的出处和分发许可见[第三方组件说明](RiffCapture/Resources/ScoreWeb/NOTICE.txt)。

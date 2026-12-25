<p align="center">
  <img src="assets/icon.png" width="128" height="128" alt="LogoTube Icon" />
</p>

<h1 align="center">LogoTube — 老灯管 Logo</h1>

<p align="center">
  把新款 MacBook Pro（PROLED XDR）背面发光 Apple Logo 变成一根快坏掉的老式日光灯管。<br/>
  Turn the glowing Apple logo on PROLED XDR MacBook Pro into a dying vintage fluorescent tube — complete with real-time 50Hz ballast audio &amp; physical lid-slap detection.
</p>

<p align="center">
  <img src="assets/demo.gif" width="440" alt="LogoTube Real Demo — Physical Lid Slap" />
  <br/>
  <sub>实拍演示：灯管熄火 → 用手拍一下屏幕边框瞬间拍亮 → 手刚拿开又灭了 😂（实机带同步 50Hz 镇流器嗡鸣与启辉器打火音效）</sub>
</p>

---

## 特性 / Features

- **硬件级 <20 ms 瞬态 PWM 驱动**：绕过系统切换开关时的 ~1 秒慢淡入限制，实现从 0 nit 死黑、极暗起辉微闪到 **500–1000 nit 高压击穿爆闪**的多层级真实亮度跳变，全程 **无需 `sudo` 密码**。
- **实时物理建模灯管音效（CoreAudio / ~5 ms 延迟）**：
  - 50 Hz 市电电感镇流器 100 Hz 交流底噪嗡鸣（随 Logo 实时亮度与电压波动同步变化）
  - 铝壳双金属片启辉器清脆“哒/咔哒”金属弹跳声
  - 镇流器高压击穿“啪滋！”电弧爆音与断电余音
  - 自动监听系统默认输出设备切换（中途换耳机 / 扬声器无缝跟随）
- **真实物理「拍屏修灯」触发**：直接读取屏幕盖子内置的 **100 Hz Apple Silicon SPU 三轴加速度计**（无需 root / 无需权限弹窗），轻拍一下屏幕边框即可根据真实拍击力度发出空心铁皮灯罩闷响、触发电弧打火（70% 概率“拍亮稳两秒”，30% 概率“直接拍熄火” 😂）。
- **4 种预设故障模式**：
  1. `经典老灯管` — 启辉打火 → 爆闪击穿 → 滋滋抽搐 → 虚假稳定 + 偶发抖动 → 电压发虚熄火
  2. `恐怖走廊` — 更长死黑压迫感 + 突发极端惨白高压爆闪
  3. `快坏前兆` — 大部分时间常亮，偶发神经质轻抖 / 发虚骤暗 / 突然黑掉重打火
  4. `疯狂短路` — 持续高频滋滋打火抽风
- **实时灯管可视化 + 菜单栏常驻**：窗口顶部带同步闪烁灯管预览、实时 `nits` 读数、屏幕震动条与开合倾角显示。
- **自动安全恢复原厂**：停止运行、退出应用、收到 `SIGINT`/`SIGTERM` 或电脑休眠时，自动静音并完整恢复 Apple Logo 原厂亮度映射曲线与默认状态。

---

## 技术原理 / How It Works

1. **背面 Logo 亮度控制（`CoreBrightness` + `DisplayServices`）**
   - 直接切换 `LEBacklightMode`（`0` ↔ `2`）会触发固件固定的 ~1 s 慢速淡入，无法做出清脆的电弧闪烁。
   - LogoTube 保持 `LEBacklightMode = 2`，通过 `BrightnessSystemClient` 动态覆写 `LEPWMBrightnessNitsMapping` 与 `LEPWMFactorFadeDuration`，并无感回写当前屏幕亮度触发 `corebrightnessd` 立即重算，实测 **<20 ms** 完成硬件 PWM（`bklb-backlight@0`）跳变。
2. **实时声学物理合成（`fluorescent_audio.c`）**
   - 纯 C 编写的 48 kHz `AudioQueue` 实时合成器（无外部依赖、无 GC 停顿），通过无锁原子变量与环形事件队列和灯光循环毫秒级同步，并监听 `kAudioHardwarePropertyDefaultOutputDevice` 支持输出设备热切换。
3. **真实拍屏检测（`IOKit` / `AppleSPUHIDDevice`）**
   - 通过 `AppleSPUHIDDriver` 唤醒屏幕内置三轴加速度计（UsagePage `0xFF00`, Usage `0x0003`, `ReportInterval = 10000 µs`），对三轴加速度做高通冲击滤波以区分正常打字与真实拍打，并顺带实时解算屏幕倾角。

---

## 环境要求 / Requirements

- 配备 **PROLED XDR 发光 Apple Logo** 的新款 MacBook Pro
- macOS + Xcode Command Line Tools（`clang`）

---

## 下载或编译运行 / Download or Build

### 直接下载（推荐）
前往 [Releases](https://github.com/Batterykk/LogoTube/releases) 下载最新的 `LogoTube-v1.0.0-arm64.zip`，解压后把 `LogoTube.app` 拖入「应用程序」文件夹即可使用。

> 首次打开若提示未公证开发者，可在终端执行 `xattr -cr /Applications/LogoTube.app` 或在「系统设置 → 隐私与安全性」中点击「仍要打开」。

### 从源码编译

```bash
git clone https://github.com/Batterykk/LogoTube.git
cd LogoTube
chmod +x build.sh
./build.sh
open dist/LogoTube.app
```

纯原生 Objective-C + C，零第三方依赖，编译产物 `dist/LogoTube.app` 可直接拖入 `/Applications` 使用。

---

## 免责声明 / Disclaimer

本项目调用了 macOS 私有接口（`CoreBrightness`、`DisplayServices` 及 `AppleSPUHIDDevice`）实现硬件灯光与传感器交互，仅用于学习与趣味体验，不保证兼容未来所有 macOS 版本。应用内提供一键「恢复原厂常亮」按钮；如遇异常终止，重新打开点击恢复原厂或重启系统即可恢复默认状态。

---

## License

[MIT](LICENSE)

# zlpRTL

## Legal Notice

**Read this section before using, building, or redistributing this project. This notice is written in English, and the English text prevails over any translation.**

### License

Copyright (C) 2026 the zlpRTL authors.

zlpRTL is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 2 of the License, or (at your option) any later version. The full license text is in [LICENSE](LICENSE).

SPDX-License-Identifier: `GPL-2.0-or-later`

Third-party components keep their own licenses, listed under [Third-party components](#third-party-components).

### No warranty and no liability

This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. To the maximum extent permitted by applicable law, the authors and contributors accept no liability for any claim, damage, loss, penalty, or legal consequence arising from the use, misuse, or inability to use this software, or from the use of any data it receives or displays. See sections 11 and 12 of the [LICENSE](LICENSE).

### Lawful use only

This project must be used only within the legal framework of the country or region where it is used.

- The rules on receiving, decoding, recording, displaying, and sharing radio signals differ between countries and regions. This applies to everything this app can receive: aeronautical voice communications, ADS-B, amateur radio, and APRS. In some places these activities are restricted, require a licence, or are prohibited.
- In many countries, including Japan, listening to radio communications may be permitted while disclosing their existence or content to others, or making use of them, is not. Recording, transcribing, publishing, or streaming what you receive may be unlawful even where listening is lawful.
- Before using this software, you must find out which laws and regulations apply to you and comply with them. This includes radio and telecommunications law, aviation law, privacy and data protection law, and import or export rules for radio equipment.
- You alone are responsible for how you use this software. If such use is not lawful where you are, do not use it.
- The authors and contributors do not encourage or support any unlawful use and accept no responsibility for it.

### Not for navigation or safety

The displayed data and the received audio may be incomplete, delayed, or wrong. They must not be used for air navigation, air traffic control, collision avoidance, or any other safety-related purpose.

### No affiliation

This project is an independent hobby and educational project. It is not affiliated with or endorsed by any aviation authority, air navigation service provider, airline, or hardware manufacturer.

---

[English](#english) | [日本語](#日本語) | [中文](#中文)

---

## English

zlpRTL is a macOS app that receives radio signals with an RTL-SDR dongle plugged into a Mac over USB. It plays FM broadcast, amateur radio, and airband audio, decodes APRS packets, and shows nearby aircraft from 1090 MHz ADS-B on a live map. It needs no Homebrew packages and no separate driver.

The band ranges, tuning steps, and FM de-emphasis follow Japanese specifications.

### Features

- Drives the RTL-SDR directly (bundled libusb and librtlsdr, with RTL-SDR Blog V4 support)
- Live spectrum display; click the spectrum to tune
- Five receive modes:

  | Mode | Range | Demodulation | Step |
  | --- | --- | --- | --- |
  | FM broadcast | 76–95 MHz | Wideband FM | 100 kHz |
  | V/UHF amateur | 144–146 / 430–440 MHz | Narrowband FM | 20 kHz |
  | Airband | 118–137 MHz | AM | 25 kHz |
  | APRS | 144.66 MHz (Japan), 145.825 MHz (ISS) | Narrowband FM, 1200 bps AFSK | fixed |
  | ADS-B | 1090 MHz | Pulse position | fixed |

- Automatic or manual tuner gain, and squelch for the voice modes
- Airband frequency list for Tokyo Haneda (RJTT); click a channel to tune
- APRS: AX.25 decoding with plain, compressed, and Mic-E position reports (position, speed, course, altitude, comment)
- ADS-B: callsign, position, altitude, speed, and heading, with aircraft and their trails on Apple Maps
- Registration, aircraft type, operator, and route lookup from adsbdb for the aircraft you select
- Offset tuning in the narrowband modes to keep the DC spike away from the tuned frequency

### Requirements

- A Mac running macOS 27.3 or later
- Xcode 27 or later to build
- An RTL-SDR Blog V4. Other RTL2832U receivers may work with the bundled driver but have not been tested.
- An antenna suited to the band you want to receive

### Build

1. Open `zlpRTL.xcodeproj` in Xcode.
2. In *Signing & Capabilities*, select your own development team.
3. Build and run the `zlpRTL` scheme.

libusb and librtlsdr are compiled from the sources in `zlpRTL/Vendor/`, so nothing else has to be installed.

### Usage

1. Plug in the RTL-SDR and click "连接" (Connect). The UI is currently in Chinese only.
2. Choose a receive mode in the sidebar.
3. Tune by clicking the spectrum, using the step buttons, or picking a channel from the list.
4. Adjust the gain and squelch as needed.
5. For ADS-B, the antenna needs a clear view of the sky; a window sill or outdoors works best.

### Network access

Reception and decoding work fully offline. The app connects to the network only in ADS-B mode:

- Apple Maps loads map tiles.
- When you select an aircraft, its ICAO address and callsign are sent to `api.adsbdb.com` to look up registration and route details.

### Project layout

| Path | Contents |
| --- | --- |
| `zlpRTL/ContentView.swift`, `SpectrumView.swift` | Main window, spectrum display, controls |
| `zlpRTL/SDR/` | librtlsdr wrapper, receiver state, DSP (FFT, FM / AM demodulation, squelch), audio output, band presets |
| `zlpRTL/APRS/` | AFSK demodulator, HDLC framing, AX.25 and APRS packet parsing |
| `zlpRTL/ADSB/` | ADS-B demodulator (C), message parsing, aircraft table, adsbdb lookup |
| `zlpRTL/ADSBView.swift`, `APRSPacketList.swift` | Map and list views |
| `zlpRTL/Vendor/` | libusb and rtl-sdr-blog sources |
| `Design/` | App icon source |

### Limitations

- This is a personal hobby project. Several modes have been tested only briefly with real signals.
- 9600 bps APRS is not supported.
- ADS-B decodes DF17 / DF18 airborne messages only; surface position messages are not decoded.
- FM broadcast is mono.
- The Haneda frequency list comes from an unofficial source and may be out of date.

### Third-party components

| Component | License / terms |
| --- | --- |
| [libusb](https://github.com/libusb/libusb) 1.0.29 | LGPL-2.1-or-later, see `zlpRTL/Vendor/libusb/LICENSE-libusb.txt` |
| [rtl-sdr-blog](https://github.com/rtlsdrblog/rtl-sdr-blog) (librtlsdr fork) | GPL-2.0-or-later, see `zlpRTL/Vendor/rtlsdr/LICENSE-rtlsdr.txt` |
| Aircraft and route data: [adsbdb](https://www.adsbdb.com/) | Queried at run time; see the upstream site for terms |
| Maps: Apple MapKit | Subject to Apple's terms |

The app compiles librtlsdr into its binary, which is why the project as a whole is released under the GPL.

---

## 日本語

> ライセンス、免責、適法な利用に関する事項は、冒頭の [Legal Notice](#legal-notice)（英語）をご確認ください。英語の記載が正文です。

zlpRTL は、USB で Mac に接続した RTL-SDR ドングルで無線信号を受信する macOS アプリです。FM 放送、アマチュア無線、航空無線の音声を再生し、APRS パケットをデコードし、1090 MHz の ADS-B から周囲の航空機を地図上にリアルタイム表示します。Homebrew のパッケージも別途のドライバーも不要です。

周波数範囲、ステップ、FM のディエンファシスは日本の仕様に合わせています。

日本では、無線通信を傍受すること自体は認められていても、その存在や内容を他人に漏らしたり、窃用したりすることは電波法第 59 条で禁止されています。受信した内容の録音、文字起こし、公開、配信にはご注意ください。

### 機能

- RTL-SDR を直接制御（libusb と librtlsdr を同梱、RTL-SDR Blog V4 に対応）
- スペクトラムをリアルタイム表示し、クリックで選局
- 5 つの受信モード：

  | モード | 範囲 | 復調 | ステップ |
  | --- | --- | --- | --- |
  | FM 放送 | 76–95 MHz | ワイド FM | 100 kHz |
  | V/UHF アマチュア | 144–146 / 430–440 MHz | ナロー FM | 20 kHz |
  | 航空無線 | 118–137 MHz | AM | 25 kHz |
  | APRS | 144.66 MHz（日本）、145.825 MHz（ISS） | ナロー FM、1200 bps AFSK | 固定 |
  | ADS-B | 1090 MHz | パルス位置 | 固定 |

- チューナーゲインの自動／手動設定と、音声モード用のスケルチ
- 東京国際空港（羽田、RJTT）の航空無線周波数リスト。クリックで選局
- APRS：AX.25 のデコードと、通常・圧縮・Mic-E 形式の位置情報（位置、速度、針路、高度、コメント）
- ADS-B：コールサイン、位置、高度、速度、針路。航空機と航跡を Apple マップに表示
- 選択した航空機の登録記号、機種、運航者、路線を adsbdb から取得
- ナローバンドのモードではオフセットチューニングを行い、DC スパイクを受信周波数から離します

### 必要なもの

- macOS 27.3 以降の Mac
- ビルド用の Xcode 27 以降
- RTL-SDR Blog V4。他の RTL2832U 受信機も同梱ドライバーで動作する可能性がありますが、未確認です。
- 受信したいバンドに合ったアンテナ

### ビルド

1. Xcode で `zlpRTL.xcodeproj` を開きます。
2. *Signing & Capabilities* で自分の開発チームを選択します。
3. `zlpRTL` スキームをビルドして実行します。

libusb と librtlsdr は `zlpRTL/Vendor/` のソースからビルドされるため、他に何もインストールする必要はありません。

### 使い方

1. RTL-SDR を接続し、「连接」（接続）をクリックします。UI は現在中国語のみです。
2. サイドバーで受信モードを選びます。
3. スペクトラムのクリック、ステップボタン、またはリストのチャンネル選択で選局します。
4. 必要に応じてゲインとスケルチを調整します。
5. ADS-B では、アンテナを空が見える場所に置いてください。窓際や屋外が最適です。

### ネットワーク接続

受信とデコードは完全にオフラインで動作します。ネットワークに接続するのは ADS-B モードのときだけです。

- Apple マップが地図タイルを読み込みます。
- 航空機を選択すると、その ICAO アドレスとコールサインを `api.adsbdb.com` に送信し、登録情報と路線を取得します。

### プロジェクト構成

| パス | 内容 |
| --- | --- |
| `zlpRTL/ContentView.swift`、`SpectrumView.swift` | メインウィンドウ、スペクトラム表示、操作部 |
| `zlpRTL/SDR/` | librtlsdr のラッパー、受信機の状態、DSP（FFT、FM / AM 復調、スケルチ）、音声出力、バンドのプリセット |
| `zlpRTL/APRS/` | AFSK 復調、HDLC フレーム処理、AX.25 と APRS パケットの解析 |
| `zlpRTL/ADSB/` | ADS-B 復調（C）、メッセージ解析、航空機テーブル、adsbdb の検索 |
| `zlpRTL/ADSBView.swift`、`APRSPacketList.swift` | 地図とリストの画面 |
| `zlpRTL/Vendor/` | libusb と rtl-sdr-blog のソース |
| `Design/` | アプリアイコンの元データ |

### 制限事項

- 個人の趣味のプロジェクトです。実際の信号では簡単にしか確認していないモードがあります。
- 9600 bps の APRS には対応していません。
- ADS-B は DF17 / DF18 の空中のメッセージのみをデコードし、地上位置のメッセージはデコードしません。
- FM 放送はモノラルです。
- 羽田の周波数リストは非公式の情報源によるもので、古い可能性があります。

サードパーティコンポーネントとそのライセンスは [Third-party components](#third-party-components) を参照してください。

---

## 中文

> 许可证、免责和合法使用方面的内容，请阅读开头的 [Legal Notice](#legal-notice)（英文）。以英文原文为准。

zlpRTL 是一个 macOS 应用：把 RTL-SDR 接收器通过 USB 插到 Mac 上，接收无线电信号。它可以收听 FM 广播、业余无线电和航空无线的语音，解码 APRS 报文，并根据 1090 MHz 的 ADS-B 信号在地图上实时显示周围的飞机。不需要安装 Homebrew 软件包，也不需要另装驱动。

频段范围、步进和 FM 去加重都按日本的规格设置。

在包括日本在内的许多国家，收听无线电通信本身可能是允许的，但把通信的存在或内容泄露给他人，或加以利用，是被禁止的。对收到的内容进行录音、转写、公开或直播时请务必注意。

### 功能

- 直接驱动 RTL-SDR（内置 libusb 与 librtlsdr，支持 RTL-SDR Blog V4）
- 实时频谱显示，点击频谱即可调谐
- 五种接收模式：

  | 模式 | 范围 | 解调 | 步进 |
  | --- | --- | --- | --- |
  | FM 广播 | 76–95 MHz | 宽带 FM | 100 kHz |
  | V/U 业余 | 144–146 / 430–440 MHz | 窄带 FM | 20 kHz |
  | 航空无线 | 118–137 MHz | AM | 25 kHz |
  | APRS | 144.66 MHz（日本）、145.825 MHz（国际空间站） | 窄带 FM，1200 bps AFSK | 固定 |
  | ADS-B | 1090 MHz | 脉冲位置 | 固定 |

- 自动或手动增益调节，语音模式带静噪
- 东京羽田机场（RJTT）的航空频率列表，点击即可调谐
- APRS：AX.25 解码，支持普通、压缩和 Mic-E 格式的位置报文（位置、速度、航向、高度、注释）
- ADS-B：航班号、位置、高度、速度、航向，在 Apple 地图上显示飞机和航迹
- 选中飞机后，从 adsbdb 查询注册号、机型、运营人和航线
- 窄带模式使用偏移调谐，让直流尖峰避开收听频率

### 硬件和系统要求

- 运行 macOS 27.3 及以上版本的 Mac
- 构建需要 Xcode 27 及以上版本
- RTL-SDR Blog V4。其他 RTL2832U 接收器用内置驱动也可能可以工作，但没有测试过。
- 与所收频段相配的天线

### 构建

1. 用 Xcode 打开 `zlpRTL.xcodeproj`。
2. 在 *Signing & Capabilities* 里选择你自己的开发团队。
3. 构建并运行 `zlpRTL` scheme。

libusb 和 librtlsdr 由 `zlpRTL/Vendor/` 里的源码直接编译，不需要另外安装任何东西。

### 使用

1. 插上 RTL-SDR，点击"连接"。
2. 在侧边栏选择接收模式。
3. 点击频谱、使用步进按钮或从列表里选频道来调谐。
4. 按需要调节增益和静噪。
5. 接收 ADS-B 时，天线要能看到天空，放在窗边或室外效果最好。

### 联网情况

信号接收与解码完全离线。只有 ADS-B 模式会联网：

- Apple 地图加载地图瓦片。
- 选中飞机时，会把它的 ICAO 地址和航班号发送到 `api.adsbdb.com`，查询登记资料和航线。

### 项目结构

| 路径 | 说明 |
| --- | --- |
| `zlpRTL/ContentView.swift`、`SpectrumView.swift` | 主窗口、频谱显示、控件 |
| `zlpRTL/SDR/` | librtlsdr 封装、接收器状态、信号处理（FFT、FM / AM 解调、静噪）、音频输出、频段预设 |
| `zlpRTL/APRS/` | AFSK 解调、HDLC 解帧、AX.25 与 APRS 报文解析 |
| `zlpRTL/ADSB/` | ADS-B 解调（C）、报文解析、飞机表、adsbdb 查询 |
| `zlpRTL/ADSBView.swift`、`APRSPacketList.swift` | 地图和列表界面 |
| `zlpRTL/Vendor/` | libusb、rtl-sdr-blog 源码 |
| `Design/` | App 图标的源文件 |

### 已知限制

- 这是个人的业余项目，有几种模式只用真实信号简单试过。
- 不支持 9600 bps 的 APRS。
- ADS-B 只解码 DF17 / DF18 的空中报文，不解码地面位置报文。
- FM 广播是单声道。
- 羽田的频率列表来自非官方来源，可能已经过时。

第三方组件及其许可证见 [Third-party components](#third-party-components)。

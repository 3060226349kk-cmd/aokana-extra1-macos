# 蒼の彼方のフォーリズム EXTRA1 · Mac ネイティブ移植

[简体中文](README.md) | **日本語** | [English](README.en.md)

『蒼の彼方のフォーリズム EXTRA1』（Windows x86・Unity 2017.4 版を Unity 2021.3.15f1 arm64 + Metal へアップグレード）を、Apple Silicon でネイティブ動作する macOS アプリにする移植です。Wine・CrossOver・Rosetta は使いません。

このリポジトリには**ゲームファイル・Unity バイナリ・コンパイル済みシェーダーは一切含まれていません**。正規版をご自身で購入のうえ、お手元のゲームフォルダを指定してビルドしてください（元フォルダは読み取り専用で変更しません）。

> 非公式の移植です。sprite・NekoNyan・HIKARI FIELD・Unity Technologies とは関係ありません。

## テスト環境 & 対象版

- Apple M1 Pro / macOS 27.2.1 / Xcode 27.2 / Unity 2021.3.15f1 (Apple Silicon)
- 対象：`AokanaEXTRA1_Data/data.unity3d`（SHA-256 `69b37391bd8ebc122bc1ce792c97227e327229a16f78009c31b1bbb9b1a14666`）、`Assembly-CSharp.dll`（`99ce0fc35724c4f99a631acd53970c96a3e6b51fad98adfd2a739d5654291f42`）

## ビルド概要

```sh
export GAME="/path/to/Aokana EXTRA1"
./stage_unity_runtime.sh
# 初回のみ AssetRipper 展開後に scripts/prepare_upgrade_project.py・Unity バッチビルド・scripts/stage_upgraded_data.py で build/upgraded_data を生成
./build_native.sh
./build_app.sh
```

- 生成先：`~/Applications/苍之彼方的四重奏 EXTRA1.app`（既存アプリは `~/.Trash` へ退避）
- セーブ・バックアップ・ログ：`~/Library/Application Support/AokanaEXTRA1/`（`AOKANA_EX1_HOME` で分離テスト可能）

## ライセンス

[GPL-2.0-or-later](LICENSE)（ゲーム本体・Unity ランタイムおよびサードパーティ部品は対象外）。

# ATC文字起こし（iOSネイティブ版）

LiveATC のストリームを再生しながら、端末内音声認識（Speech framework、
`en-US`、オンデバイス認識）でリアルタイムに文字起こしする SwiftUI アプリ。

Web版で詰まった「WebKit がクロスオリジン音声を無音化して WebAudio に
渡らない」問題を避けるため、AVPlayer の再生パイプラインから
`MTAudioProcessingTap`（PreEffects）で PCM を直接取り出して認識に回す。
モニターを OFF にしても認識側の音声は止まらない。

## 構成

```
atc-ios/
├── project.yml                  # XcodeGen 定義（.xcodeproj は生成物）
├── ATCApp/
│   ├── ATCApp.swift             # @main
│   ├── ContentView.swift        # UI（フィード選択・レベルメーター・ログ）
│   ├── Feed.swift               # LiveATC フィード一覧
│   └── Transcriber.swift        # AVPlayer + AudioTap + SFSpeechRecognizer
└── .github/workflows/
    └── build-ipa.yml            # 署名なし IPA ビルド
```

- 認識タスクは iOS の上限（約1分）対策で50秒ごとに自動再開する。
  無音タイムアウト等のエラーでも自動で再開する。
- 音声は 16 kHz / float32 / モノラルに変換して認識へ渡す。
- フィードはプリセット（羽田・成田）＋カスタム mount 入力
  （`https://d.liveatc.net/<mount>`）。
- バックグラウンド再生対応（`UIBackgroundModes: audio`）。

## ビルド方法 A: GitHub Actions で署名なし IPA（推奨）

1. このフォルダの中身を GitHub リポジトリに push する
   （`.github/workflows/build-ipa.yml` がリポジトリ直下に来るように）。
2. Actions タブ → 「Build unsigned IPA」→ Run workflow
   （`main` への push でも自動実行）。
3. 完了後、Artifacts から `ATCApp-unsigned-ipa`（`ATCApp-unsigned.ipa`）
   をダウンロードする。
4. AltStore / SideStore / Sideloadly 等で自分の Apple ID 署名を付けて
   実機にインストールする。

ワークフローは macOS ランナー上で XcodeGen を入れて `.xcodeproj` を生成し、
`CODE_SIGNING_ALLOWED=NO` でビルドして `Payload/` 形式に zip するだけ。
Apple Developer Program への登録は不要（インストール側の署名は
AltStore 等が無料 Apple ID で行う。無料署名は7日で失効するので
AltStore の自動リフレッシュ推奨）。

## ビルド方法 B: ローカル Mac

```sh
brew install xcodegen
cd atc-ios
xcodegen generate
open ATCApp.xcodeproj
```

Xcode で Signing & Capabilities の Team を自分の Apple ID に設定して
実機へ Run。シミュレータでは音声認識・ストリーム再生の確認は限定的。

## 注意

- 初回起動時に音声認識の許可ダイアログが出る。許可しないと文字起こし
  できない（設定 > プライバシーとセキュリティ > 音声認識 で変更可）。
- オンデバイス認識は `en-US` モデルが端末にある場合に有効。
  無い場合は Apple のサーバー認識にフォールバックする
  （`requiresOnDeviceRecognition` は対応時のみ設定している）。
- ATC 交信は専門用語・コールサインが多いので、認識精度は Whisper 系
  より落ちる。精度を上げたくなったら WhisperKit（SPM 依存＋モデル
  ダウンロード）への差し替えが次の一手。`Transcriber.handle(buffer:)`
  が 16 kHz float32 バッファの受け口なので、そこを差し替える形になる。
- LiveATC のフィード mount 名は変わることがある。無音のときは
  liveatc.net で mount 名を確認してカスタム入力に入れる。

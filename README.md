# ATC文字起こし（iOSネイティブ版）

LiveATC のストリームを再生しながら、WhisperKit（CoreML / Neural Engine、
small.en）で端末内文字起こしする SwiftUI アプリ。

Web版は iPhone の WASM で約10秒/件かかり交信に追いつかなかったため、
ネイティブ版は WhisperKit に移行した。モデルは初回起動時に
Hugging Face（argmaxinc/whisperkit-coreml の openai_whisper-small.en、
約500MB）からダウンロードされる。Wi-Fi での初回起動推奨。
各セグメントの推論秒数が [diag] ログに出るので実機速度を確認できる。

ストリームは AVPlayer では音もトラックも取れなかったため、URLSession で
MP3 を直接受信し AudioFileStream + AudioConverter で 16kHz モノラル
float32 PCM にデコードする。モニターを OFF にしても認識側は止まらない。
全部乗せ等のステレオフィードはモノラルにダウンミックスされるため、
左右同時交信は混ざる（v1 の既知の制限）。

## 構成

```
atc-ios/
├── project.yml                  # XcodeGen 定義（.xcodeproj は生成物）
├── ATCApp/
│   ├── ATCApp.swift             # @main
│   ├── ContentView.swift        # UI（フィード選択・レベルメーター・ログ）
│   ├── Feed.swift               # LiveATC フィード一覧
│   ├── StreamPlayer.swift       # URLSession + MP3デコード + モニター再生
│   └── Transcriber.swift        # VAD分割 + WhisperKit 認識
└── .github/workflows/
    └── build-ipa.yml            # 署名なし IPA ビルド
```

- 音声はエネルギーVADで交信ごとに分割（最大8秒、約0.35秒の無音で区切り）。
  認識キューは待ち最大2件で、溢れたら古い待ちを捨てて最新を優先する。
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

- 音声認識の許可ダイアログは出ない（Speech framework は使わない）。
  初回はモデルダウンロード（約500MB）があるので Wi-Fi 推奨。
- モデルは素の OpenAI small.en。Web版で使った ATC 特化（ATCO2）
  モデルは ONNX 版しか見つからず、CoreML 版は未確認。作るなら
  whisperkittools で変換して Hugging Face に置き、modelRepo を差し替える。
  代わりに ATC フレーズのプロンプトをデコーダに渡している。
- LiveATC のフィード mount 名は変わることがある。無音のときは
  liveatc.net で mount 名を確認してカスタム入力に入れる。

# K10Dongle（作業名）

UV-K10 Pro をドングル化する計画の、iPhone アプリ側の土台です。
本体（K10 Pro）が受信と復調（シンボル判定）までを行い、フレームのビット列を
BLE でこのアプリへ送ります。アプリは受け口、保存、表示を担い、復号と音声再生は
後続の段階で追加します。

## 方針：ビルドに「芯の定数」を入れない

このアプリのビルドには、復号の芯になる定数（コーデックの定数、変換テーブル、
コードブック、各種の実値）を一切入れません。

- アプリは「パラメータパックを読み込んで動く汎用の枠組み」だけにします
- 方式ごとの値は、外部のパックファイル（JSON）から読み込みます
- 同梱・添付のサンプルパックはダミー値のみで、実在の方式の値は入れていません

## 構成

```
K10Dongle.xcodeproj     Xcode プロジェクト
K10Dongle/
  K10DongleApp.swift    エントリポイント
  ContentView.swift     画面の組み立て、BLE 受信と保存の接続
  ReceiverView.swift    受信機の顔つきのメイン画面
  SessionListView.swift 保存済みセッションの一覧
  BLEManager.swift      CoreBluetooth のセントラル（接続・購読・書き込み）
  SessionRecorder.swift 生データの保存と、保存済みセッションの読み出し
  ParameterPack.swift   パラメータパックの形式と読み込み
  ReceiverState.swift   周波数・方式・Sメーターなど表示状態
sample-pack/
  dummy-mode-a.json     ダミー値だけのサンプルパック
```

## ビルド手順

1. Mac で `K10Dongle.xcodeproj` を Xcode で開く
2. ターゲット K10Dongle の Signing & Capabilities で、自分の Team を選ぶ
   （バンドル ID `jp.tatsuya0902.k10dongle` は仮の値です）
3. iPhone を接続して実行する
   - 動作下限は iOS 17 です
   - 初回起動時に Bluetooth の使用許可ダイアログが出ます

このプロジェクトは Linux 環境で作成したため、Xcode でのコンパイル確認は
まだ行っていません。プロジェクトファイルとソースの参照整合は点検済みです
（BUILD-RESULT.md 参照）。

## BLE 接続

純正ファームの Bluetooth 透過サービスへ接続します。

- 広告名: `UV-K10Pro-596`
- サービス UUID: `0000ff12-0000-1000-8000-00805f9b34fb`
- `fff1` = read / `fff2` = write / `fff3` = notify

スキャンはサービス UUID で絞り、広告名が一致した機器へ接続します。
fff3 の notify を購読して受信し、fff2 への書き込み関数も用意してあります。
接続状態（未接続／スキャン中／接続中／接続済み／購読中／Bluetooth使用不可）は
表示部の状態行に出ます。

## 画面と操作

画面はハンディ受信機の前面パネルとして1枚に組んであります。
上に表示部（状態行、大きな周波数、Sメーター）、下にキー部
（機能キーとテンキー）を置きます。

- 機能キー: スキャン／停止／切断、保存開始／保存停止、セッション
  （保存済み一覧）、パック読込
- テンキー: 数字を打つと周波数表示へ右から入ります（単位は 100 Hz、
  8桁まで）。ENT で確定、CLR の短押しで1文字消し、長押しで入力の
  取り消しです。確定した周波数はアプリ内に保持します。本体への
  周波数変更の送信はまだ行いません（着手順③で入れる予定で、
  送信の差し込み場所は `ReceiverState.applyFrequencyToDevice()` です）
- VFO／MEM キーで同調の出どころを切り替え、CH-／CH+ で
  メモリーチャンネル（1〜99）を動かします。数字キーを打つと
  VFO へ移ります

## 生データ保存形式（形式バージョン 1）

保存はセッション単位で、アプリの Documents 配下にフォルダを作ります。

```
Documents/Sessions/<yyyyMMdd-HHmmss>/
  meta.json     セッション情報
  stream.bin    輸送層の生バイト列そのまま（notify で届いた順に連結）
  chunks.jsonl  notify チャンクごとの記録（1行1チャンク）
  frames.jsonl  フレーム単位の記録（後段用に予約）
```

### meta.json

| キー | 内容 |
|---|---|
| formatVersion | 保存形式のバージョン（現在 1） |
| startedAt | 開始時刻（ISO 8601） |
| modeName | 開始時点で読み込まれていたパックの方式名（無ければ空） |
| frequencyHz | 開始時点の表示周波数（Hz） |

### chunks.jsonl

| キー | 内容 |
|---|---|
| tMs | セッション開始からの経過（ミリ秒） |
| len | チャンクのバイト数（stream.bin の対応範囲） |
| rssi | 受信直前に取得した接続 RSSI（dBm）。無ければ null |

### frames.jsonl（予約）

後段の復号・再解析で使う、フレーム単位の形式です。この段階では書き込み API
（`SessionRecorder.appendFrame`）だけを用意し、実際の切り分けは行いません。

| キー | 内容 |
|---|---|
| tMs | セッション開始からの経過（ミリ秒） |
| bits | 硬いビット列（"0"/"1" の並びの文字列） |
| soft | シンボルごとの信頼度（0〜255 の配列。換算方法は後段で決める） |
| rssi | そのフレーム付近の RSSI（dBm）。無ければ null |

## パラメータパック形式（パック形式バージョン 1）

方式パラメータを JSON で外から読み込むための形式です。
機能キーの「パック読込」からファイルを選びます。読み込むと方式名が
表示部の方式表示に出ます。読み込んだパックは Documents/Packs へ
控えを残し、次回起動時に最後のパックを復元します。

| キー | 型 | 内容 |
|---|---|---|
| packFormatVersion | 数値 | パック形式のバージョン（現在 1） |
| modeId | 文字列 | 方式の識別子 |
| displayName | 文字列 | 画面に出す方式名 |
| syncPattern | 数値の配列 | 同期語パターン（シンボル値の並び） |
| captureRateHz | 数値 | 取り込みレート（Hz） |
| channelWidthHz | 数値 | チャンネル幅（Hz） |
| symbolRateHz | 数値 | シンボルレート（Hz） |
| note | 文字列（任意） | 備考 |

サンプルは `sample-pack/dummy-mode-a.json` です。値はすべてダミーで、
実在の方式の値ではありません。

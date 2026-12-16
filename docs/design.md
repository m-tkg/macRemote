# macRemote 設計書

2台の Apple silicon Mac を Thunderbolt Bridge で直結し、Secondary の画面を Main にロスレス・低遅延で表示して操作するアプリ。

## 方針（確定）

- 役割は固定。Main = 手元で操作する Mac、Secondary = 共有される Mac。Apple silicon、macOS 14 以降。
- 仮想ディスプレイは `CGVirtualDisplay`（非公開 API）を使い、失敗したら実ディスプレイのキャプチャに切り替える。解像度は接続時に Main が伝える（当面 3024×1964 HiDPI）。
- 当面は Thunderbolt Bridge（`bridge0`）専用。インターフェースの選択とコーデックは差し替えられる作りにする。
- 暗号は CryptoKit のみ。初回ペアリングでは6桁の確認コード（SAS）を照合する。
- v1 の機能：画面表示、キーボード・マウス・スクロールの操作、テキストのクリップボード共有、再接続。
- スリープ防止は実装しない（別のアプリで行う）。自動更新なし。バージョンが一致しなければ接続を拒否する。
- ビルド：XcodeGen（`project.yml`）＋ Makefile。バンドル ID は `com.mtkg.macRemote`。
- 作る順番：① 通信の土台 → ② 実ディスプレイの転送 → ③ 仮想ディスプレイ → ④ 入力 → ⑤ フルスクリーンとクリップボード → ⑥ 再接続・配布・計測。

## ① 通信の土台（今回の範囲）

### リポジトリ構成

```
project.yml            XcodeGen 定義
Makefile               gen / build / test / probe
Config/Base.xcconfig   共通設定（コミットする）
Config/Local.xcconfig  DEVELOPMENT_TEAM など個人設定（.gitignore。無ければアドホック署名でビルドできること）
Sources/MacRemoteCore/ ネットワーク・暗号・プロトコル（AppKit 非依存）
Sources/MacRemote/     アプリ本体（①では起動して Core を使う最小の UI だけ。空に近くてよい）
Sources/mrprobe/       ①の手動検証用 CLI
Tests/MacRemoteCoreTests/
```

- Swift 6 ツールチェーン、言語モードは Swift 5、deployment target は macOS 14.0、arm64 のみ。
- 外部依存パッケージは使わない（Apple の SDK のみ）。
- `make test` は `xcodebuild test` を実行し、ネットワーク機器がなくても通ること（loopback や socketpair を使う）。

### 通信経路の抽象化

- `LinkInterface`：使うインターフェース名（既定値 `bridge0`）と、その IPv4 アドレスを返す。将来は LAN にも差し替えられるようにする。
- ソケットは BSD ソケットを直接使う。`IP_BOUND_IF` で指定インターフェースに固定する。TCP は `TCP_NODELAY`、`SO_NOSIGPIPE`、keepalive（5秒・2秒間隔・3回）を設定する。

### 発見（UDP）

- ポートは UDP 50510。
- 1秒ごとに、インターフェースのブロードキャストアドレスへ JSON のビーコンを送る：
  `{"svc":"macRemote","proto":1,"role":"main|secondary","name":"…","key":"<base64 32B 静的公開鍵>","ready":true}`
- 受信したインターフェースを `IP_RECVIF` で確認し、指定したインターフェース以外から届いたパケットと、そのサブネット外からのパケットは捨てる。
- 受信側の検証：`svc` が一致すること、`key` が32バイトであること、`name` が1〜64文字で制御文字を含まないこと、自分の鍵ではないこと、送信元アドレスが自分ではないこと。1KB を超えるパケットは捨てる。
- 4秒間ビーコンが届かなければ、相手は消えたとみなす。
- `proto` が自分と違う相手も一覧には出すが、「バージョン不一致」として扱い、接続はしない。

### 接続とハンドシェイク（TCP 50511）

- Secondary が待ち受け、Main から接続する。
- 平文の Hello を互いに1回送る：`"MRM1"`（4バイト）＋ proto（u16 BE）＋ 静的公開鍵（32バイト）＋ 一時公開鍵（32バイト）＋ 乱数（32バイト）。
  - proto が一致しなければ、Bye を送らずに閉じ、UI に「バージョン不一致」を出す。
- 鍵導出：
  - `transcript = SHA256("macRemote v1" ‖ Main の Hello ‖ Secondary の Hello)`
  - `ikm = DH(一時, 相手の一時) ‖ DH(静的, 相手の静的)`
  - `HKDF-SHA256(ikm, salt = transcript)` で、`info = "m2s"` と `"s2m"` の2本の32バイト鍵を作る（方向ごとに別の鍵）。
  - 一時鍵を混ぜることで前方秘匿性を確保し、静的鍵を混ぜることで相手がペア済みの鍵の持ち主であることを確認できる。
- 鍵確認：互いに最初のレコードとして `Confirm` を暗号化して送る。復号できなければ切断する。
- 確認コード（SAS）：`SHA256("macRemote SAS" ‖ transcript)` の先頭4バイトを u32 BE として 1,000,000 で割った余りを、6桁にゼロ埋めした文字列。

### ペアリング

- `Confirm` の直後に、互いに相手をペア済みとして保持しているかを `PeerState` で伝え合う。どちらか一方でも未ペアなら、次の手順に入る。
- 相手の静的公開鍵が未登録の場合：両方の画面（①では mrprobe の端末）に SAS を表示し、**両方で承認**されたら（`Approve` レコードを互いに受け取ったら）、相手の公開鍵と役割を Keychain に保存する。どちらかが拒否したら `Reject` を送って閉じる。
- 登録済みの相手は、自動で接続する。未登録の鍵からの接続は、承認されるまで映像や入力のチャネルを開かない。
- Keychain（generic password、`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`、同期なし）：
  - service `com.mtkg.macRemote.identity`：自分の静的秘密鍵
  - service `com.mtkg.macRemote.peer`：ペア済みの相手（公開鍵、役割、名前）
  - テストでは別の service 名を注入できるようにする。

### レコード層

- 形式：`u32 BE 長さ` ＋ AES-GCM の暗号文 ‖ 16バイトのタグ。
- ナンスは 4バイトの0 ‖ u64 BE の送信カウンタ（方向ごとに0から数える）。接続ごとに鍵が変わるので、ナンスが重複することはない。
- 平文は `channel(u8) ‖ payload`。1レコードの上限は 4 MiB。超えるものは上位の層で分割する。
- チャネル：0 = control、1 = video、2 = input、3 = clipboard（①で使うのは control だけ）。
- control のメッセージ（1バイトの型 ＋ 本文）：`Confirm`、`Approve`、`Reject`、`Ping(u64)`、`Pong(u64)`、`Bye(理由 UTF-8)`。
- 不正なデータ（長さの超過、復号の失敗、未知のチャネル、カウンタの不一致）を受け取ったら、即座に切断する。
- 送信は直列化する（複数のスレッドから呼べること）。受信は専用のスレッド1本で行う。

### mrprobe（手動検証用 CLI）

- `mrprobe [--interface NAME] secondary` / `mrprobe [--interface NAME] main [--peer NAME]`（`--interface` を省略すると `bridge0`。同じケーブルでも USB 接続（`en5` など）になることがあるため、使うインターフェースを指定できるようにしている）
- 発見 → 接続 → （未ペアなら SAS を表示し、y/n で承認）→ Ping を100回送って RTT の中央値と p95 を表示 → `--throughput 1024` で 1 GiB を video チャネルで送り、Gbps を表示。
- `mrprobe forget`：ペアリングを削除する。

### テスト（`make test`）

- Hello のエンコードとデコード、バージョン不一致の検出。
- socketpair 上でのハンドシェイク：両方の側で同じ SAS と鍵になること。一方の静的鍵をすり替えると、`Confirm` の段階で失敗すること。
- レコード層：往復できること、改ざん・順序の入れ替え・リプレイ・上限超過を拒否すること。
- ビーコンの検証（不正な name や key、svc の違い）。
- Keychain の保存・読み込み・削除（テスト用の service 名を使う）。

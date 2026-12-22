# macRemote

## English

macRemote shares and controls the display of two Macs connected over Thunderbolt Bridge, USB, or a local network. One Mac runs as **Main** and displays the screen of the other Mac, which runs as **Secondary**. Audio from the Secondary Mac can also be played on the Main Mac at the Main Mac's volume; the Secondary Mac stays silent meanwhile.

### Install and update

Download `MacRemote.zip` from [GitHub Releases](https://github.com/m-tkg/macRemote/releases/latest), unzip it, and move `MacRemote.app` to Applications. In the app menu or menu bar menu, choose **Check for Updates…** to check manually. macRemote also checks at launch, every six hours, and after waking from sleep. When an update is available, choose **Update** to download and install it; the app restarts, and an active connection is interrupted.

To publish a release, push a version tag. For example:

```sh
git tag v0.1.0 && git push origin v0.1.0
```

### Requirements

- Two Apple silicon Macs running macOS 26 or later
- A Thunderbolt Bridge, USB network connection, or reachable local network
- Accessibility (or PostEvent) permission for input control and Screen Recording permission for display capture, plus System Audio Recording permission on the Secondary Mac to forward audio

### Build

To build from source, install Xcode and XcodeGen. Swift is included with Xcode.

```sh
make build
make test
make release
```

`make` by itself only regenerates the Xcode project. `make build` and `make test` work without a Developer ID certificate and use ad hoc signing. `make release` requires a **Developer ID Application** certificate. If more than one matching certificate is installed, select one with `MR_RELEASE_SIGN_IDENTITY`.

Optional local settings belong in the ignored `Config/Local.xcconfig` file. `MR_SECONDARY_HOST` is used by the optional `make deploy` target.

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
MR_RELEASE_SIGN_IDENTITY = YOUR_DEVELOPER_ID_APPLICATION_CERTIFICATE
MR_SECONDARY_HOST = secondary.local
```

The optional `make install`, `make deploy`, and `make zip` targets also build a Release app and therefore require a Developer ID Application certificate.

### Use

1. Install and launch the latest macRemote release on both Macs.
2. On the Mac you want to work from, choose the other Mac in the list (or use **Explore** on both Macs to find it). Every Mac can connect out and accept connections at the same time, so there is no role to set: the Mac that connects becomes **Main** for that session, and the Mac it connects to becomes **Secondary**.
3. Confirm the pairing code shown on both Macs.

A Mac that is already in a session, as Main or as Secondary, shows as in use. A device that is already paired with it can still connect: choose **Disconnect and Connect…** and confirm, and that session ends so the new one can start. Devices that are not paired yet are refused until the Mac is free. Updating from the app ends a session first, then restarts. The video settings apply when the Mac connects out; a Mac that is connected to follows the settings of the Mac that connected. A session always starts on one of the connected Mac's existing screens, so connecting adds no display; choose **Virtual Display** from the display menu to add one for the session.

Shortcuts that the Main Mac handles itself, such as Control-Space for Spotlight or input sources, never reach the remote screen when typed. Register them under **Shortcuts to Send** in Settings, either with the modifier buttons and key menu or by pressing the keys; each one then appears as a button next to the display menu in the title bar of the session window, and clicking it sends the combination to the other Mac. In full screen the title bar appears when the pointer reaches the top edge; turn on **Always show the title bar buttons in full screen** to keep it visible.

### iPhone and iPad

An iPhone and iPad app can act as **Main** over Wi-Fi. On the Mac to control, turn on **Allow iPhone and iPad to connect over Wi-Fi**; the Mac then also listens on its LAN connection and advertises itself over Bonjour (`_macremote._tcp`). Open the app on the same network, choose the Mac, and confirm the pairing code on both devices.

Touch works like a trackpad: drag one finger to move the pointer, tap to click, tap and then drag to drag, tap with two fingers to right-click, drag two fingers to scroll, and pinch to zoom the local view. The keyboard button shows a text field and keys such as ⌘, ⌥, ⌃, esc and the arrows; text, including Japanese input, is typed on the Mac as entered. An iPad trackpad, mouse or hardware keyboard controls the Mac directly. On iPad, after you choose the screen that fits the device, the Mac's virtual display follows the window as you resize it, and the menu bar offers the session commands with Control-Command shortcuts (Control-Command-K for the key bar, Control-Command-0 to reset the zoom, Control-Command-D to disconnect); other shortcuts go to the Mac. Text copied on the Mac reaches the iPhone or iPad clipboard; to send the other way, use the paste button next to the text field (the app never reads the clipboard on its own, so iOS does not ask for paste permission).

The app is distributed ad hoc over the air, so it installs only on devices registered with the signing team. `make ota` builds and deploys it, and `make ota-build` only builds it into `build/ota`. Set these in `Config/Local.xcconfig` (write `//` in the URL as `/$()/`, because `//` starts an xcconfig comment):

```xcconfig
MR_OTA_TEAM = YOUR_TEAM_ID
MR_OTA_BASE_URL = https:/$()/example.com/macRemote
MR_OTA_SSH = user@example.com
MR_OTA_REMOTE_DIR = /srv/www/macRemote
```

### Notes

The virtual display uses Apple's private `CGVirtualDisplay` API. It may stop working after an OS update, and the app cannot be distributed through the App Store. This is a personal project and has not received a security audit; use it only on a network you trust. macRemote requires Accessibility (or PostEvent) permission for input events and Screen Recording permission to capture a display.

### License

MIT. See [LICENSE](LICENSE).

## 日本語

macRemote は、Thunderbolt Bridge、USB、または LAN で接続した2台の Mac の画面を共有し、操作するアプリです。一方を **Main**、画面を共有する側を **Secondary** として使います。Secondary の音声を Main の音量で再生することもできます（その間 Secondary からは音が出ません）。

### インストールとアップデート

[GitHub Releases](https://github.com/m-tkg/macRemote/releases/latest) から `MacRemote.zip` をダウンロードして展開し、`MacRemote.app` を「アプリケーション」へ移動します。アプリのメニューまたはメニューバーのメニューから **アップデートを確認…** を選ぶと、手動で確認できます。起動時、6時間ごと、スリープから復帰したときにも自動で確認します。新しいバージョンが見つかったら **更新** を選ぶとダウンロードとインストールを行い、アプリを再起動します。接続中は接続が切断されます。

リリースするには、バージョンタグを push します。例：

```sh
git tag v0.1.0 && git push origin v0.1.0
```

### 動作環境

- macOS 26 以降を搭載した Apple silicon Mac 2台
- Thunderbolt Bridge、USB ネットワーク接続、または通信可能な LAN
- 入力操作にはアクセシビリティ（または PostEvent）の許可、画面の取得には画面収録の許可、音声の転送には Secondary でシステム音声の録音の許可

### ビルド

ソースからビルドする場合は Xcode と XcodeGen が必要です。Swift は Xcode に含まれます。

```sh
make build
make test
make release
```

`make` だけでは Xcode プロジェクトを再生成します。アプリのビルドには `make build` を使います。`make build` と `make test` は Developer ID 証明書なしで動作し、アドホック署名を使います。`make release` には **Developer ID Application** 証明書が必要です。該当する証明書が複数ある場合は `MR_RELEASE_SIGN_IDENTITY` で選択します。

必要なローカル設定は Git 管理対象外の `Config/Local.xcconfig` に記述します。`MR_SECONDARY_HOST` は任意の `make deploy` ターゲットで使います。

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
MR_RELEASE_SIGN_IDENTITY = YOUR_DEVELOPER_ID_APPLICATION_CERTIFICATE
MR_SECONDARY_HOST = secondary.local
```

任意の `make install`、`make deploy`、`make zip` も Release アプリをビルドするため、Developer ID Application 証明書が必要です。

### 使い方

1. 2台の Mac に macRemote の最新リリースをインストールして起動します。
2. 操作する側の Mac で、一覧から相手の Mac を選びます（見つからないときは両方で **探索** を実行します）。どの Mac も「接続する」と「接続を受ける」を同時に行えるので、役割の設定はありません。接続した側がその接続での **Main**、接続された側が **Secondary** になります。
3. 両方に表示されるペアリング確認コードを照合して承認します。

Main・Secondary のどちらかで接続中の Mac は「接続中」と表示されます。ペアリング済みの機器からは **切断して接続…** を選んで確認すると、いまの接続を切断して接続できます。まだペアリングしていない機器は、接続が終わるまで接続できません。アプリからアップデートするときは、先に接続を切断してから再起動します。映像の設定は、その Mac から接続したときに使います。接続された側は、接続してきた Mac の設定に従います。接続直後は必ず相手の Mac の既存の画面を映すので、接続しただけで画面が増えることはありません。画面を追加したいときは、表示画面のメニューから **仮想ディスプレイ** を選びます。

Spotlight や入力ソースの切り替え（⌃Space など）のように Main 側の Mac が先に使うショートカットは、キーを押しても相手に届きません。設定画面の **送信するショートカット** で、修飾キーのボタンとキーのメニュー、またはキーを押して登録すると、接続中のウィンドウのタイトルバーで表示画面のメニューの隣にボタンが出ます。押すとその組み合わせを相手の Mac に送ります。フルスクリーンでは画面の上端にポインタを持っていくとタイトルバーが出ます。**フルスクリーンでもタイトルバーのボタンを常に表示** をオンにすると、常に表示されます。

### iPhone と iPad

iPhone・iPad 用アプリを Wi-Fi 経由の **Main** として使えます。操作したい Mac で **iPhone・iPad から Wi-Fi で接続できるようにする** をオンにすると、その Mac は LAN の接続でも待ち受け、Bonjour（`_macremote._tcp`）で自分の存在を知らせます。同じネットワークでアプリを開いて Mac を選び、両方に表示されるペアリング確認コードを照合します。

タッチ操作はトラックパッドと同じ考え方です。1本指でなぞるとカーソルが動き、タップでクリック、タップしてすぐなぞるとドラッグ、2本指でタップすると右クリック、2本指でなぞるとスクロール、ピンチで手元の表示を拡大・縮小します。キーボードボタンを押すと、入力欄と ⌘・⌥・⌃・esc・矢印などのキーが出ます。日本語を含め、入力した文字はそのまま Mac に入力されます。iPad につないだトラックパッド、マウス、キーボードでは Mac を直接操作できます。iPad では「この端末に合わせた画面」を選ぶと、ウィンドウの大きさを変えたときに Mac の仮想ディスプレイも同じ形に変わり、メニューバーから接続の操作ができます。ショートカットは Control-Command の組み合わせで、Control-Command-K でキーボードバー、Control-Command-0 で拡大を元に戻す、Control-Command-D で切断です。それ以外のショートカットは Mac に送られます。Mac でコピーした文字は iPhone・iPad のクリップボードに入ります。逆向きは入力欄の横のペーストボタンで送ります（アプリが勝手にクリップボードを読まないので、ペーストの許可を求めるダイアログは出ません）。

アプリは ad-hoc 署名で OTA 配布するため、署名に使うチームに登録した端末にだけインストールできます。`make ota` でビルドして配信し、`make ota-build` は `build/ota` にビルドするだけです。`Config/Local.xcconfig` に次を設定します（xcconfig では `//` 以降がコメントになるので、URL の `//` は `/$()/` と書きます）。

```xcconfig
MR_OTA_TEAM = YOUR_TEAM_ID
MR_OTA_BASE_URL = https:/$()/example.com/macRemote
MR_OTA_SSH = user@example.com
MR_OTA_REMOTE_DIR = /srv/www/macRemote
```

### 注意

仮想ディスプレイには Apple の非公開 API `CGVirtualDisplay` を使っています。OS の更新後に動かなくなる可能性があり、App Store では配布できません。個人プロジェクトで、セキュリティ監査を受けていません。信頼できるネットワークでのみ使用してください。入力イベントにはアクセシビリティ（または PostEvent）の許可、画面取得には画面収録の許可が必要です。

### ライセンス

MIT。詳細は [LICENSE](LICENSE) を参照してください。

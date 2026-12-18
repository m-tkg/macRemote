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
2. Set one Mac to **Main** and the other to **Secondary**.
3. Use **Explore** on both Macs to find a peer, or select a discovered peer from the Main Mac's list.
4. Confirm the pairing code shown on both Macs.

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
2. 一方を **Main**、もう一方を **Secondary** に設定します。
3. 両方で **探索** を実行して相手を見つけるか、Main の一覧から相手を選びます。
4. 両方に表示されるペアリング確認コードを照合して承認します。

### 注意

仮想ディスプレイには Apple の非公開 API `CGVirtualDisplay` を使っています。OS の更新後に動かなくなる可能性があり、App Store では配布できません。個人プロジェクトで、セキュリティ監査を受けていません。信頼できるネットワークでのみ使用してください。入力イベントにはアクセシビリティ（または PostEvent）の許可、画面取得には画面収録の許可が必要です。

### ライセンス

MIT。詳細は [LICENSE](LICENSE) を参照してください。

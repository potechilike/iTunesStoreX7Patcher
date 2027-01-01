# iTunesStoreX7Patcher

[English](README.md) | **日本語**

![Made with Muse](https://img.shields.io/badge/Made%20with-Muse%20from%20Meta-blueviolet)
![AI Disclosure](https://img.shields.io/badge/AI-vibe--coded-orange)

**iOS 7 の iTunes Store を修正します！**

<p align="center">
  <img src="screenshots/NEE.png" width="30%">
  <img src="screenshots/movie.png" width="30%">
  <img src="screenshots/appstore.png" width="30%">
</p>

## 概要

_iTunesStoreX7Patcher_ は、_[iTunesStoreX7](https://github.com/Junior-Is-Great67/iTunesStoreX7)_ (開発: f3ar4future / Jyvee氏) にiTunes Storeの修正機能を追加するパッチTweakです。

iTunesStoreX7はiOS 7のApp Storeを修正しますが、iTunes Storeは接続できないままです。このTweakは不足部分を補い、iTunes Storeが使えるようにします。

このTweak単体では動作せず、TLSについてをiTunesStoreX7に、ログインをGSAPortに依存します。2つをインストールの上、導入してください。

### AI使用の開示とベースTweak

このTweakは、生成AIである **[Muse from Meta](https://muse.ai/) によってバイブコーディングされました。**

また、Victor Lobe氏の _[AppStoreFix](https://github.com/victorlobe/AppStoreFix-Tweak)_ (MITライセンス) をベースに、iOS 7向けに移植・調整して開発されました。

## 動作環境

- iOS 7.xでのみ動作します (脱獄済み、MobileSubstrate必須)。
- iPhone 5S (iOS 7.0.4) で動作確認済み。fat armv7+arm64バイナリのため、32bitのiPhone 4 (iOS 7) でも動作するはずです（未確認）。
- iTunesStoreX7 と GSAPortが必須です。

## インストール方法

1. Cydiaに Jax's Repo (`http://cydia.jyvee8games.org/`) と Pod's Repo (`http://repo.podpod123.com/`) を追加します。
2. PotechiLike Cydia Repo (`https://potechilike.github.io/repo/`) を追加します。
3. GSAPort と iTunesStoreX7 と iTunesStoreX7Patcher を検索し、キューに追加します。
4. インストールし、再起動します (リスプリングだと不十分なので再起動してください)。
5. yeah

iTunesStoreX7, GSAPortがインストールされていることを確認してください。パッケージの依存関係 (`org.jyvee8games.itunesfix` と `com.podpod123.gsaport`) としても宣言されているため、不足している場合はCydia/dpkgが要求します。

## 機能

### iTunes Store

- 「iTunes Storeに接続できません」を修正
- ランキングとページの閲覧
- 曲のダウンロード
- 曲の購入
- 検索
- 試聴 (曲とミュージックビデオ)
- 映画の作品詳細ページ (予告編、レビュー、関連作品)
- オーディオブックの「おすすめ」とカテゴリページ

### App Store (一部)

- サインインと新規無料アプリの入手（リトライ付きログインリレー。GSAPort必須）
- 検索機能の修正
- 「おすすめ」タブの言語とランキングの修正

## 既知の問題

### 直さない

- **初導入時に「iOS のアップデートが可能です」と出ることがあります。「後で行う」を選択してください。**
- **GSAPortがないとサインインに失敗します。**GSAPortをインストールしてください（概要を参照）。パッケージの Depends にも宣言されている必須依存です。
  - サインインに時間がかかることがあります。ログインリレーがエンドポイントを切り替えながら最大約75秒リトライしてから諦めます。サインイン画面が止まって見えても、すぐキャンセルせず少し待ってください。
- App Storeの「近くで人気」とウィッシュリストは動作しません。(サ終)
- iTunesで購入済みの楽曲は初期表示が価格 (未購入の状態) になります。(旧経路ではサーバーが所有情報を返さないため)
  - タップすると購入済み/ダウンロードのダイアログが出るので、**二重購入は起きません**。試聴バーの初期ラベルも同様です。
- 映画の予告編サムネイルの縦横比がおかしくなっています。
- 映画ページの「レビューを書く」ボタンは機能しません。

### 直す予定

- iBooksが使えない (修正予定: v3.0.0)
- 一部のストアフロント（例：ウクライナ）でApp Storeの「おすすめ」タブが読み込めないことがあります。調査中です。該当ストアフロントのログ提供歓迎！！

もし _バグ_ を見つけたら、Issuesから報告してください！

## ビルド

[Theos](https://theos.dev/)でビルドします。同梱の `build.sh` は、iOS 7.0をデプロイメントターゲットとするfat armv7+arm64 dylibをビルドし、gzip圧縮の`.deb`としてパッケージングします (iOS 7時代のdpkgはzstd圧縮のdebを展開できません)。

新しいSDKでiOS 7向けTweakをビルドする際の重要な注意点：`-fno-autolink` と `-Wl,-undefined,dynamic_lookup` の組み合わせが**必須**です。iPhoneOS 9.3 SDKのautolinkは、Foundationのクラスシンボル (例：`NSURLProtocol`) をCFNetworkに束縛しますが、iOS 7のCFNetworkはそれらをエクスポートしていないため、dyldがログもクラッシュもなく無言でdylibのロードに失敗します。両フラグはすでに `Makefile` に設定されています。

## ライセンス

このプロジェクトは全面MIT Licenseで提供されており、完全にオープンソースです。

ライセンスの詳細は[LICENSE](LICENSE)を参照してください。

- Victor Lobe氏のAppStoreFixをベースにしています。MITライセンスの要件に従い、彼の著作権表示はLICENSEファイルに保持されています。ソフトウェアのコピーや大部分を使用する際も保持してください。
- iTunesStoreX7はf3ar4future / Jyvee氏による別作品です。このリポジトリや.debには**含まれておらず**、それぞれの条件の下にあります。
- GSAPortも同様にPod氏による別作品であり、このリポジトリや.debには**含まれていません**。
- このソフトウェアは“as is”で提供され、いかなる保証もありません。自己責任で使用してください。
- このプロジェクトはApple Inc.と提携、推奨、後援関係にありません。iTunes Store、App Store、iOSはApple Inc.の商標です。

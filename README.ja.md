# iTunesStoreX7Patcher

[English](README.md) | **日本語**

![Made with Muse](https://img.shields.io/badge/Made%20with-Muse%20from%20Meta-blueviolet)
![AI Disclosure](https://img.shields.io/badge/AI-vibe--coded-orange)

**iOS 7 iTunes Store Fixer!**

## 概要

iTunesStoreX7Patcherは、[iTunesStoreX7](https://github.com/Junior-Is-Great67/iTunesStoreX7)（開発: f3ar4future / Jyvee氏）にiTunes Storeの修正機能を追加するパッチTweakです。

iTunesStoreX7はiOS 7のApp Storeを修正しますが、iTunes Storeは接続できないままです。このTweakは不足部分——主にiOS 7が `nil` を返してしまうURL bagの値（ストアフロントや検索のキー）——を補い、iTunes Storeが開き、検索やダウンロードができるようにします。

**v2.0.0**ではApp Storeの検索も修正しました。Enterで検索すると結果が出なかったのは、検索リクエストに `clientApplication=Software` が欠けていたためで、このTweakが自動で追加します。

**動作にはiTunesStoreX7が必須です。** このTweak単体では動作せず、現代的なTLSについてはiTunesStoreX7に依存します。iTunesStoreX7はJax's Repoから追加できます。

- リポジトリURL: `http://cydia.jyvee8games.org/`

**このTweakはVibe-codingで制作されました。** 重大なバグを含む可能性があるため、**自己責任でインストールしてください！**

**v2.1.0**（v2.0.0からの変更点）:
- iTunes Storeの試聴バーを修正しました（曲名・アーティスト・価格を表示。価格タップで純正の購入確認シート、バー本体タップでアルバムページへ移動）。
- App Storeの「おすすめ」を修正しました（端末/アカウントのストアフロントに合わせて言語・通貨を表示し、セクションの中身と「全て見る」先も空白にならず表示されます）。

## 既知の問題

- App Storeの**「近くで人気」**は動作しません。サーバー側のエンドポイントが終了しているようです（403）。
- 購入済みのiTunes曲は初期表示が価格になります（旧経路ではサーバーが所有情報を返さないため）。タップすると購入済み/ダウンロードのダイアログが出るので、二重購入は起きません。試聴バーの初期ラベルも同様です。
- **ウィッシュリスト**：App StoreのウィッシュリストはiOS 11（2017年）でAppleにより廃止済み。iTunes音楽ウィッシュリストは動作します（追加・削除確認済み）。
- 映画の作品詳細、ミュージックビデオの試閲覧、オーディオブックの「おすすめ」は空白/再生不可の場合があります（v2.2.0で対応予定）。

## ロードマップ

- **v2.2.0**（予定）：映画作品詳細、ミュージックビデオ試閲覧、オーディオブック「おすすめ」。
- **v3.0.0**（予定）：Apple Books Store修正（iBooks）。

## 動作環境

- iOS 7.xでのみ動作します（脱獄済み、MobileSubstrate必須）。
- iPhone 5S（iOS 7.0.4）で動作確認済み。fat armv7+arm64バイナリのため、32bitのiPhone 4（iOS 7）でも動作するはずです（未確認）。
- iTunesStoreX7が必須です。

## インストール方法

1. Jax's RepoからiTunesStoreX7をインストールします。
2. [Releases](../../releases)から`.deb`ファイルをダウンロードし、iDevice側でiFile（またはその他の.debインストーラー）でインストールします。
3. デバイスを再起動します（リスプリングでは不十分です——`itunesstored`の再起動が必要です）。
4. Fun!

先にiTunesStoreX7がインストールされていることを確認してください。パッケージの依存関係（`org.jyvee8games.itunesfix`）としても宣言されているため、不足している場合はCydia/dpkgが要求します。

## AI使用の開示とベースTweak

このTweakは、生成AIである**[Muse from Meta](https://muse.ai/)によりVibe-codingで制作されました。**

Victor Lobe氏の[AppStoreFix](https://github.com/victorlobe/AppStoreFix-Tweak)（MITライセンス）をベースに、iOS 7向けに移植・調整して開発されました。

## ビルド

[Theos](https://theos.dev/)でビルドします。同梱の `build.sh` は、iOS 7.0をデプロイメントターゲットとするfat armv7+arm64 dylibをビルドし、gzip圧縮の`.deb`としてパッケージングします（iOS 7時代のdpkgはzstd圧縮のdebを展開できません）。

新しいSDKでiOS 7向けTweakをビルドする際の重要な注意点：`-fno-autolink` と `-Wl,-undefined,dynamic_lookup` の組み合わせが**必須**です。iPhoneOS 9.3 SDKのautolinkは、Foundationのクラスシンボル（例：`NSURLProtocol`）をCFNetworkに束縛しますが、iOS 7のCFNetworkはそれらをエクスポートしていないため、dyldがログもクラッシュもなく無言でdylibのロードに失敗します。両フラグはすでに `Makefile` に設定されています。

## ライセンス

このプロジェクトはMITライセンスです。詳細は[LICENSE](LICENSE)を参照してください。

- Victor Lobe氏のAppStoreFixをベースにしています。MITライセンスの要件に従い、彼の著作権表示はLICENSEファイルに保持されています。ソフトウェアのコピーや大部分を使用する際も保持してください。
- iTunesStoreX7はf3ar4future / Jyvee氏による別作品です。このリポジトリや.debには**含まれておらず**、それぞれの条件の下にあります。
- このソフトウェアは「現状のまま」提供され、いかなる保証もありません。自己責任で使用してください。
- このプロジェクトはApple Inc.と提携、推奨、後援関係にありません。iTunes Store、App Store、iOSはApple Inc.の商標です。

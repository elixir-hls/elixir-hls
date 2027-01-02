# はじめに: AMD Kria KR260

このガイドでは KR260 固有の環境準備、プロジェクト作成、ボードへの書き込みを説明します。Sipeed Tang Primer 25K の手順は[こちら](getting_started.md)です。共通の Elixir 関数、回路の確認、ストリームの例は、そちらの 3〜5 章と 7 章を参照してください。

## 1. 必要なもの

- KR260、microSD カード、LAN ケーブル。ボードのブートファームウェアは 1.08 以降が必要です。確認・更新方法は [nerves_system_kr260 の説明](https://github.com/elixir-hls/nerves_system_kr260#boot-firmware)を参照してください。
- Vivado 2024.2 と `dtc`（Ubuntu / Debian では `sudo apt install device-tree-compiler`）。
- Erlang/OTP 29 と Elixir、および[Nerves のインストール手順](https://hexdocs.pm/nerves/installation.html)にあるツール。開発 OS に合った手順に従い、記載されたパッケージをすべて入れてください。Ubuntu / Debian の手順にある `libmnl-dev` は、ホスト上で `nerves_uevent` などの Nerves 依存をコンパイルするときに必要です。
- Elixir HLS 共通の開発ツール: Python 3、Icarus Verilog、CIRCT 1.160.0（`hlstool` と `mlir-opt`）。インストール方法は[Getting started: Tang Primer 25K の 1 章](getting_started.md#1-what-you-need)を参照してください。KR260 用の FPGA ツールは Vivado です。

## 2. Nerves プロジェクトを作る

Nerves アプリを作り、KR260 システムと Elixir HLS を加えます。

```sh
mix archive.install hex nerves_bootstrap
mix nerves.new first_kernel
cd first_kernel
```

`mix.exs` を次のように変更します（`...` は既存の設定です）。

```elixir
  @all_targets [:kr260, ...]          # :kr260 を追加

  def project do
    [
      ...
      erlc_paths: ["build/gen"],      # mix ehls.build が作る hw_kernels.erl
      ...
    ]
  end

  defp deps do
    [
      ...
      # ほかの nerves_system_... の行は削除
      {:nerves_system_kr260, "~> 0.2.0", runtime: false, targets: :kr260},
      {:ehls_kr260, github: "elixir-hls/ehls_kr260"}
    ]
  end
```

ほかの `nerves_system_...` の行を残すと、`nerves_system_br` の版が合わず `mix deps.get` が失敗することがあります。

`config/config.exs` の `import Config` の後に、ターゲットを設定します。

```elixir
config :elixir_hls, target: :kr260
```

`lib/first_kernel/application.ex` の `else` 側にある `target_children` に、FPGA の回路を読み込むプロセスを加えます。

```elixir
    defp target_children() do
      [
        {EHLS.Nerves.FPGA, otp_app: :first_kernel}
      ]
    end
```

`.gitignore` に `/build/` と `/priv/ehls/` を加え、依存関係を取得します。KR260 ターゲットに必要な FPGA SoC サポートとツールチェーンは依存パッケージから用意されます。Tang Primer 用の LiteX 基盤セットアップは、KR260 アプリの準備には含まれません。

```sh
mix deps.get
```

例のソースは `lib/first_kernel.ex` です。共通ガイドの[3 章](getting_started.md#3-functions)に沿って `FirstKernel` を書き、4〜5 章で回路を配置して確認します。

## 3. KR260 向けにビルドして動かす

Nerves ターゲット用の端末で実行します。

```sh
export MIX_TARGET=kr260
mix deps.get
mix ehls.doctor             # 最初に一度: 必要なツールを確認
mix ehls.build              # 回路の確認と Vivado 用 FPGA ファイル
mix firmware                # 回路とアプリを含む Nerves ファームウェア
mix burn                    # ファームウェアを microSD に書く
```

最初の `mix ehls.build` は数分かかることがあります。タスクが生成する前に出る `:hw_kernels.pipeline/1` が未定義という警告は問題ありません。

`MIX_TARGET=kr260` を設定した端末では `iex -S mix` や `mix test` を使わないでください。CPU 上での確認は、その変数を設定していない別の端末で行います。

カードを挿入し、KR260 をネットワークにつないで電源を入れます。ボードの IEx に接続します。

```sh
ssh nerves.local
```

配置したインスタンスを呼び出します。

```elixir
iex> FirstKernel.larger_plus_one_hw(0x0002_0005)
16
iex> FirstKernel.larger_plus_one_hw(:value)
16
```

`nerves.local` に接続できない場合は別の LAN ポートを試してください。`mix nerves.new` の既定設定では `eth0` を使います。

2 回目以降はカードを挿したまま、ネットワーク経由でファームウェアを送れます。

```sh
mix ehls.build && mix firmware && mix upload nerves.local
```

[ストリームの例](getting_started.md#7-many-values-a-stream)を追加するときは共通ガイドのコードに従い、その章の KR260 向け IEx の例を使います。

## 次に読むもの

- [ehls_kr260](https://github.com/elixir-hls/ehls_kr260): KR260 で使えるピン、USB、必要なもの。
- [Getting started: Tang Primer 25K](getting_started.md): 共通の Elixir コード、シミュレーション、ストリームの例。
- [Elixir の記述とハードウェア](elixir_to_hardware.ja.md): Elixir の式が回路になる仕組み。

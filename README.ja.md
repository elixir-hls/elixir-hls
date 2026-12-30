# elixir-hls

[English](README.md) | 日本語

Elixir HLS は、FPGA を使うシステムの全体を、Elixir で書くための開発環境です。USB の PHY（信号を送受信する部品）との接続のように FPGA の
記述が必須の部分から、アプリケーションまでを、Elixir で一元的に書けるようにすることを目指しています。

目指しているのは、次の 3 つを、1 つの Elixir のプログラムの中で開発できることです。

- **FPGA の回路:** ピンの信号やクロックを扱う回路も、データを計算する回路も、Elixir で書く。
- **CPU と FPGA の連携:** CPU の Elixir から回路を関数として呼び、データやイベントを受け渡しする。そのつなぐ部分も、一緒に開発する。
- **ハードウェアへのオフロード:** CPU で動く処理のうち、速くしたい部分だけを FPGA に任せる。

なぜこの形にしたのかは、[構想](docs/vision.ja.md)に書いています。今できることは、次のとおりです。

## 現状

Elixir HLS 0.4.0 は、まだ初期の段階のリリースです。整数の関数（リスト、状態、表、回数の決まったループを含む）と、それらをストリームや
イベントでつないだものを回路にし、FPGA でも CPU でも動かせます。KR260 では、`Agent` が持つボードのメモリを、CPU と回路の両方から使えます。
[Nx](docs/syntax_and_rules.ja.md#nx) で書いた整数の計算も、一部を回路にできます（開発中です）。FPGA の中では、回路どうしを直接配線し、
独自のクロックで動かし、ピンにつなぐこともできます。CPU の上では、インスタンスや `GenServer` のモジュール全体を、
その Elixir から生成した C として動かせます。FPGA に置いたインスタンスや、CPU を除いた設計全体を Verilog として書き出し、
ほかのツールの流れに渡すこともできます。ボードは、Sipeed Tang Primer 25K（AtomVM）と
AMD Kria KR260（Nerves）で動きます。動く例は FM ラジオ（[elixir-hls-fm-radio](https://github.com/elixir-hls/elixir-hls-fm-radio)）です。復調のすべてが
FPGA で動きます。まだないものは、割り算、浮動小数点数、再帰、Elixir のストリームのうち全体がそろう必要があるもの、などです。
リリースごとの変更は [CHANGELOG](CHANGELOG.md)（英語）にあります。

## 例

```elixir
defmodule KernelDemo do
  use EHLS

  @spec stream_kernel(u32) :: s18
  def stream_kernel(x) do
    a = signed(x &&& 0xFFFF, 16)
    b = signed(x >>> 16, 16)
    if a > b, do: a * 3 + b, else: a + b * 2
  end

  # 値を受け取って値を返す。CPU が書き込み、回路が計算し、結果が保たれる
  @spec kernel_hw(u32) :: s18
  definstance kernel_hw(x) do
    stream_kernel(x)
  end

  # ストリーム: 終わりのないデータを、少しずつ渡して計算する
  @spec accel(stream(u32)) :: stream(s18)
  definstance accel(words) do
    words |> map(&stream_kernel/1)
  end
end

KernelDemo.stream_kernel(0x0002_0001)       # 5。CPU で計算する
KernelDemo.kernel_hw(0x0002_0001)           # 5。FPGA で計算する
KernelDemo.accel([0x0002_0001])             # [5]。リストを渡すとリストが返る
KernelDemo.accel(<<1, 0, 2, 0>>)            # binary を渡すと binary が返る
```

`stream_kernel` は、32 ビットの値を受け取り、下位の 16 ビットと上位の 16 ビットを符号付きの
数として比べて、その結果で計算を変える関数です。整数を渡すと、CPU で、Elixir の関数として
計算します。

`definstance` は、回路を 1 つ FPGA に置きます。`kernel_hw` のように値を受け取るものは、CPU から関数のように呼べます。`accel` のように、
次々に来る値（ストリーム）を受け取るものもあります。リセット直後から動き続け、CPU を通さずに、デバイスのデータを流すこともできます。

ボードがなくてもできることと、ボードで動かす手順は、[はじめに](docs/getting_started.ja.md)で説明します。

`u32`（符号なし 32 ビット）のような型は、回路のビット幅になります。回路はビット幅の分だけ
配線と論理を使うので、幅を必要なだけに絞ると、回路が小さく速くなります。CPU では
Elixir の整数のまま計算します。値が型に収まらず結果が変わるときは、次のシミュレーションで見つかります。

```sh
mix ehls.compile --out build lib/kernel_demo.ex
```

`mix ehls.compile` は、ファイルの中のこうした関数を、それぞれ SystemVerilog の回路にします。
そのあと、どの回路も、元の関数とシミュレーションで照合します。一致しない回路があれば、
そこで止まります。

## 高位合成（HLS）

FPGA の回路は、ふつう Verilog などの言語で、どのクロックで、どのレジスタに、どの値を入れるかまで書きます。高位合成（High-Level Synthesis）は、
ソフトウェアの言語で書いた処理から、その回路を自動で作る技術です。Elixir HLS は、計算する回路を、この技術で Elixir の関数から作ります。

元の関数は、CPU でもそのまま動きます。作った回路は、元の関数と同じ結果になるかをシミュレーションで比べるので、Elixir の関数が、
そのまま回路の仕様になります。

## Elixir と Elixir HLS

書き方は、ふつうの Elixir と同じです。加わるものは、主に 2 つです。

- **`@spec` に書く、整数の型。** `u8` は符号なし 8 ビット、`s16` は符号付き 16 ビットです。
- **`definstance`。** 関数を、FPGA の中の回路として置きます。呼び方は、ふつうの関数と同じです。

値段のリストから、合計を求める例です。

```elixir
defmodule Shop do
  use EHLS

  @spec total(list(u16)) :: u32
  def total(prices), do: Enum.reduce(prices, 0, fn yen, sum -> sum + yen end)

  @spec total_hw(list(u16)) :: u32
  definstance total_hw(prices), do: total(prices)
end

Shop.total([100, 200, 300])          # 600。CPU で計算する
Shop.total_hw([100, 200, 300])       # 600。FPGA で計算する
```

FPGA がないときは、`total_hw` も CPU で動きます。そのため、`mix test` でそのまま確かめられます。

| 回路にできるもの | 0.4.0 では回路にできないもの |
|---|---|
| 整数の足し算、引き算、掛け算、ビット演算、比較 | 割り算、浮動小数点数 |
| タプル、リスト、定数の表 | 文字列、マップ |
| `if`、`case`、`cond`、パターンマッチ、回数の決まったループ | 再帰、例外 |
| `Enum.map` や `Enum.reduce` などのリストの計算 | `Enum.sort` や `Enum.filter` など |
| `map`、`filter`、`transform` などのストリームの処理 | プロセスを作ること |

どの書き方がどんな回路になるかは [Elixir の記述とハードウェア](docs/elixir_to_hardware.ja.md)に、書けるものの一覧と決まりは
[書き方と決まり](docs/syntax_and_rules.ja.md)にあります。

## FPGA 内の配線

`input` と `output` で、GPIO などのピンや、ほかの回路を、FPGA の中で直接つなげます。クロック同期の `transform` は各エッジで状態を更新し、ストリームは `valid/ready` で要素を運びます。値、クロック同期信号、FPGA 内イベント、ストリームの間で接続種別を変えるときは `to_value`、`to_clocked`、`to_event`、`to_stream` で明示します。別クロックには `cdc` を使います。

[接続の比較](docs/describing_hardware.ja.md#fpga-connections) · [ストリームから GPIO までの例](docs/describing_hardware.ja.md#stream-acceptance) · [外部クロックとタイミング制約](docs/circuit_examples.ja.md#cdc-board) · [SPI の実例](https://github.com/elixir-hls/elixir-hls/blob/main/examples/clocked_spi.ex)

## 必要なもの

- Elixir 1.18 以降
- CIRCT 1.160.0 の配布バイナリ（`hlstool` と `mlir-opt`）。CIRCT は、LLVM のプロジェクトの
  一つで、回路を作るためのコンパイラの基盤です。展開したディレクトリを、環境変数
  `CIRCT_BIN` に設定します（例: シェルの設定に
  `export CIRCT_BIN=$HOME/tools/circt-1.160.0/bin`）。
- python3
- Icarus Verilog（iverilog。12.0 で確かめています）。回路のシミュレーションに使います。
  Ubuntu / Debian では `sudo apt install iverilog`、macOS では `brew install icarus-verilog`
  で入ります。

## 資料

- [Elixir の記述とハードウェア](docs/elixir_to_hardware.ja.md): 最初に読む文書。Elixir のどの書き方が、どんな回路になるか
- [はじめに](docs/getting_started.ja.md): 関数を書いてから、ボードの回路で動かすまで
- リファレンス（英語。HexDocs のモジュールの説明）: `EHLS`（関数に書けるもの、ストリーム関数）、`EHLS.Pipeline`（インスタンス、レベル・イベント・ストリーム、CPU からの呼び出し）、`EHLS.Stream`（インスタンスがつなぐ関数。`Stream` と同じ名前）、`EHLS.Memory`（回路が読み書きする、ボードのメモリ）、`EHLS.Agent`（回路の中の、いくつかの関数で使う 1 つの状態）、`EHLS.PubSub`（トピック: イベント）、`EHLS.GPIO`（ピン）、
  `EHLS.Server`（GenServer としてのインスタンス）、`EHLS.NIF.Module`（CPU の上で C として動くモジュール）、
  `EHLS.Blocks`（ブロックのパッケージ。その回路、ピン、メモリ）、`EHLS.Wiring`（クロックごとに動く回路とピンの配線）、`EHLS.Nx`（Nx で書く計算。開発中）、`EHLS.Backend`（バックエンドの選び方、ターゲットに渡すファイル）、
  Mix タスク（`mix ehls.compile`、`mix ehls.verilog`、`mix ehls.build` など）
- [書き方と決まり](docs/syntax_and_rules.ja.md): 書けるものの一覧、リスト、メモリ、Nx、ストリーム、イベント、間違えやすいこと
- [CPU と NIF で動かす](docs/running_on_the_cpu.ja.md): NIF の指定、速さ、注意すること
- [ハードウェアを記述する Elixir](docs/describing_hardware.ja.md): ピン、クロック、信号の種類
- [回路でよく出てくるもの](docs/circuit_examples.ja.md): エッジ検出、波形の生成、ROM、RAM、クロックドメインなどの短い例
- [ブロックパッケージの作り方](docs/block_packages.ja.md): 作った回路を、名前で使える部品にする
- [用語集](docs/glossary.md)
- このリポジトリのテスト: `mix test`（MLIR と回路の説明の生成、CPU での計算）、`EHLS_TEST_CIRCT=1 mix test`（すべての例を CIRCT と iverilog にも通す。数分かかります）。
  マージの前に、`test/check.sh` で、これらと `ehls_atomvm` のテスト、Migen のシミュレーションをまとめて手元で実行します。GitHub では自動で実行しません
- [構想](docs/vision.ja.md): なぜ作るのか、層の構成、予定
- [設計](docs/design.ja.md): Elixir の関数が回路になるまでの内部の流れ
- [CHANGELOG](CHANGELOG.md)（英語）: リリースごとに加わったもの

`mix docs` で、これらの資料とモジュールのドキュメント（上のモジュール、バックエンド、mix タスク）を
HexDocs と同じ HTML として `doc/` に作ります。

## ライセンス

Apache-2.0（[LICENSE](LICENSE) を参照）。

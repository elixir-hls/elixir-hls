# ブロックパッケージの作り方

[English](block_packages.md) | 日本語

自分で作った回路の部品を、`i2s_out()` のように名前で使えるようにする方法を説明します。

ピンやクロックの書き方と、簡単な例は、[ハードウェアを記述する Elixir](describing_hardware.ja.md)にあります。用意されたパッケージを使うだけなら、
この文書は読まなくてもかまいません。

## パッケージの全体

パッケージは、2 つのモジュールでできています。アプリケーションが送った値で LED を点ける部品の例です。

1 つ目は、パッケージの説明です。`endpoints` に、外とつながる所を書きます。

```elixir
defmodule Panel do
  use EHLS.Blocks

  def endpoints(_options) do
    %{lamp: {:sink, :u1}, led: {:pins, :out, "j5:1"}}
  end
end
```

2 つ目は、回路です。`endpoints` に書いた名前を、`input` と `output` で使います。

```elixir
defmodule Panel.Circuits do
  use EHLS, blocks: [Panel]

  definstance light, on: :fpga do
    input(:lamp)              # 値が 1 つ届くたびに、1 回だけ来る
    |> to_value(initial: 0)   # 最後に届いた値を保つ。まだ届いていない間は 0
    |> output(:led)
  end
end
```

`light` には引数がないので、`@spec` は書きません。`lamp` と `led` の型は、`endpoints` に書いてあります。

使う側は、`blocks:` にパッケージを書きます。すると、`endpoints` の `lamp` が、パイプの終わりに置く部品 `lamp()` になります。受け取るのは、
`{:sink, :u1}` の型の値のストリーム（`stream(u1)`）です。

```elixir
defmodule MyApp do
  use EHLS, blocks: [Panel]

  @spec switch(stream(u1)) :: :ok
  definstance switch(xs), do: xs |> lamp()
end
```

```elixir
MyApp.switch(:start)
MyApp.switch([1])     # LED が点く
MyApp.switch([0])     # LED が消える
```

<a id="items"></a>

## 省ける項目

`use EHLS.Blocks` と書いたモジュールでは、必ず書くのは `endpoints` だけです。次の 6 つは、書かなければ自動で決まります。変えたいときだけ書きます。

| 関数 | 何を決めるか | 書かないとき |
|---|---|---|
| `gateware` | FPGA の中での、このパッケージの名前。小文字で書く | モジュール名から決まる。`Panel` なら `"panel"`、`MyPkg.Lamp` なら `"my_pkg_lamp"` |
| `circuits` | 回路を書いたモジュール | 名前の後に `.Circuits` を付けたもの。`Panel` なら `[Panel.Circuits]` |
| `blocks` | アプリケーションがパイプで使う部品 | `endpoints` のシンクとソース |
| `types` | その部品の `{受け取る型, 出す型}` | `endpoints` に書いた型 |
| `soc` | どの土台（SoC）の上で使うか | `:litex`。LiteX は、CPU、メモリ、回路をつなぐ部分を作るツール |
| `peripherals` | 回路を Elixir で書くパッケージでは使わない | `[]` |

<a id="endpoints"></a>

## エンドポイント

`endpoints` は、パッケージの回路が外とつながる所の一覧です。パッケージを自分で作るときに書きます。ここに名前を書くと、回路の中で、その名前を使って
アプリケーション、CPU、ピンとやり取りできます。

## 例: アプリケーションと CPU から LED を点ける

上の部品に、CPU が直接点ける LED を 1 つ足します。CPU が値を書く所を、**レジスタ**と呼びます。CPU と回路の両方から見える、値の
置き場所です。

```
アプリケーション ──( lamp )───▶ [ 回路 ] ──( led )────────▶ ピン j5:1
CPU             ──( power )──▶ [ 回路 ] ──( power_led )──▶ ピン j5:2
```

**1. `endpoints` に、名前を書きます。**

```elixir
def endpoints(_options) do
  %{lamp: {:sink, :u1},                  # アプリケーションから受け取る
    led: {:pins, :out, "j5:1"},
    power: {:register, :w, 1},           # CPU が書く
    power_led: {:pins, :out, "j5:2"}}
end
```

**2. 回路で、その名前を読み書きします。**

```elixir
definstance light, on: :fpga do
  input(:lamp) |> to_value(initial: 0) |> output(:led)
  input(:power) |> output(:power_led)
end
```

**3. 外から使います。**

```elixir
MyApp.switch([1])     # lamp に 1 を送る。j5:1 の LED が点く
Panel.power(1)        # power に 1 を書く。j5:2 の LED が点く
```

`Panel.power` は、パッケージのモジュール `Panel` に書く、普通の関数です。レジスタに書く呼び出しに、名前を付けています。

```elixir
def power(value), do: :hw_kernels.runtime().reg_write(:hw_kernels.reg(:panel, :power), value)
```

`:panel` は、[パッケージの名前](#items)です。モジュール名 `Panel` から決まります。`:power` は `endpoints` に書いた名前です。

用意されたパッケージを使うだけなら、`endpoints` は書きません。[`EHLS.GPIO`](describing_hardware.ja.md) のように、ピンに名前を付けるだけのときも、要りません。

## エンドポイントの書式

1 つのエンドポイントは、`名前: {種類, 向き, 型かビット数, オプション}` の形です。種類によって、要らないものは書きません。

| 部分 | 意味 | 例 |
|---|---|---|
| 名前 | 回路で使う名前。自由に決める | `power:` |
| 種類 | 何とつながるか | `:register`（CPU）、`:pins`（ピン） |
| 向き | ピンは回路から見て、`:in` が入力、`:out` が出力。レジスタとメモリは CPU から見て、`:w` が書く、`:r` が読む | `:w` |
| 型かビット数 | 値の大きさ | `:u8`、`1` |
| オプション | 細かい指定 | `buffer: 64` |

- シンクとソースは、アプリケーションが `lamp()` のように名前で使う部品です。
- `endpoints` の引数は、使う側が `blocks: [{Panel, 設定}]` と書いたときの設定です。使わないときは、`_options` と書きます。

## エンドポイントの種類

つながる相手ごとの一覧です。右の列は、回路での使い方です。

| 相手 | 書き方 | 何か | 回路では |
|---|---|---|---|
| アプリケーション | `{:sink, :u8}` | **シンク**。パイプの終わりで、値を受け取る | `input` |
| | `{:source, :u8, buffer: 64}` | **ソース**。パイプの始まりで、値を出す。`buffer:` は、ためておける数 | `output` |
| | `{:port, :in, 1}`、`{:port, :out, 1}` | **ポート**。アプリケーションの回路と、信号を直接つなぐ | `output`、`input` |
| CPU | `{:register, :w, 8}` | CPU が書くレジスタ | `input` |
| | `{:register, :r, 8}` | CPU が読むレジスタ | `output` |
| | `{:memory, :w, :u8, 512}` | CPU と共有するメモリ。512 は、値の数 | 名前で `read` と `write`。この書き方は廃止予定（[例と説明](circuit_examples.ja.md#shared-memory)） |
| ピン | `{:pins, :in, "j5:0"}` | 入力ピン | `input` |
| | `{:pins, :out, "j5:1"}` | 出力ピン | `output` |
| | `{:bus, ["j5:2", "j5:3"], enable: :bus_oe}` | 入力にも出力にもなるピン | `input` と `output` |
| | `{:clock, "j5:0", 100.0}` | 外から入るクロックのピン。100.0 は周期（ナノ秒） | `clock_domain`（[例](circuit_examples.ja.md#cdc-board)） |
| パッケージの中 | `{:wire, 8}` | パッケージの回路どうしをつなぐ信号 | 片方が `output`、ほかが `input` |

## シンクとポート

**シンク**は、アプリケーションが送った値を回路に渡します。回路の `input` には、値が 1 つ届くたびに 1 回だけ来ます。同じ値が続いても、1 つずつ来ます。
この値をどう使うかは、回路に書きます。

| 使い方 | 書き方 | 例 |
|---|---|---|
| 最後に届いた値を保つ | `input(:lamp) \|> to_value(initial: 0)` | LED、音量 |
| 値が届いたクロックを知る（`{valid, 値}`） | `input(:lamp) \|> to_clocked(:sys, initial: 0)` | SPI の送信 |
| ストリームとして使う | `input(:lamp) \|> to_stream(buffer: 16, overflow: :drop)` | 届いた値の計算 |

`to_value` で保った値は、インスタンスを止めても残ります。ボードをリセットすると、`initial:` に書いた値に戻ります。

**回路の処理より速く、値を送らないでください。** シンクは、送る側を待たせられません。回路が前の値を処理している間に次の値が届くと、その値は失われます。
たとえば、1 つの値を送り出すのに 16 クロックかかる回路には、値の間隔を 16 クロックより長くして送ります。

**ポート**は、アプリケーションの回路と、いつでも読める信号をつなぎます。`:in` と `:out` は、アプリケーションから見た向きです。`:in` は、パッケージが書き、
アプリケーションが読みます。値は 1 クロック遅れて届きます。アプリケーションから、パッケージの回路をリセットする信号を渡すときも、ポート（`{:port, :out, 1}`）を使います。

## バックプレッシャー対応のソース

ソースの値は、FIFO を通ってアプリケーションに届きます。いっぱいのときに来た値は、失われます。失わずに回路を待たせたいときは、`ready:` を付けます。

```elixir
def endpoints(_options) do
  %{bytes: {:source, :u8, buffer: 1024, ready: :bytes_ready}}
end
```

回路は、`input(:bytes_ready)` が 1 のときだけ、値を渡せます。0 の間は、同じ値を出し続けて待ちます。値を出していることは、
`output(:bytes, when: valid)` の `when:` で知らせます。

アプリケーションが止まっている間は、回路が止まらないように、値を受け取って捨てます。

## 内部信号（wire）

パッケージの回路を、いくつかの `definstance` に分けたときに、その間をつなぎます。1 つの `definstance` が `output(:k)` で書き、ほかが `input(:k)` で
同じクロックのうちに読みます。Verilog のモジュールを、ネットでつなぐのと同じです。

出力が入力に戻って輪になるときは、途中にレジスタを置いてください。ないと、コンパイルが止まります。

## ピンと I/O バッファ

ピンには、電圧の規格とタイミングを書けます。

```elixir
%{data: {:pins, :in, "j5:1", io_standard: "LVCMOS33", pull: :up},
  bus: {:bus, ["j5:2", "j5:3"], enable: :bus_oe}}
```

| 指定 | 書ける値 | 意味 |
|---|---|---|
| `io_standard:` | `"LVCMOS33"` のような、FPGA のメーカーが決めた規格の名前 | 電圧の規格。書かないと `"LVCMOS33"`（3.3 V） |
| `pull:` | `:up`、`:down`、`:none` | 入力と `:bus` のプルアップ、プルダウン。書かないと `:none` |
| `timing:` | 入力は `[clock: 名前, min: ns, max: ns]`、出力は `[clock: 名前, setup: ns, hold: ns]`、`:bus` は `[clock: 名前, min: ns, max: ns, setup: ns, hold: ns]` | クロックに対して、信号がいつ変わるか（[例](circuit_examples.ja.md#cdc-board)） |

**`io_standard:` の名前は、EHLS では確かめません。** そのまま FPGA のツールに渡します。使える名前は、FPGA ごとに次の資料にあります（英語）。
どれを使えるかは、ピンのあるバンクの電圧でも決まるので、ボードの回路図も確かめてください。

| ボード | 資料 |
|---|---|
| Tang Primer 25K（GW5A-25） | [GW5A series of FPGA Products Data Sheet（DS1103）](https://cdn.gowinsemi.com.cn/DS1103E.pdf)の Table 2-5（出力）と Table 2-6（入力） |
| KR260（Zynq UltraScale+） | [DS925 の「PL I/O Levels」](https://docs.amd.com/r/en-US/ds925-zynq-ultrascale-plus/PL-I/O-Levels)。HD バンクと HP バンクの表に分かれている |

**`timing:` の数値は、つなぐ部品のデータシートから取ります。** `min:` と `max:` は、クロックの後、データが届くまでの時間です。`setup:` と `hold:` は、
つなぐ部品が必要とする時間です。詳しくは、モジュール `EHLS.Wiring` の説明（英語）にあります。0.4.0 では、`timing:` が効くのは Tang Primer 25K だけです。
KR260 では、書いても Vivado に渡りません。`mix ehls.compile` が警告を出します。

`:bus` のピンは、`output(:bus_oe)` に 1 を出している間だけ出力になり、0 の間は入力になります。

## 名前の範囲

`endpoints` の名前は、パッケージごとに分かれています。CPU からレジスタを使うときは、パッケージの名前（[`gateware`](#items)）と、レジスタの名前の組で指します。
別のパッケージに同じ `power` があっても、`reg(:panel, :power)` と `reg(:fan, :power)` は別のレジスタです。

ただし、アプリケーションの 1 つのモジュールで `blocks: [Panel, Fan]` と並べると、両方の名前が同じ所に入ります。同じ名前があると、コンパイルが止まります。
そのときは、モジュールを分けて、1 つずつ使ってください。ピンと `:wire` の名前は、パッケージの外からは見えないので、同じでもかまいません。

| 重なるもの | どうなるか |
|---|---|
| 2 つのパッケージの、シンク、ソース、レジスタ、ポートの名前 | 1 つのモジュールで両方を使うと、コンパイルが止まる。モジュールを分ければ使える |
| 2 つのパッケージの `gateware` | コンパイルが止まる。パッケージごとに違う名前にする |
| 同じパッケージを `blocks:` に 2 回 | コンパイルが止まる。回路は、パッケージごとに 1 つ |
| 2 つのパッケージの、ピンの番号（`"j5:1"`） | `mix ehls.compile` が止まり、ピンとパッケージの名前を示す |

## ほかの文書にあるもの

- [CPU との共有メモリ](circuit_examples.ja.md#shared-memory)、[外部クロックとタイミング制約](circuit_examples.ja.md#cdc-board)、[Verilog モジュール](circuit_examples.ja.md#verilog)の例。
- モジュール `EHLS.Blocks` の説明（英語）: すべての指定と細かい決まり。

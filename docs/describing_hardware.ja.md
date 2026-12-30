# ハードウェアを記述する Elixir

[English](describing_hardware.md) | 日本語

ピン、クロック、Verilog の部品を表す、特別な書き方を説明します。特別な書き方ですが、これも Elixir のプログラムです。GPIO や USB のような部品を
自分で作るときに使います。

先に [Elixir の記述とハードウェア](elixir_to_hardware.ja.md)を読んでください。用意された部品を使うだけなら、この文書は読まなくてもかまいません。

書き方がわかったら、[回路でよく出てくるもの](circuit_examples.ja.md)の例から、作りたいものに近いものを探してください。

## 1. サイクル単位のタイミング制御

普通の `definstance` は、「値が来たら計算する」という書き方です。値がいつ来るか、いつ計算が終わるかは書きません。

ところが、部品とつなぐピンには、いつ信号を変えるかまで決まっているものがあります。たとえば SPI は、3 本の配線で 1 ビットずつ送る方法で、
配線を変える順番が決まっています（[例](circuit_examples.ja.md#waveform)）。

この文書の書き方では、「いつ、どのピンを、どう変えるか」を Elixir の関数で書きます。

## 2. 入出力ピン

ボタンを押している間だけ LED を光らせる回路です。

```elixir
defmodule Light do
  use EHLS, blocks: [{EHLS.GPIO, in: [button: "j5:0"], out: [led: "j5:1"]}]

  definstance light, on: :fpga do
    input(:button) |> output(:led)
  end
end
```

`blocks:` で、使うピンに名前を付けます。`"j5:0"` は、ボードの J5 コネクタの 0 番のピンです。ピンの書き方は、ボードごとに違います。

`input(:button)` はボタンの信号、`output(:led)` は LED への出力です。間を `|>` でつなぐと、2 つのピンが配線でつながります。CPU は何もしません。

ここでの `|>` は、値を 1 つずつ送るのではなく、配線です。`input(:button)` は、いつでも今の信号を表します。このように、いつでも今の値が
読めるものを、この文書では**値**と呼びます（FPGA の用語では、レベル信号）。

ピンを使う `definstance` には、`on: :fpga` と書きます。`light` のように引数がないものには、`@spec` を書きません
（[決まり](syntax_and_rules.ja.md#definstance-の構文)）。

## 3. クロックとレジスタ

**クロック**は、一定の間隔で来る合図です。FPGA の回路は、この合図に合わせて動きます。ボードのクロックが 50 MHz なら、合図は 1 秒に
5,000 万回来ます。

<a id="blink"></a>

ボタンを押している間、LED を点滅させる回路です。

```elixir
@spec blink(u1, u24) :: {[u1], u24}
def blink(on, count) do
  led = if on == 1, do: count >>> 23, else: 0
  {[led], count + 1 &&& 0xFFFFFF}
end

definstance blinker, on: :fpga do
  input(:button) |> sync(:sys) |> transform(0, &blink/2) |> output(:led)
end
```

`blink` は、「今のボタン」と「今の状態」を受け取り、`{[LED に出す値], 次の状態}` を返します。前の文書の `transform` と同じ形です。違うのは、
いつ動くかです。

| 書き方 | 関数が動くとき |
|---|---|
| ストリームの `transform` | 値が来るたび |
| ピンの信号の `transform` | クロックが来るたび |

ピンにはいつも値が出ているので、クロックごとの `transform` の関数は、必ず値を 1 つ返します。`[]` は返せません。

`count` は、クロックのたびに 1 増えます。24 ビットのいちばん上のビット（`count >>> 23`）を LED に出すと、50 MHz では約 0.3 秒ごとに
1 回点滅します。

クロックのたびに値があるこの信号を、**クロック同期信号**と呼びます。`count` のような状態は、レジスタ（フリップフロップ）に入ります。`:sys` は、ボードの基本のクロックの名前です。

<a id="sync"></a>

## 4. シンクロナイザー

ボタンが押されるのは、クロックとは関係のない瞬間です（**非同期信号**）。ちょうど合図のときに信号が変わると、回路は 0 とも 1 とも決められない
ことがあり、おかしな動きになります（**メタスタビリティ**）。

外から来る信号は、`sync(:sys)` を通してから使ってください。クロックに合わせて変わる信号になります（**同期信号**）。

```elixir
input(:button) |> sync(:sys) |> transform(0, &blink/2) |> output(:led)
```

`sync(:sys)` は、信号を 2 回続けてクロックで取り込み、落ち着いてから後ろに渡します。その分、信号は 2 クロックほど遅れます。これは、
フリップフロップを 2 段つないだ**シンクロナイザー**（同期化回路）です。

`sync` が使えるのは、1 ビットの信号だけです。何ビットかをまとめて渡す方法は、[クロックドメインクロッシング（CDC）](circuit_examples.ja.md#domains)にあります。

2 章のように、信号をそのままピンに出すだけなら、`sync` は要りません。

ボタンには、もう 1 つ注意があります。押した瞬間に、信号が細かく揺れます。押したことを 1 回ずつ取り出す書き方は、
[チャタリング除去とエッジ検出](circuit_examples.ja.md#edge)にあります。

<a id="clocked"></a>

## 5. クロック同期回路

`transform(状態の初期値, &step/2, initial: 出力の初期値)` は、クロックのたびに `step` を 1 回計算し、出力と次の状態をレジスタに入れます。
出力の初期値を書かないと、0 になります。

出力もレジスタに入るので、入力の変化は、次のクロックで出力に現れます。同じクロックのうちに応えたいときは、[組み合わせ出力](circuit_examples.ja.md#comb)を使います。

最後に、次の指定を付けられます。要るときだけ書きます。

| 指定 | 意味 |
|---|---|
| `initial: 0` | 出力の初期値 |
| `output: :comb` | 出力をレジスタに入れず、同じクロックで出す（[例](circuit_examples.ja.md#comb)） |
| `reset: false` | リセットしても、状態を残す |

<a id="pins"></a>

### 複数のピンとレジスタ

ピンの信号は、いくつかまとめて 1 つの値にできます。レジスタを置くと、クロックごとに取り込んだ値になります。

```elixir
defmodule Buttons do
  use EHLS, blocks: [{EHLS.GPIO, in: [a: "j5:0", b: "j5:1"], out: [x: "j5:2", y: "j5:3"]}]

  definstance both, on: :fpga do
    input([:a, :b]) |> reg(:sys, initial: 0) |> output([:x, :y])
  end
end
```

`input([:a, :b])` は、`:a` を下のビットにした `u2` です。`output([:x, :y])` は、同じ順番でピンに分けます。

| 書き方 | 働き |
|---|---|
| `reg(:sys, initial: 0)` | クロックのたびに値を取り込むレジスタ |
| `sync(:sys)` | 1 ビットの非同期信号を同期信号にする（[4 章](#sync)） |
| `ticks(100) \|> sample(信号)` | 1 秒に 100 回だけ取り込み、次まで保つ |
| `groups: [bus: [:a, :b]]` | `EHLS.GPIO` の設定で、まとめたピンに名前を付ける。`input(:bus)` と書ける |

レジスタを置かずにつなぐと、組み合わせ回路になります。間には、普通の関数も置けます。

### リセットと初期値

- リセットの間、状態は初期値に戻ります。
- `sync` や `sample` の信号は、リセットの後、値が取り込まれるまで使えません。それまで、`transform` の出力は `initial:` の値です。
- リセットしても状態を残したいときは、`reset: false` を付けます。初期値は、電源を入れたときだけ使います。

リセットの細かい決まりと、コンパイラがレジスタを減らすしくみは、モジュール `EHLS.Wiring` の説明（英語）にあります。

<a id="fpga-connections"></a>

## 6. 信号の種類とハンドシェイク

FPGA の中の信号には、4 つの種類があります。種類を変えるときは、`to_` で始まる関数を使います。

| 種類 | 値があるとき | 受け取る側が待たせられるか | 変える関数 |
|---|---|---|---|
| 値 | いつでも、今の値が読める | できない | `to_value` |
| クロック同期信号 | クロックのたび | できない | `to_clocked` |
| イベント | 何かが起きたクロックだけ | できない | `to_event` |
| ストリーム | 渡す側と受け取る側の両方がそろったとき | できる | `to_stream` |

ストリームの「両方がそろったとき」は、渡す側の `valid` と受け取る側の `ready` という 2 本の信号で決まります（**valid/ready ハンドシェイク**）。

<a id="convert"></a>

### 信号の変換

| 変換 | 書き方 |
|---|---|
| ストリーム → クロック同期信号 | `to_clocked(:sys, type: :u8, initial: 0)` |
| 同期した値 → クロック同期信号 | `to_clocked(:sys)` |
| ストリーム → レベル信号（最後の値を保つ） | `to_value(type: :u8, initial: 0)` |
| ストリーム → イベント | `to_event(on: :accept, type: :u8)` |
| 同期信号 → イベント（エッジ検出） | `to_event(on: :rising)`、`:falling`、`:change` |
| イベント → クロック同期信号（`{valid, 値}`） | `to_clocked(:sys, initial: 0)` |
| イベント → レベル信号（最後の値を保つ） | `to_value(initial: 0)` |
| イベント → ストリーム（FIFO に入れる） | `to_stream(buffer: 16, overflow: :drop)` |

FIFO がいっぱいのときに来たイベントは、失われます。

<a id="stream-acceptance"></a>

### ハンドシェイク成立の検出

ストリームを `to_clocked` に通すと、値を受け取ったクロックだけ 1 になる信号が、値の隣に付きます（`{valid, 値}`）。次の値が来るまで、LED に最後の
値を出す例です。

```elixir
@spec step({u1, u2}, u2) :: {[u2], u2}
def step({valid, new}, held) do
  next = if valid == 1, do: new, else: held
  {[next], next}
end

definstance counter, on: :fpga do
  ticks(1000)                                            # 1 ミリ秒ごとに、0, 1, 2, 3, … と出す
  |> map(&low_bits/1)                                    # u32 の下の 2 ビット
  |> to_clocked(:sys, type: :u2, initial: 0)
  |> transform(0, &step/2)
  |> output(:leds)
end
```

**待たせられないものに、速すぎる値を渡さないでください。** 前の値の処理が終わる前に来た値は、
失われます。たとえば、1 つの値の処理に 16 クロックかかるなら、値の間隔は 16 クロックより長くします。

<a id="package"></a>

## 7. ブロックパッケージ

`i2s_out()` や `usb_bulk_in()` は、この文書の書き方で作った部品を、名前で使えるようにしたものです。そのまとまりを
**ブロックパッケージ**と呼びます。

例として、アプリケーションが送った値で LED を点ける部品を、`lamp()` と書けるようにします。1 を送ると点き、0 を送ると消えます。

```
アプリケーション ──( lamp )──▶ [ 回路 ] ──( led )──▶ ピン j5:1
```

**1. つながる所を決めます。** 回路が外とつながる所を、**エンドポイント**と呼びます。パッケージ（モジュール `Panel`）の `endpoints` に、名前を付けて並べます。

```elixir
def endpoints(_options) do
  %{lamp: {:sink, :u1},              # アプリケーションから、1 ビットの値を受け取る
    led: {:pins, :out, "j5:1"}}      # ピンに出す
end
```

つながる相手は、アプリケーションとピンのほかに、CPU、パッケージの中の別の回路があります。

**2. 回路を書きます。** 付けた名前を、`input` と `output` で使います。

```elixir
defmodule Panel.Circuits do
  use EHLS, blocks: [Panel]

  definstance light, on: :fpga do
    input(:lamp)              # 値が 1 つ届くたびに、1 回だけ来る
    |> to_value(initial: 0)   # 最後に届いた値を保つ
    |> output(:led)
  end
end
```

`light` には引数がないので、`@spec` は書きません。`lamp` と `led` の型は、`endpoints` に書いてあります。

**3. アプリケーションから使います。** `blocks: [Panel]` と書くと、`endpoints` の `lamp` が、パイプで使える部品 `lamp` になります。受け取るのは、`{:sink, :u1}` の型の値のストリーム（`stream(u1)`）です。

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
```

アプリケーションの `xs` は、**ストリーム**です。送ったときだけ、値が流れます。回路の `input(:lamp)` にも、値が届いたときだけ来ます（**イベント**）。
LED は、値が来ていない間も光らせたいので、`to_value` で最後の値を保ちます。

`initial: 0` は、**初期値**です。まだ何も届いていない間の値で、0 が 1 回送られるのではありません。

| いつ | LED |
|---|---|
| まだ何も届いていないとき | 初期値の 0 なので、消えている（`initial: 1` と書けば、点いている） |
| `switch([1])` の値が届いた後 | 点く。次の値が届くまで、点いたまま |
| `switch([0])` の値が届いた後 | 消える |

パッケージの全体、`endpoints` に書けるもの、CPU からの使い方は、
[ブロックパッケージの作り方](block_packages.ja.md)にあります。

## 次に読むもの

- [回路でよく出てくるもの](circuit_examples.ja.md): ROM、RAM、別のクロックとの受け渡しなどの例。
- [ブロックパッケージの作り方](block_packages.ja.md): 作った部品を、名前で使えるようにする。
- モジュール `EHLS.Wiring` と `EHLS.Blocks` の説明（英語）: まれな指定と細かい決まり。

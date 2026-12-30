# 回路でよく出てくるもの

[English](circuit_examples.md) | 日本語

FPGA の回路でよく使う形を、短い例で示します。作りたいものに近い例から見てください。

ピン、クロック、信号の種類の書き方は、[ハードウェアを記述する Elixir](describing_hardware.ja.md)で説明しています。例に要る、ほかの指定は、それぞれの例で説明します。

| 作りたいもの | 例 |
|---|---|
| LED を点滅させる | [クロックとレジスタ](describing_hardware.ja.md#blink) |
| LED の明るさを変える（PWM） | [PWM（明るさの調整）](#pwm) |
| 最後に届いた値を保つ | [ハンドシェイク成立の検出](describing_hardware.ja.md#stream-acceptance) |
| ボタンが押されたことを知る | [チャタリング除去とエッジ検出](#edge) |
| 入力にすぐ応える | [組み合わせ出力（Mealy 型）](#comb) |
| 決まった順番でピンを動かす | [出力波形の生成（シーケンサー）](#waveform) |
| 番号から答えを引く | [ルックアップテーブル（ROM）](#memories) |
| 画像などの大きなデータを持つ | [ブロック ROM](#block-rom) |
| 動いている間に来たデータをためる | [RAM](#ram) |
| 少し前の値を使う（ディレーライン） | [RAM](#ram) |
| CPU とデータをまとめて受け渡す | [CPU との共有メモリ](#shared-memory) |
| 別のクロックで動く部品とつなぐ | [クロックドメインクロッシング（CDC）](#domains) |
| クロックと一緒に来るデータを取り込む | [外部クロックとタイミング制約](#cdc-board) |
| Verilog で書いた部品を使う（PLL など） | [Verilog モジュール](#verilog) |

まれな指定と細かい決まりは、モジュール `EHLS.Wiring` の説明（英語）にまとめてあります。

<a id="pwm"></a>

## PWM（明るさの調整）

LED を速く点滅させ、点いている時間の割合で明るさを変えます。だんだん明るくすることを繰り返す例です。

```elixir
defmodule Fade do
  use EHLS, blocks: [{EHLS.GPIO, out: [led: "j5:1"]}]

  @spec low8(u32) :: u8
  def low8(n), do: n &&& 0xFF

  @spec pwm(u8, u8) :: {[u1], u8}
  def pwm(level, count) do                # level は明るさ、count はカウンター
    led = if count < level, do: 1, else: 0
    {[led], count + 1 &&& 0xFF}
  end

  definstance fade, on: :fpga do
    ticks(100)                           # 1 秒に 100 回（10 ミリ秒ごと）、0, 1, 2, 3, … と出す
    |> map(&low8/1)                      # 下の 8 ビットだけにする。0 から 255 を繰り返す明るさになる
    |> to_value(type: :u8, initial: 0)   # 次の明るさが来るまで、今の明るさを出し続ける
    |> to_clocked(:sys)                  # クロックごとに pwm へ渡す
    |> transform(0, &pwm/2)              # 明るさとカウンターを比べて、1 か 0 にする
    |> output(:led)                      # LED のピンに出す
  end
end
```

2 つの繰り返しが、別の速さで動いています。

| 繰り返し | 1 周の長さ | 働き |
|---|---|---|
| `count`: 0 から 255 | 256 クロック。50 MHz なら約 5 マイクロ秒 | PWM の 1 周期。`count` が `level` より小さい間だけ点く |
| `level`: 0 から 255 | 10 ミリ秒 × 256 = 約 2.6 秒 | だんだん明るくなり、また暗い所から始まる |

`level` が 64 なら、256 クロックのうち 64 クロックの間、点きます。点滅が速いので、目には、暗めに点き続けているように見えます。

<a id="edge"></a>

## チャタリング除去とエッジ検出

ボタンが押されたことを、CPU のプロセスに知らせる例です。押した瞬間に信号が細かく揺れるので（**チャタリング**）、1 秒に 100 回だけ読みます。

```elixir
definstance presses, on: :fpga do
  # ticks(100) は 10 ミリ秒ごとの合図。そのたびにボタンの信号を読み、次まで保つ
  button = ticks(100) |> sample(input(:button) |> sync(:sys))

  button
  |> to_event(on: :rising)
  |> to_stream(buffer: 16, overflow: :drop)
  |> EHLS.PubSub.broadcast(:pressed)
end
```

`to_event(on: :rising)` は、信号が 0 から 1 に変わったことを取り出します（**エッジ検出**）。`to_stream` は、それをためて（**FIFO**）、ストリームとして
渡します。

<a id="comb"></a>

## 組み合わせ出力（Mealy 型）

`transform` の出力は、ふつうは次のクロックで変わります。同じクロックのうちに応えたいときは、`output: :comb` を付けます。

停止ボタンを押したら、すぐに出力を止める例です。

```elixir
@spec step({u1, u1}, u1) :: {[u1], u1}
def step({request, stop}, on) do
  drive = if stop == 1, do: 0, else: on
  {[drive], if(stop == 1, do: 0, else: request ||| on)}
end

definstance valve, on: :fpga do
  {input(:request) |> sync(:sys), input(:stop) |> sync(:sys)}
  |> transform(0, &step/2, output: :comb)
  |> output(:drive)
end
```

`{a, b}` と書くと、2 つの信号をまとめて 1 つの関数に渡せます。

<a id="waveform"></a>

## 出力波形の生成（シーケンサー）

決まった順番でピンを変えるには、「あと何クロック残っているか」を状態に持ち、クロックごとに 1 つ減らします。ピンに出す値は、残りの数から決めます。

作る順番は、次の 3 つです。

1. 出したい波形を、クロックごとに書き出す。
2. 状態を決める。残りのクロックの数と、まだ出していないデータです。
3. 今の状態から「ピンに出す値」と「次の状態」を返す関数を書く。

例として、SPI で 1 バイト送る回路を書いてみます。まず、出したい波形です。SPI では、3 本の配線を次のように動かします。

| ピン | 役割 |
|---|---|
| `cs_n` | 送っている間だけ 0 にする |
| `sck` | 0 から 1 に変えたときに、相手が 1 ビット読む |
| `mosi` | 送るビット。上のビットから順に出す |

`0xA6`（2 進数で `10100110`）を送るときの動きです。1 文字が、クロック 1 回分です。

```
cs_n  1000000000000000011
sck   0010101010101010100
mosi  0110011000011110000
```

`sck` が 0 から 1 に変わる所の `mosi` を読むと、`10100110` になっています。1 ビットに 2 クロック使うので、8 ビットでは 16 クロックです。

状態は、「残りのクロックの数」と「まだ送っていないビット」です。関数は、次のようになります。

```elixir
defmodule SPI do
  use EHLS,
    blocks: [{EHLS.GPIO, out: [cs_n: "j5:1", sck: "j5:2", mosi: "j5:3"]}]

  # 引数は {値が来たか, 値}、状態は {残りのクロックの数, 送るビット}
  @spec step({u1, u8}, {u5, u8}) :: {[{u1, u1, u1}], {u5, u8}}
  def step({1, byte}, {0, _}), do: {[{1, 0, 0}], {16, byte}}   # 値が来た。送り始める
  def step(_, {0, byte}), do: {[{1, 0, 0}], {0, byte}}         # 休み

  def step(_, {left, byte}) do                               # 送っている間
    sck = left &&& 1
    mosi = byte >>> 7
    next = if sck == 1, do: byte <<< 1 &&& 0xFF, else: byte
    {[{0, sck, mosi}], {left - 1, next}}
  end

  @spec low8(u32) :: u8
  def low8(n), do: n &&& 0xFF

  definstance sender, on: :fpga do
    ticks(1000)                              # 1 ミリ秒ごとに、0, 1, 2, 3, … と出す
    |> map(&low8/1)                          # 送る 1 バイト。0 から 255 を繰り返す
    |> to_clocked(:sys, type: :u8, initial: 0)
    |> transform({0, 0}, &step/2, initial: {1, 0, 0})
    |> output([:cs_n, :sck, :mosi])
  end
end
```

残りの数が偶数なら `sck` は 0、奇数なら 1 です。1 にした後で、送るビットを 1 つずらします。

`step` は普通の Elixir の関数なので、CPU で動かして確かめられます。上の波形も、`Enum.map_reduce` で `step` を順に呼んで出したものです。

`step` は、送っている間に来た値を捨てます。`ticks(1000)` は 1 秒に 1,000 回で、1 バイト送るのにかかる 16 クロックよりずっと遅いので、間に合います。

ほかの波形も、同じ形で書けます。たとえば UART の送信なら、ピンは 1 本になり、1 ビットに使うクロックの数が変わります。

パッケージにするときは、[ブロックパッケージの作り方](block_packages.ja.md)の例と同じくシンクを作り、`ticks` から `to_clocked` までを次のように変えます。値が 1 つ
届くたびに、1 バイト送ります。送っている間に次の値が届くと、その値は失われるので、間を空けて送ってください。

```elixir
input(:spi_out) |> to_clocked(:sys, initial: 0)
```

<a id="memories"></a>

## ルックアップテーブル（ROM）

先に用意した値を、番号で取り出します。計算の代わりに、答えを全部並べておく方法です。計算すると回路が大きくなるものや、文字や画像のように
式で書けないものに使います。

数字を 7 本の棒で表示する LED（7 セグメント LED）の例です。数字ごとに、どの棒を光らせるかを並べておきます。

```elixir
# 光らせる棒。10 から 15 は、何も光らせない
@digits [0x3F, 0x06, 0x5B, 0x4F, 0x66, 0x6D, 0x7D, 0x07, 0x7F, 0x6F, 0, 0, 0, 0, 0, 0]

@spec segments(u4) :: u7
def segments(n), do: Enum.at(@digits, n)

segments(1)                             # 0x06。右の 2 本
```

並べた値は、回路を作るときに決まり、動いている間は変わりません。`u4` の番号は 0 から 15 なので、
16 個並べます。足りないと、最後より後の番号が、Elixir では `nil` になり、回路では別の値になります。

<a id="block-rom"></a>

## ブロック ROM

画像のように大きなデータも、同じ書き方です。小さな表は論理回路に、大きな表は FPGA の中の専用のメモリ（**ブロック RAM**）に、コンパイラが置きます。

```elixir
@art_file Path.expand("../priv/panel_art.mem", __DIR__)
@external_resource @art_file
@art EHLS.Data.read!(@art_file, width: 32, depth: 600)

@spec draw(u1, u10) :: {[u32], u10}
# pos 番目の値を出し、次の番号へ進む
def draw(_, pos), do: {[Enum.at(@art, pos)], if(pos == 599, do: 0, else: pos + 1)}

definstance panel, on: :fpga do
  input(:tick)
  |> sync(:sys)
  |> transform(0, &draw/2)     # 0 は状態の初期値
  |> output(:word)
end
```

`EHLS.Data.read!` は、16 進数を並べたファイルを、コンパイルのときに読みます。`Path.expand(..., __DIR__)` は、このソースファイルから見た
ファイルの場所です。`"priv/panel_art.mem"` とだけ書くと、ボードのビルドではファイルが見つからないことがあります。

**大きな表の番号には、状態をそのまま使ってください。** `Enum.at(@art, pos + 1)` のように、その場で計算した番号で読むと、ブロック RAM に置けず、
大きな論理回路になります。計算した番号は状態に入れ、次のクロックで読みます。

<a id="ram"></a>

## RAM

回路が動いている間に値を書き、後で番号で読みます。ROM の値は決まったままですが、RAM の値は書き換えられます。届いたデータを、使うまで
ためておくときなどに使います。

RAM は、状態の中のタプルとして書きます。

| すること | 書き方 |
|---|---|
| 1,024 個の値を持つ | 型は `tuple(u1, 1024)`、初期値は `Tuple.duplicate(0, 1024)` |
| `pos` 番目を読む | `elem(buf, pos)` |
| `pos` 番目に書く | `put_elem(buf, pos, x)`。結果を次の状態にする |

例として、**ディレーライン**を書いてみます。決まったクロック数だけ前に入った値を出す回路です。たとえば、音にエコーを付けるときは、少し前の音を
取り出して、今の音に足します。

1,024 クロック前に入った値を出します。直近の 1,024 個の値を `buf` に入れておきます。`pos` は、次に書く場所です。そこには、書き換える前なら、
1,024 クロック前の値が入っています。

```elixir
@spec delay(u1, {u10, tuple(u1, 1024)}) :: {[u1], {u10, tuple(u1, 1024)}}
def delay(x, {pos, buf}) do
  old = elem(buf, pos)                 # 1,024 クロック前に入った値を読む
  buf2 = put_elem(buf, pos, x)         # 同じ場所に、今の値を書く
  {[old], {pos + 1 &&& 1023, buf2}}
end

definstance late, on: :fpga do
  input(:d)
  |> sync(:sys)
  |> transform({0, Tuple.duplicate(0, 1024)}, &delay/2, reset: false)
  |> output(:q)
end
```

小さいタプルはレジスタに、大きいタプルはブロック RAM に、コンパイラが置きます。どちらでも、出る値は同じです。

**大きいタプルを使うときは、`reset: false` を付けてください。** リセットしても、状態を残す指定です。ブロック RAM の中身は、リセットで消せません。
付けないと、リセットで初期値に戻せるように、全部がレジスタになり、回路が大きくなります。

大きいのにブロック RAM に置けないときは、`mix ehls.compile` が理由を表示します。置ける条件と、置き場所を手で決める方法は、モジュール `EHLS.Wiring` の説明
（英語）の「Memories (RAM)」にあります。

<a id="shared-memory"></a>

## CPU との共有メモリ

CPU と回路が、たくさんの値をメモリで受け渡す方法です。向きは、メモリごとにどちらか 1 つです。

> **廃止予定:** 回路の中で、`read(:samples, pos)` や `write(:record, ...)` のように、メモリを名前で 1 つずつ読み書きする書き方は、0.4.0 より後の版でなくします。
> 共有するメモリは、回路からも `Agent` を通して使う形にそろえます。新しい書き方は、まだ決まっていません。
> 0.4.0 では、この章の書き方で動きます。ただし、CPU からのアクセスと回路からのアクセスの調停はありません。
>
> [メモリの範囲の読み書き](syntax_and_rules.ja.md#memory-ranges)に使う `read(mem, 場所)` と `write(mem, 場所, リスト)` は、これからも使えます。

### CPU が書き、回路が読む

例として、CPU が作った波形 64 個を、回路が D/A 変換器（値を電圧に変える部品）に繰り返し出します。クロックごとに値を出すのは、CPU では間に合いません。
CPU は最初に 1 回だけ書き、後は回路が読み続けます。

```
CPU ──( samples に 64 個書く )──▶ [ メモリ ] ──▶ [ 回路 ] ──( dac )──▶ D/A 変換器
CPU ──( go に 1 を書く )───────────────────────▶ [ 回路 ]
```

**1. `endpoints` に、名前を書きます。**

```elixir
def endpoints(_options) do
  %{samples: {:memory, :w, :u8, 64},     # CPU が書くメモリ。u8 が 64 個
    go: {:register, :w, 1},              # CPU が 1 を書いている間、波形を出す
    dac: {:pins, :out, ["j5:0", "j5:1", "j5:2", "j5:3", "j5:4", "j5:5", "j5:6", "j5:7"]}}
end
```

**2. 回路で、メモリを読みます。** `read(名前, 番号)` と書きます。

```elixir
@spec count(u1, u6) :: {[u6], u6}
def count(_, pos), do: {[pos], pos + 1 &&& 63}     # 0 から 63 を繰り返す

@spec play({u1, u8}) :: u8
def play({go, x}), do: if(go == 1, do: x, else: 0)

definstance player, on: :fpga do
  go = input(:go) |> to_clocked(:sys)
  pos = go |> transform(0, &count/2)

  {go, read(:samples, pos)} |> play() |> output(:dac)
end
```

`read` の値は、番号を渡した次のクロックに出ます。

**3. CPU で、メモリに書きます。** ボードのメモリと同じく、`Agent` の中で使います（[メモリ](syntax_and_rules.ja.md#board-memory)）。`Wave` は、
このパッケージのモジュールです。

```elixir
Agent.start_link(fn -> EHLS.Memory.of(Wave, :samples) end, name: Samples)

wave = Enum.map(0..63, &(&1 * 4))                # 0, 4, 8, … 252

Wave.go(0)                                       # 回路を止める
Agent.update(Samples, fn mem ->
  EHLS.Memory.write(mem, [{0, 64}], [wave])      # 0 番から 64 個書く
  mem
end)
Wave.go(1)                                       # 回路が波形を出し始める
```

`Wave.go` は、レジスタ `go` に書く関数です。書き方は、[ブロックパッケージの作り方](block_packages.ja.md)の `Panel.power` と同じです。

**このメモリには、CPU からのアクセスと回路からのアクセスの調停がありません。** 同じ場所を同時に使うと、読んだ値は決まりません。そのため、回路を止める仕組みを
用意し、CPU から書くときは、回路を止めてから書いてください。この例では、`go` を 0 にしてから書き、書き終わってから 1 にしています。

`Agent` が順番に並べるのは、CPU からの読み書きだけです。パッケージの回路は `Agent` とは関係なく動き続けるので、`Agent` の中で書いても、回路は止まりません。

### 回路が書き、CPU が読む

例として、ピンの動きを 64 クロック分記録し、後で CPU が読みます。クロックごとの変化は、CPU が直接読むには速すぎます。

```
CPU ◀──( record から 64 個読む )── [ メモリ ] ◀── [ 回路 ] ◀──( probe )── ピン
CPU ──( start に 1 を書く )─────────────────────▶ [ 回路 ]
CPU ◀──( done を読む )─────────────────────────── [ 回路 ]
```

**1. `endpoints` に、名前を書きます。** 回路が書くメモリは、`:r`（CPU が読む）です。

```elixir
def endpoints(_options) do
  %{probe: {:pins, :in, "j5:0"},
    start: {:register, :w, 1},             # CPU が 1 を書くと、記録を始める
    done: {:register, :r, 1},              # 64 個書き終わると、1 になる
    record: {:memory, :r, :u8, 64}}        # CPU が読むメモリ
end
```

**2. 回路で、メモリに書きます。** `write(名前, 番号, 値, when: we)` と書きます。`we` が 1 のクロックだけ書きます。

```elixir
# 出力は {書く番号, 書くか, 終わったか}、状態は書いた個数
@spec count(u1, u7) :: {[{u6, u1, u1}], u7}
def count(0, _), do: {[{0, 0, 0}], 0}               # 始める前
def count(_, 64), do: {[{0, 0, 1}], 64}             # 64 個書いた。もう書かない
def count(_, n), do: {[{n &&& 63, 1, 0}], n + 1}    # n 番目に書く

# 出力から 1 つずつ取り出す
@spec at({u6, u1, u1}) :: u6
def at({at, _, _}), do: at
@spec we({u6, u1, u1}) :: u1
def we({_, we, _}), do: we
@spec done({u6, u1, u1}) :: u1
def done({_, _, done}), do: done

@spec byte(u1) :: u8
def byte(x), do: x

definstance recorder, on: :fpga do
  x = input(:probe) |> sync(:sys) |> to_clocked(:sys) |> byte()
  c = input(:start) |> to_clocked(:sys) |> transform(0, &count/2)

  write(:record, c |> at(), x, when: c |> we())
  c |> done() |> output(:done)
end
```

**3. CPU で、メモリを読みます。** `Recorder` は、このパッケージのモジュールです。

```elixir
Agent.start_link(fn -> EHLS.Memory.of(Recorder, :record) end, name: Record)

Recorder.start(1)                                # 記録を始める
Recorder.wait()                                  # 64 個書き終わるまで待つ
[values] = Agent.get(Record, &EHLS.Memory.read(&1, [{0, 64}]))
Recorder.start(0)                                # 次の記録に備えて、最初に戻す
```

`start`、`done`、`wait` は、`Recorder` に書く、レジスタを使う関数です。

```elixir
def start(value), do: :hw_kernels.runtime().reg_write(:hw_kernels.reg(:recorder, :start), value)
def done, do: :hw_kernels.runtime().reg_read(:hw_kernels.reg(:recorder, :done))
def wait, do: if(done() == 1, do: :ok, else: wait())
```

**この向きにも、調停はありません。** 回路が書いている場所を CPU が読むと、読んだ値は決まりません。そのため、書き終わったことを CPU に知らせ、CPU が読み終わるまで
次を書かない仕組みを、回路に用意してください。この例では、回路は 64 個書くと、書くのをやめて `done` を 1 にします。CPU は `done` が 1 になってから読み、
読み終わってから `start` を 0 に戻します。次に 1 を書くまで、回路は書きません。

<a id="domains"></a>

## クロックドメインクロッシング（CDC）

別のクロックで動く部品の信号は、[ボタンの信号](describing_hardware.ja.md#sync)と同じく、こちらのクロックとは関係なく変わります。そのまま使わず、`cdc` で渡します。1 つのクロックで
動く回路の範囲を、**クロックドメイン**と呼びます。

何を渡すかで、`mode:` を選びます。

| 渡すもの | 書き方 | 注意 |
|---|---|---|
| 1 ビットの信号 | `cdc(:sys, mode: :bit)` | 短すぎる変化は、見えないことがある |
| 何ビットかの値の、最新のもの | `cdc(:sys, mode: :snapshot)` | 途中の値は飛ばす |
| 1 つずつ数えるイベント | `cdc(:sys, mode: :fifo, buffer: 4, overflow: :drop)` | FIFO がいっぱいなら失われる |
| 同じ PLL から作ったクロックの間の値 | `cdc(:fast, mode: :related)` | クロックの宣言に `related:` が要る |

- 何ビットかの値に、`:bit` を 1 本ずつ使わないでください。ビットごとに届くクロックがずれて、存在しない値になることがあります。
- `:snapshot` と `:fifo` は、両方のクロックドメインにリセットがあるか、両方にないときだけ使えます。`:sys` にはリセットがあるので、相手にも
  `reset:` を付けます（[外部クロックとタイミング制約](#cdc-board)）。
- どちらかをリセットすると、渡している途中の値は失われます。

### タプルとクロックドメイン

`{a, b}` でまとめられるのは、同じクロックドメインの信号だけです。違うときは、先に `cdc` でそろえてください。決まった値は、`{a, 100 :: u8}` のように
型を付けて書きます。

<a id="cdc-board"></a>

## 外部クロックとタイミング制約

外から入るクロックを使うときは、そのピンと周期を書きます。周期がわからないと、FPGA のツールは、回路がクロックに間に合うかを確かめられません。

外付けの A/D 変換器が、10 MHz のクロックと一緒に 8 ビットのデータを送ってくる例です。

```elixir
def endpoints(_options) do
  %{adc_clk: {:clock, "j5:0", 100.0},                       # 10 MHz。周期は 100 ns
    adc_data: {:pins, :in, ["j5:1", "j5:2", "j5:3", "j5:4", "j5:5", "j5:6", "j5:7", "j6:0"],
               timing: [clock: :adc_clk, min: 5.0, max: 20.0]},
    samples: {:source, :u8, buffer: 64}}
end
```

`timing:` は、クロックの後、データが何 ns で届くかです。A/D 変換器のデータシートにある値を書きます。0.4.0 で `timing:` が効くのは、Tang Primer 25K だけです。KR260 では、`mix ehls.compile` が警告を出します。

```elixir
definstance capture, on: :fpga do
  clock_domain(:adc, clock: :adc_clk)

  input(:adc_data, clock: :adc)
  |> to_clocked(:adc)
  |> output(:samples, when: 1 :: u1)     # クロックのたびに渡す
end
```

`clock_domain` で、このクロックに `:adc` という名前を付けます。データは `:adc` のクロックで取り込み、ソースの `samples` に渡します。ボードの
クロックへの受け渡しは、ソースの中の FIFO がします。

ビルドの後、タイミングレポートで、間に合っていることを確かめてください。

| こんなとき | 書き方 |
|---|---|
| そのクロックで動く回路をリセットしたい | `clock_domain(:adc, clock: :adc_clk, reset: :adc_reset)`。1 の間、リセットする |
| パッケージではなく、`EHLS.GPIO` のピンからクロックを入れる | 周期は書けない。ボードのプロジェクトの SDC に、`create_clock` で書く |

クロックは、FPGA のクロック用のピンにつないでください。ボードの回路図で確かめられます。

<a id="verilog"></a>

## Verilog モジュール

PLL のように、FPGA のメーカーの部品を直接使うものは、Verilog で書いてパッケージに入れます。

```elixir
def endpoints(_options) do
  %{fast: {:clock, :module, 10.0}}       # このモジュールが出すクロック。周期は 10 ns
end

def verilog(_options) do
  %{pll: %{module: "my_pll",
           sources: [Path.expand("../gateware/my_pll.v", __DIR__)],
           ports: %{clk_in: {:in, {:clock, :board, 50_000_000}}, clk_out: {:out, :fast}},
           sdc: ["create_clock -name fast -period 10.0 [get_pins {{instance}/pll/CLKOUT0}]"]}}
end
```

`ports:` で、モジュールのポートをエンドポイントにつなぎます。`{:clock, :board, 50_000_000}` は、ボードの 50 MHz のクロックです。`sdc:` は、
モジュールが出すクロックのタイミング制約で、`{instance}` は、置かれたモジュールの名前に変わります。0.4.0 では、KR260 で書いても効かず、
`mix ehls.compile` が警告を出します。

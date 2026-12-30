# Elixir の記述とハードウェア

[English](elixir_to_hardware.md) | 日本語

Elixir で書いた関数を、FPGA の中の回路にできます。FPGA は、中の配線を組み替えて、好きな回路を作れる部品です。

この文書では、Elixir のどの書き方が、どんな回路になるかを順に説明します。Elixir が書ければ読めます。FPGA の知識は要りません。

自分で動かすには、[はじめに](getting_started.ja.md)を見てください。書いていて細かい決まりを調べたいときは、[書き方と決まり](syntax_and_rules.ja.md)があります。

| | 章 | 読むと、できること |
|---|---|---|
| **基本** | 1 から 8 | 関数とリストの計算を、FPGA で動かす |
| **応用** | 9 から 14 | ボタンやセンサーのように、止まらないデータを扱う |

計算を速くしたいだけなら、基本だけで足ります。

# 基本: 関数とリスト

## 1. 関数は、計算する回路になる

値段と個数から、合計の金額を求める関数です。

```elixir
@spec price(u16, u8) :: u24
def price(yen, count) do
  yen * count
end

price(120, 3)        # 360
```

普通の Elixir の関数です。`u16` や `u8` は、値を何ビットで表すかを決める型で、2 章で説明します。

この関数を回路にすると、次の形になります。

```
yen   ──┐
        ├──[ 掛け算 ]── 合計
count ──┘
```

CPU は、命令を 1 つずつ読んで計算します。回路に命令はありません。`yen` と `count` を入れると、掛け算の部品を通って、合計が出てきます。

ただし、関数を定義しただけでは、回路はできません。関数は設計図です。FPGA の中に実物の回路を作るには、`definstance` と書きます。

```elixir
@spec price_hw(u16, u8) :: u24
definstance price_hw(yen, count) do
  price(yen, count)
end

price_hw(120, 3)     # 360
```

呼び方も結果も、普通の関数と同じです。違うのは、計算する場所です。`price` は CPU が計算し、`price_hw` は FPGA の回路が計算します。

`price_hw` の回路は 1 つだけで、ずっと FPGA の中にあります。100 回呼んでも、同じ回路が 100 回使われます。この、FPGA に作った回路を
**インスタンス**と呼びます。`definstance` をもう 1 つ書けば、同じ関数の回路がもう 1 つできます。

FPGA がない所で `price_hw` を呼ぶと、Elixir のまま CPU が計算します。そのため、ボードがなくても `mix test` で確かめられます。

## 2. 型は、配線の本数になる

Elixir の整数は、いくらでも大きくなれます。回路の値は、決まった本数の配線で運ぶので、大きさに上限があります。その本数を `@spec` の型で決めます。

| 型 | 配線 | 入る値 |
|---|---|---|
| `u8` | 8 本 | 0 から 255 |
| `u16` | 16 本 | 0 から 65,535 |
| `s16` | 16 本 | -32,768 から 32,767 |

`u` は 0 以上の整数、`s` は負の数も入る整数です。数字は、1 から 64 まで選べます。

型は、入る値の最大に合わせて選びます。`price` の結果は、最大で 65,535 × 255 = 16,711,425 です。これには 24 本要るので、`u24` にしました。

足りない型を書くと、結果が変わる値が見つかった所で、回路を作る `mix ehls.compile` が止まります。型を広げてください。

## 3. `if` は、両方を計算して選ぶ回路になる

1,000 円を超えたら、100 円引く関数です。

```elixir
@spec discount(u24) :: u24
def discount(yen) do
  if yen > 1000, do: yen - 100, else: yen
end
```

CPU なら、条件を調べてから、どちらか片方だけを実行します。回路では、引き算と比較を同時に行い、最後にどちらかを選びます
（選ぶ部分は、FPGA の用語でマルチプレクサ）。

```
       ┌──[ 1000 より大きい？ ]──┐
yen ───┼──[ − 100 ]──────────[ 選ぶ ]── 結果
       └─────────────────────────┘
```

両方の計算の回路が、いつもそこにあります。`case` や、いくつもの節を持つ関数も同じです。

回路は、動き始めてから増やせません。そのため、大きさが前もって決まる書き方だけが、回路になります。

| 回路になる | 回路にならない |
|---|---|
| 整数の計算と比較、`if`、`case`、タプル | 割り算、小数 |
| 回数の決まったくり返し（`Enum.reduce(0..3, ...)` など） | 自分自身を呼ぶ関数 |
| 回路になる関数の呼び出し | 文字列、マップ、プロセス、メッセージ |

回路にならない書き方をすると、コンパイルが、ファイルと行を示して止まります。書けるものの一覧は、
[関数の構文](syntax_and_rules.ja.md#in-a-function)にあります。

<a id="lists"></a>

## 4. リストの値は、同じ回路を 1 つずつ通る

いくつもの値段に、3 章の割引をします。Elixir と同じく、`Enum.map` で書きます。

```elixir
@spec discounts(list(u24)) :: list(u24)
def discounts(prices) do
  Enum.map(prices, &discount/1)
end

discounts([1200, 800, 2000])            # [1100, 800, 1900]
```

`list(u24)` は、`u24` の値が並んだリストの型です。

CPU から渡したリストの値は、前から 1 つずつ回路に入ります。割引の回路は 1 つで、どの値も同じ回路を通ります。

```
2000, 800, 1200 ──[ discount ]── 1900, 800, 1100
```

リストが長くなっても、回路は大きくなりません。そのため、リストの長さに制限はありません。

FPGA に置くときは、次のように書きます。

```elixir
@spec discounts_hw(list(u24)) :: list(u24)
definstance discounts_hw(prices) do
  discounts(prices)
end

discounts_hw([1200, 800, 2000])         # [1100, 800, 1900]
```

関数と同じように、リストを 1 つ渡すと、結果のリストが返ります。型も、関数と同じく `@spec` に書きます。

<a id="remember"></a>

## 5. 覚えておく値は、レジスタに入る

合計は、`Enum.reduce` で求めます。

```elixir
@spec total(list(u24)) :: u32
def total(prices) do
  Enum.reduce(prices, 0, fn yen, sum -> sum + yen end)
end

@spec total_hw(list(u24)) :: u32
definstance total_hw(prices) do
  total(prices)
end

total([100, 200, 300])                  # 600
total_hw([100, 200, 300])               # 600
```

`sum` が、それまでの合計を覚えています。値が 1 つ来るたびに、関数が返した値が、次の `sum` になります。

| 来た値 | 今の `sum` | 次の `sum` |
|---|---|---|
| 100 | 0 | 100 |
| 200 | 100 | 300 |
| 300 | 300 | 600 |

回路では、`sum` は**レジスタ**に入ります。値を 1 つ覚えておく部品です。

```
          ┌──── 今の sum ────┐
          ↓                  │
値 ──[ 足し算 ]── 次の sum ──[ レジスタ ]── 合計
```

リストの最後の値を足し終わると、合計が出ます。次に呼ぶと、また 0 から始まります。

## 6. パイプは、流れ作業になる

割引をしてから、合計を求めます。

```elixir
@spec pay_hw(list(u24)) :: u32
definstance pay_hw(prices) do
  prices |> discounts() |> total()
end

pay_hw([1200, 800])                     # 1900
```

`|>` でつないだ関数は、それぞれが別の回路になり、並んで置かれます。

```
リスト ──[ discounts ]──[ total ]── 合計
```

工場の流れ作業と同じです（FPGA の用語では、パイプライン処理）。`total` が 1 つ目の値を足している間に、`discounts` は 2 つ目の値を計算します。割引が全部終わるのを待ちません。

| 順番 | `discounts` が計算する値 | `total` が足す値 |
|---|---|---|
| 1 | 1200 | |
| 2 | 800 | 1100 |
| 3 | | 800 |

関数を増やしても、値が進む速さは変わりません。たくさんのデータを FPGA が速く計算できるのは、このためです。

2 つのリストを一緒に使うときは、`Enum.zip_with` を使います。両方から 1 つずつ取ります。値段と個数から、割引した合計を求める例です。

```elixir
@spec amounts(list(u16), list(u8)) :: list(u24)
def amounts(prices, counts) do
  Enum.zip_with(prices, counts, &price/2)
end

@spec bill_hw(list(u16), list(u8)) :: u32
definstance bill_hw(prices, counts) do
  prices |> amounts(counts) |> discounts() |> total()
end

bill_hw([120, 500], [3, 4])             # 2260
```

```
prices ──┐
         ├──[ amounts ]──[ discounts ]──[ total ]── 合計
counts ──┘
```

## 7. 大きなデータは、`Agent` が持つメモリに置く

レジスタには、計算の途中の値や状態を置きます。写真や長い録音のような大きなデータは、ボードのメモリに置きます。

メモリは、CPU 側の Elixir の `Agent` が管理します。回路は、その `Agent` が持つメモリを受け取って、読み書きします。

**メモリの読み書きは、CPU でも回路でもできます。使う関数は、どちらも `EHLS.Memory.read` と `EHLS.Memory.write` です。** 普通のコードに書くと CPU が実行し、
`definstance` の中に書くと回路が実行します。

2 つの店の売上を、日ごとに足す例です。両方を見せるために、この例では、わざと CPU で初期値を書き、回路で更新しています。

```elixir
defmodule Sales do
  use EHLS

  @spec plus(u16, u16) :: u16
  def plus(x, y), do: x + y &&& 0xFFFF

  @spec sum(list(u16), list(u16)) :: list(u16)
  def sum(xs, ys), do: Enum.zip_with(xs, ys, &plus/2)

  @spec add(memory, stream({u32, u32}), stream({u32, u32}), stream({u32, u32})) :: :ok
  definstance add(mem, xs, ys, to) do
    sums = zip_with(EHLS.Memory.read(mem, xs), EHLS.Memory.read(mem, ys), &sum/2)
    EHLS.Memory.write(mem, to, sums)
  end
end
```

`EHLS.Memory.read` は、メモリから読んだリストを関数に渡します。`EHLS.Memory.write` は、関数が返したリストをメモリに書きます。`sum` のような、リストを受け取る関数も
回路になります（[リスト](syntax_and_rules.ja.md#lists)）。

```elixir
{:ok, _} = Agent.start_link(fn -> EHLS.Memory.new(:u16, 1_000_000) end, name: Data)

# メモリに初期値を設定（CPU で実行）
Agent.update(Data, fn mem ->
  EHLS.Memory.write(mem, [{0, 3}, {100, 3}], [[10, 20, 30], [1, 2, 3]])
  mem
end)

# メモリから読んで足し、結果をメモリに書く（回路で実行）
Agent.update(Data, fn mem ->
  Sales.add(mem, [{0, 3}], [{100, 3}], [{200, 3}])
  mem
end)

# 結果をメモリから読む（CPU で実行）
Agent.get(Data, &EHLS.Memory.read(&1, [{200, 3}]))     # [[11, 22, 33]]
```

最初の `EHLS.Memory.write` は、離れた 2 か所に、1 回でまとめて書きます。0〜2 番が 10, 20, 30 に、100〜102 番が 1, 2, 3 になります。

`definstance` の中では、`EHLS.Memory.` を省いて `read(mem, ...)`、`write(mem, ...)` と短く書けます。

`{100, 3}` は「100 番から 3 個」という場所で、型は `{u32, u32}` です。`EHLS.Memory.new(:u16, 1_000_000)` は、16 ビットの値を 1,000,000 個置けるメモリを作ります。

回路からメモリを使えるのは、今は KR260 だけです。決まりは[メモリ](syntax_and_rules.ja.md#board-memory)にあります。

## 8. シミュレーションで確かめて、FPGA で動かす

ここまでの関数を、1 つのモジュールにまとめます。

```elixir
defmodule Shop do
  use EHLS

  @spec price(u16, u8) :: u24
  def price(yen, count), do: yen * count

  @spec discount(u24) :: u24
  def discount(yen) do
    if yen > 1000, do: yen - 100, else: yen
  end

  @spec amounts(list(u16), list(u8)) :: list(u24)
  def amounts(prices, counts), do: Enum.zip_with(prices, counts, &price/2)

  @spec discounts(list(u24)) :: list(u24)
  def discounts(prices), do: Enum.map(prices, &discount/1)

  @spec total(list(u24)) :: u32
  def total(prices), do: Enum.reduce(prices, 0, fn yen, sum -> sum + yen end)

  @spec bill_hw(list(u16), list(u8)) :: u32
  definstance bill_hw(prices, counts) do
    prices |> amounts(counts) |> discounts() |> total()
  end
end
```

動かすまでの手順は、3 つです。

1. **CPU で、Elixir として動かす。** ボードがなくても、`bill_hw([120, 500], [3, 4])` を `iex` や `mix test` で呼べます。
2. **回路が関数と同じ結果になるか、シミュレーションで確かめる。** `mix ehls.sim lib/shop.ex` が、回路の記述を生成し、関数の結果と比べます。
3. **ボードに送る。** ボードで同じように `bill_hw` を呼ぶと、今度は FPGA の回路が計算します。

道具のそろえ方と、ボードごとのコマンドは、[はじめに](getting_started.ja.md)にあります。

基本はここまでです。リストのほかの書き方は、[リスト](syntax_and_rules.ja.md#lists)にあります。

# 応用: 止まらないデータ

ここまでは、CPU がリストを渡し、最後まで計算した結果を受け取りました。ボタンやセンサーのデータには、最後がありません。このような、終わりのない値の
並びを**ストリーム**と呼びます。

リストを受け取るか、ストリームを受け取るかは、`definstance` の `@spec` に書く型で決まります。

| | リスト | ストリーム |
|---|---|---|
| 引数の型 | `list(u24)` | `stream(u24)` |
| 例 | `total_hw(prices)` | `sales(prices)` |
| `[100, 200, 300]` を渡すと | 1 つのリストとして計算する | 値が 3 つ、順に来たものとして計算する |
| 合計の結果 | `600`（最後に 1 つ） | `[100, 300, 600]`（値が来るたびに 1 つ） |
| 次に呼ぶと | 最初から計算する | 前の続きから計算する |

`sales` は、10 章で作ります。

<a id="streams"></a>

## 9. ボタンやスピーカーは、パイプの始まりと終わりになる

パイプの始まりや終わりには、FPGA につながった部品を書けます。

```elixir
definstance radio do
  usb_bulk_in() |> map(&demod/1) |> i2s_out()
end
```

`map` は、来た値を 1 つずつ関数に渡します。Elixir の `Stream.map` と同じです。

USB の受信機から来たデータを計算し、スピーカーに出す例です。データは CPU を通りません。計算は、すべて回路の中で進みます。

| 書き方 | 部品 |
|---|---|
| `ticks(1000)` | 1 秒に 1,000 回、値を出す |
| `changes(:button, :rising)` | ボタンが押されるたびに、値を出す |
| `usb_bulk_in()` | USB から来たデータを出す |
| `pin_out(:led)` | LED などのピンに出す |
| `i2s_out()` | スピーカーなどに音を出す |

使える部品は、ボードとパッケージで決まります。新しい部品も Elixir で作れます。作り方は
[ハードウェアを記述する Elixir](describing_hardware.ja.md)にあります。

<a id="each-value"></a>

## 10. 最後がないデータでは、値が来るたびに答える

`Enum.reduce` は、リストの最後で答えを 1 つ出します。最後がないデータでは、いつまでも答えが出ません。そこで、`transform` を使い、値が来るたびに
答えを出します。

品物が 1 つ売れるたびに、そこまでの売上を出す例です。

```elixir
@spec running(u24, u24) :: {[u24], u24}
def running(yen, sum) do
  next = sum + yen &&& 0xFFFFFF
  {[next], next}                     # {[結果], 次の状態}
end

@spec sales(stream(u24)) :: stream(u24)
definstance sales(prices) do
  prices |> transform(0, &running/2)   # 0 は状態の初期値
end

sales([100, 200, 300])               # [100, 300, 600]
```

関数が受け取るものは、`reduce` と同じです。`reduce` の `sum` のように覚えておく値を、**状態**と呼びます。違うのは、次の状態のほかに、外に出す
結果も返すことです。

| | 関数が返すもの | 答えが出るとき |
|---|---|---|
| `Enum.reduce` | 次の状態 | リストの最後 |
| `transform` | `{[結果], 次の状態}` | 値が来るたび |

`{[結果], 次の状態}` は、`Stream.transform/3` に渡す関数と同じ形です。リストの中の値が、出力のストリームに流れます。

`sales([100, 200, 300])` のように値を並べて渡すと、値が 1 つずつ来たものとして計算します。部品がなくても、動きを試せます。

状態は、呼び出しが終わっても残ります。続けて `sales([50])` を呼ぶと、結果は `[50]` ではなく `[650]` です。`sales(:start)` と呼ぶと、初期値に
戻ります。

`&&& 0xFFFFFF` は、合計が 24 ビットを超えたら 0 に戻って数え続ける、という意味です。止まらないデータの合計は、いつか型を超えるので、
そのときの動きを書いておきます。

## 11. 同じ値を 2 か所で使うと、配線が分かれる

ストリームに付けた名前を 2 回使うと、配線が 2 つに分かれ、同じ値が両方へ届きます。

```elixir
@spec watch(stream(u24)) :: stream(u24)
definstance watch(prices) do
  prices |> transform(0, &running/2) |> hold(:total)   # そこまでの売上を保つ
  prices |> map(&discount/1)                           # 割引した値段を返す
end

watch([120, 1900])                   # [120, 1800]
watch(:value, :total)                # 2020
```

```
           ┌──[ running ]──[ hold ]
prices ────┤
           └──[ discount ]── 結果
```

`hold` は、最後に来た値を保つ部品です。CPU は、その値をいつでも読めます。`definstance` の最後の行の値が、呼び出しの結果になります。

`definstance` の中で、ほかのインスタンスを呼ぶこともできます。回路は増えません。1 つだけあるその回路に、配線がつながります。

## 12. 遅い関数があると、手前が待つ

Elixir のプロセスでは、受け取る側が遅いと、メールボックスに値がたまっていきます。回路の関数の間には、値を数個しか置けません。いっぱいになると、
手前の関数が止まって待ちます（FPGA の用語では、valid/ready ハンドシェイクによるバックプレッシャー）。

```
[ 速い ]──（いっぱい）──[ 遅い ]
  待つ
```

- **いちばん遅い関数が、全体の速さを決めます。** 速くしたいときは、その関数を直します。
- **待っている間は、値は失われません。** CPU から渡したリストも、全部が順に処理されます。
- **外から来るデータは、失われることがあります。** ラジオの受信機のように、待たせてもデータを出し続けるものがあるからです。待っている間の
  データはバッファにためますが、ためられる量を超えると、あふれた分が失われます。その場合の書き方は、
  [バックプレッシャーとオーバーラン](syntax_and_rules.ja.md#latest)にあります。

<a id="cpu"></a>

## 13. CPU の Elixir とは、値、メッセージ、リストでやり取りする

送るものによって、3 つの方法を使い分けます。

| 送るもの | 方法 | 例 |
|---|---|---|
| いちばん新しいものだけがあればよい | 値 | 音量、設定 |
| 届いたことをきっかけに、何かをしたい | メッセージ | ボタンが押された |
| 全部を、順番どおりに受け取りたい | リスト | 音、センサーの記録 |

**値:** `volume` のように、1 つの値を受け取るインスタンスは、その値を保ちます。ほかのインスタンスの中で `volume(:value)` と書くと、その値への配線になります。

```elixir
@spec scale(s16, u8) :: s25
def scale(x, k), do: x * k

@spec volume(u8) :: u8
definstance volume(k), initial: 1 do
  k
end

@spec speaker(stream(s16)) :: stream(s25)
definstance speaker(samples) do
  samples |> map(&scale(&1, volume(:value)))
end

speaker([1, 2])      # [1, 2]
volume(10)
speaker([1, 2])      # [10, 20]
```

**メッセージ:** 回路で `EHLS.PubSub.broadcast(:pressed)` に値を渡すと、`EHLS.PubSub.subscribe(:pressed)` を呼んだプロセスに、
`{:pressed, 値}` が届きます。別の回路の中でも、同じ `subscribe` で受け取れます。`Phoenix.PubSub` と同じ考え方です。14 章に例があります。

**リスト:** これまでの章のように、リストを渡して結果を受け取ります。

回路は、呼ばれるのを待っているのではなく、いつも動いています。止まらないデータでは、この違いが大事です。次の回路は、だれも読まなくても、1 秒に 1,000 回値を出します。

```elixir
definstance logger, buffer: 1024 do
  ticks(1000) |> map(&measured/1)
end

logger(:out, 10, as: :list)     # 10 個を、リストで受け取る
```

受け取るのは、呼んだ後の値ではなく、**たまっている値のうち、古いほうから** 10 個です。今からの値がほしいときは、`logger(:stop)` で止めて、
`logger(:start)` で動かしてから読みます。

## 14. 1 つのアプリケーションにする

ボタンを押した回数を数える、小さなアプリケーションです。押すたびに LED を切り替え、CPU に回数を知らせます。

```elixir
defmodule Counter do
  use EHLS, blocks: [{EHLS.GPIO, in: [button: "j5:0"], out: [led: "j5:1"]}]

  @spec count(u1, u16) :: {[u16], u16}
  def count(_pressed, n) do
    next = n + 1 &&& 0xFFFF
    {[next], next}
  end

  @spec odd(u16) :: u1
  def odd(n), do: n &&& 1

  definstance presses, on: :fpga do
    button = ticks(100) |> sample(input(:button) |> sync(:sys))
    n = changes(button, :rising) |> transform(0, &count/2)
    n |> map(&odd/1) |> pin_out(:led)
    n |> EHLS.PubSub.broadcast(:presses)
  end
end

defmodule Announcer do
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(_) do
    EHLS.PubSub.subscribe(:presses)
    {:ok, nil}
  end

  @impl true
  def handle_info({:presses, n}, state) do
    IO.puts("#{n} 回押されました")
    {:noreply, state}
  end
end
```

| 行 | していること | 章 |
|---|---|---|
| `blocks: [...]` | ボタンと LED のピンを決める | 9 |
| `button = ...` | ボタンの信号を、1 秒に 100 回読む | 9 |
| `changes(...)`、`transform(...)` | 押されるたびに、回数を 1 増やす | 10 |
| `n` を 2 回使う | 同じ回数を、LED と CPU の両方へ送る | 11 |
| `EHLS.PubSub.broadcast(:presses)` | プロセスにメッセージを送る | 13 |

`button = ...` の行は、押したときに信号が細かく揺れるのを避けるための書き方です。`sync` は
[ハードウェアを記述する Elixir](describing_hardware.ja.md#sync)で説明します。

回路は数えて光らせるところまでを受け持ち、CPU の Elixir は知らせを受けて表示します。CPU が止まっていても、ボタンと LED は動き続けます。

## 次に読むもの

- [はじめに](getting_started.ja.md): 道具をそろえて、ボードで動かす。
- [書き方と決まり](syntax_and_rules.ja.md): 書けるものの一覧、リスト、メモリ、イベント、間違えやすいこと。
- [CPU と NIF で動かす](running_on_the_cpu.ja.md): 同じ `definstance` を、FPGA の代わりに CPU で動かす。
- [ハードウェアを記述する Elixir](describing_hardware.ja.md): GPIO や USB のような部品を自分で作る。
- [回路でよく出てくるもの](circuit_examples.ja.md): エッジ検出、波形の生成、ROM、RAM、クロックドメインなどの短い例。
- [ブロックパッケージの作り方](block_packages.ja.md): 作った回路を、名前で使える部品にする。
- [用語集](glossary.md)

# 書き方と決まり

[English](syntax_and_rules.md) | 日本語

関数と `definstance` に書けるものと、その決まりをまとめた文書です。最初から読む必要はありません。書いていて調べたいことがあるときに、
下の表から探してください。初めての人は、先に [Elixir の記述とハードウェア](elixir_to_hardware.ja.md)を読んでください。

| 調べたいこと | 見るところ |
|---|---|
| 関数に書ける型、式、ループ | [関数の構文](#in-a-function) |
| `definstance` に書けるもの | [`definstance` の構文](#in-a-definstance) |
| 終わりのあるデータをまとめて計算する | [リスト](#lists)、[Nx](#nx) |
| 大きなデータを使う | [メモリ](#board-memory) |
| 入力が来ても値を出さない、いくつも出す | [出力しない場合と複数の出力](#output-list) |
| 過去の値をいくつも使う（ディレーライン） | [RAM の例](circuit_examples.ja.md#ram) |
| 何か所かで 1 つの状態を使う | [回路の中での共有](#agent) |
| 種類の違う値を 1 本のストリームで送る | [タグ付きタプル](#shapes) |
| 値によって、使う回路を変える | `EHLS.Pipeline` の「Steps」（英語） |
| パイプに名前を付けて、ほかでも使う | [ストリーム関数](#stream-functions) |
| ストリームを合わせる、分ける | [合流、分岐、インスタンスの呼び出し](#join) |
| 後ろの関数が間に合わない | [バックプレッシャーとオーバーラン](#latest) |
| CPU から設定を変える | [値のインスタンス](#values)、[パラメータの接続](#levels) |
| CPU とデータをやり取りする | [ストリームの送受信](#cpu)、[イベント](#events) |
| 思ったとおりに動かない | [注意事項](#pitfalls) |

<a id="in-a-function"></a>

## 関数の構文

```elixir
@spec larger(u32) :: u18
def larger(x) do
  a = x &&& 0xFFFF
  b = x >>> 16
  if a > b, do: a * 3, else: b * 3
end
```

型は、回路での値の幅です。`u18` は符号なし 18 ビット、`s16` は符号付き 16 ビットです。CPU では、関数は Elixir の整数のまま計算し、値を
切り詰めません。そのため、型は値がとりうる大きさに合わせて決めます。`larger` の結果は最大で 65,535 × 3 なので、18 ビット要ります。値が型を
超えて結果が変わるときは、`mix ehls.compile` が `65536 is outside u16` のように示して止まります。型を広げるか、折り返しを
`n + 1 &&& 0xFFFF` や `signed(x, 16)` のように書いてください。

| 種類 | 書けるもの |
|---|---|
| 型 | `u1`..`u64`（符号なし）、`s1`..`s64`（符号付き）と、そのタプル。引数と結果は 64 ビットまで |
| いくつかの形をとる値 | `def` の `@spec` に `{:add, u32, u32} \| {:keep, u32} \| :none` と書く。どの形も違うアトムで始まるか、アトムだけ。関数の節、`case`、`fn` の節で取り出し、結果としても作れる（[タグ付きタプル](#shapes)） |
| 式 | `+ - *`、`&&& \|\|\| ^^^`（または `bxor/2`）、シフト（定数か符号なしの値の分。`x <<< k` は Elixir と同じくビットを落とさないので、`x` のビット数に `k` の型で表せる最大のシフト量を足した幅になる。64 ビットを超えるときは `k` を狭める）、比較、`and or not`、`abs`、`max`、`min`、タプル、`signed(x, n)` / `unsigned(x, n)` |
| 分岐 | `if`、`case`、`cond`、パターンとガードを使った複数の節（最後はすべてに当てはまること）。パターンには、整数、真偽値、そのタプルを持つモジュール属性も書ける（モジュールの最後の値になる） |
| 呼び出し | 同じモジュールや、`use EHLS` のほかのモジュールの、同じく `@spec` を付けた関数（呼んだ場所に展開される）。パイプでも書ける: `x \|> f() \|> g(1)` |
| ループ | 回数の決まった `for k <- a..b, reduce:`（回路を使い回す）と `Enum.reduce(a..b, ...)`（並べて展開する） |
| 表 | `Enum.at(@t, i)`（モジュール属性の整数のリスト） |
| 無名関数 | `Enum` の関数の引数に書く `fn x, sum -> sum + x end` や `&(&1 + 1)`。変数に入れて、後で呼ぶことはできない |

リストを受け取る関数に書けるものは[リスト](#lists)、`map` や `transform` などのストリームの処理は[ストリーム関数](#stream-functions)にあります。

**書けないもの:** 割り算（`div`、`rem`、`/`）、浮動小数点数、リスト（[出力のリスト](#output-list)と、[リストを受け取る関数](#lists)を除く）、マップ、文字列、アトム（いくつかの形を取る値のものを除く）、ほかのモジュールの関数
（`Enum.reduce` で範囲を回すのと、`use EHLS` のほかのモジュールの、`@spec` を付けた関数は除く）、自分自身を呼ぶこと、例外、入出力、プロセスやメッセージ。インスタンスに配線する値（[パラメータの接続](#levels)）と、名前を付けた
`EHLS.Agent` の値は 32 ビットまで、そのほかの状態とメモリの値は 64 ビットまでです。

**名前の重なりに注意:** ほかのモジュールの関数（`Other.f(x)`）を使うとき、同じ名前の関数が両方のモジュールにあると、コンパイルエラーになります。
細かい決まりは、`EHLS` の「Calls」（英語）にあります。

<a id="in-a-definstance"></a>

## `definstance` の構文

`definstance` は、**FPGA の中に回路を 1 つ作る**ための構文です。

関数を `def` で定義しただけでは、ハードウェアはできません。関数は設計図で、`definstance` が実物を作ります。

```elixir
@spec price(u16, u8) :: u24
def price(yen, count), do: yen * count             # 設計図。これだけでは、回路はできない

@spec shop_a(u16, u8) :: u24
definstance shop_a(yen, count) do                  # 回路が 1 つできる
  price(yen, count)
end

@spec shop_b(u16, u8) :: u24
definstance shop_b(yen, count) do                  # 同じ設計図から、もう 1 つできる
  price(yen, count)
end

shop_a(120, 3)     # 360
shop_b(200, 2)     # 400
```

`shop_a` と `shop_b` は、別々の回路です。それぞれが自分の掛け算を持ち、同時に動けます。

もう 1 つの役割は、**ハードウェアにしかないものを書く場所**になることです。ピンや USB、一定の間隔で動く時計、回路どうしの配線などです
（[一覧](#only-in-definstance)）。`def` の関数は CPU でも動くので、計算だけを書きます。

Nx の `defn` は、KR260 では `definstance` を書かずに FPGA で計算できます。このときは、コンパイラが代わりに回路を作ります（[説明](#nx)）。

### 基本構文

型は、`def` と同じく `@spec` に書きます。

```elixir
@spec 名前(引数の型) :: 結果の型
definstance 名前(引数), 指定 do
  Body
end
```

引数の型で、渡すものが決まります。

| 型 | 記述例 | 渡すもの |
|---|---|---|
| 値の型 | `u16`、`{s16, s16}` | 値 1 つ |
| `list(要素の型)` | `list(u8)`、`list({s16, s16})` | リスト 1 つ。長さに制限はない |
| `list(要素の型, 最大の長さ)` | `list(s16, 1024)` | リスト 1 つ。関数の中で 2 回以上参照できる（[説明](#lists)） |
| `stream(要素の型)` | `stream(u8)`、`stream(list(u8))` | ストリーム。要素を順に並べたリストで渡す |
| `memory` | `memory` | ボードのメモリ。`Agent` の中で渡す（KR260 だけ。[説明](#board-memory)） |

値の型には、`u1`〜`u64`、`s1`〜`s64` の整数と、`{s16, s16}` のようなタプルを書けます。リストとストリームの要素には、
[タグ付きタプル](#shapes)も書けます。ストリームの要素は、リストでもかまいません。どの型も、`@type point :: {s16, s16}` のように名前を付けて使えます。

- **結果の型**にも、`memory` のほかは同じものを書けます。値を返さず、`write`、`hold`、`run`、`broadcast` で終わるものは `:ok` です。
- **引数がないもの**には、`@spec` を書きません。`definstance clock(), do: ticks(1000) |> map(&low/1)` のように書きます。
- **中で使う関数の型と、合っている必要があります。** `u8` を `u16` に入れるように、値が変わらない違いはかまいません。`list(t, n)` を受け取る関数に
  渡すときは、`@spec` にも `list(t, n)`（ストリームなら `stream(list(t, n))`）と書きます。
- **ストリームは、1 つの値やリストと一緒には受け取れません。** リストと 1 つの値は、一緒に受け取れます。

指定は、必要なときだけ書きます。

| キー | 記述例 | 意味 |
|---|---|---|
| `on:` | `on: :cpu` | 動かす場所を決める。`:fpga` か `:cpu`。書かなければ、FPGA があるボードで動かすときは FPGA、FPGA がない所（`mix test` など）では CPU |
| `initial:` | `initial: 3` | 結果を持つレジスタの初期値を決める。引数がすべて値のときだけ書ける（[説明](#values)） |
| `buffer:` | `buffer: 1024` | CPU が読む前にためる要素の数を決める。結果がストリームのときだけ書ける（[説明](#buffer)） |
| `overflow:` | `overflow: :drop` | ためる場所が埋まったときの動きを決める。`:wait`（待つ。書かないときも同じ）か `:drop`（捨てる）。結果がストリームのときだけ書ける（[説明](#buffer)） |

### Body に書けるもの

値やリストを受け取る `definstance` の Body には、`def` と同じように計算を書きます。ストリームを受け取るものや、引数がないものの Body には、
関数をつなぐパイプを書きます。

**計算は `@spec` を付けた `def` に書き、Body からそれを使ってください。** この書き方なら、どの引数でも通ります。

```elixir
@spec double(u8) :: u9
def double(x), do: x * 2

@spec sum(list(u8)) :: u32
def sum(xs), do: Enum.reduce(xs, 0, fn x, acc -> acc + x end)

@spec double_hw(u8) :: u9
definstance double_hw(x), do: double(x)             # 値: 呼ぶ

@spec sum_hw(list(u8)) :: u32
definstance sum_hw(xs), do: sum(xs)                 # リスト: 呼ぶ

@spec doubles_hw(stream(u8)) :: stream(u9)
definstance doubles_hw(xs), do: xs |> map(&double/1)  # ストリーム: map に渡す
```

[ストリーム関数](#stream-functions)に書けるもの（`map`、`transform`、`zip_with`、`chunk_every` など）は、ストリームの Body にもそのまま書けます。

**0.4.0 では、Body に直接書けない計算があります。** その計算は、上のように関数に書いてください。

| 引数 | 書ける | コンパイルエラーになる |
|---|---|---|
| 値 | `x * 2 + 1`、`if`、`y = x + 1`、`half(double(x))` | `x \|> double() \|> half()` |
| リスト | `xs \|> sum() \|> half()`、`s = sum(xs)` | `sum(xs) + 1`、`if`、`Enum.map(xs, &double/1)` |
| ストリーム、引数なし | `xs \|> map(&double/1)`、`ys = xs \|> map(&double/1)` | `xs \|> map(&(&1 * 2))` |

<a id="only-in-definstance"></a>

次のものは、`definstance` の Body にだけ書けます。

| 種類 | 書き方 |
|---|---|
| デバイス | ボードの部品。`changes(pin, edge)`、`sample(pin)`、`pin_out(pin)`、`usb_bulk_in()`、`i2s_out()` など |
| ハードウェア用の組み込み関数 | `ticks(rate)`、`hold(name)`、`run()`、`latest(n)`（[一覧](#hardware-functions)） |
| ほかのインスタンスへの配線 | `x \|> other_hw()`（[説明](#join)）、`map(&f(&1, k_hw(:value)))`（[説明](#levels)）、`flat_map(fn {:add, x, y} -> add_hw([x], [y]); ... end)`（説明は `EHLS.Pipeline` の「Steps」） |
| メモリ操作 | ボードのメモリ: `read(mem, ranges)`、`write(mem, ranges, lists)`、`each(steps, fn step -> ... end)`（[説明](#board-memory)）<br>回路の中で持つ値: `x \|> EHLS.Agent.update(n, &f/2)`（[説明](#agent)） |

パイプでつないだ関数の出力と次の関数の入力は、型が合っている必要があります。値が変わる狭め方は、コンパイルで止まります。

さらに細かい規則は、`EHLS`（関数に書けるもの）と `EHLS.Pipeline`（`definstance` に置けるもの、CPU からの呼び方）にあります。

<a id="hardware-functions"></a>

#### ハードウェア用の組み込み関数

`definstance` の中で、宣言なしに使える関数です。ピンや USB の関数は、`use EHLS, blocks: [...]` でブロックパッケージを指定してから使いますが、
次の 4 つには要りません。

| 関数 | 記述例 | 意味 |
|---|---|---|
| `ticks(rate)` | `ticks(1000) \|> ...` | 1 秒に `rate` 回、値を出す |
| `hold(name)` | `... \|> hold(:level)` | 最後に届いた値を保つ。CPU からいつでも読める |
| `run()` | `... \|> run()` | 届いた値を捨てる。出力が要らないときに、最後に置く |
| `latest(n)` | `... \|> latest(480) \|> ...` | `n` 要素ずつ新しいデータを渡し、間に合わない分は捨てる（[説明](#latest)） |

<a id="lists"></a>

## リスト

### リストとストリームの違い

リストは、終わりのある値の並びです。関数はリスト全体を受け取り、最後の値まで計算してから、結果を 1 つ返します。計算には、まずリストを使ってください。

ストリームは、終わりのない値の並びです。ボタンやセンサーのように、止まらないデータに使います。`map` や `transform` で置いた関数は、値を 1 つずつ
受け取ります。値が 1 つ届くたびに処理を実行し、結果を更新します。どれが最後の値かはわからないので、全部がそろうのを待たず、そこまでの結果を
順に出します。

| | リスト | ストリーム |
|---|---|---|
| 終わり | ある | ない |
| 関数が受け取るもの | リスト 1 つ | 値 1 つ |
| `1, 2, 3` の合計 | `6`（終わったところで 1 つ出す） | `1, 3, 6`（途中の合計を出し続ける） |
| 続けて次のデータが来ると | 初期値に戻って、最初から計算する | 状態を持つ関数は、前の続きから計算する |
| 3 個ずつに区切った余り | 短いまま、最後の区切りになる | 次に来る値とつながる（[説明](#stream-to-lists)） |

回路の中では、リストの値も 1 つずつ順に届きます。最後の値に終わりの印が付くので、関数は、そこで結果を出せます。

`definstance` は、中の関数と同じように呼べます。`@spec` も同じです。

```elixir
@spec add(s16, s32) :: s32
def add(x, sum), do: sum + x

@spec total(list(s16)) :: s32
def total(xs), do: Enum.reduce(xs, 0, &add/2)

@spec total_hw(list(s16)) :: s32
definstance total_hw(xs), do: total(xs)

total_hw([1, 2, 3])                       # 6
```

`0` が初期値です。呼ぶたびに `0` から足し始めます。

### 関数内で、リストを 2 回以上参照するときの注意

リストの最小値を求めてから、すべての要素からその最小値を引く例です。最小値は最後の要素まで見ないと決まらないので、引くときに、
もう一度先頭から参照します。関数の中で、リスト全体を 2 回参照することになります。

```elixir
@spec smaller(s16, s16) :: s16
def smaller(x, least), do: min(x, least)

@spec from_least(list(s16, 1024)) :: list(s17)
def from_least(xs) do
  least = Enum.reduce(xs, 32_767, &smaller/2)   # 1 回目の参照
  Enum.map(xs, &(&1 - least))                   # 2 回目の参照
end

@spec heights(list(s16, 1024)) :: list(s17)
definstance heights(xs), do: from_least(xs)

heights([5, 3, 9])                        # [2, 0, 6]
```

このような場合は、型を `list(s16, 1024)` のように書いて、リストの長さの最大値を指定してください。2 回目の参照のために、
リストを保存する場所を回路に用意する必要があるからです。

リストは、関数を計算する回路に 1 要素ずつ送られます。リスト全体が、一度に渡されるわけではありません。保存しなければ、要素の値を参照できるのは、
届いたときの 1 回だけです。また、保存場所の大きさは回路を作るときに決まるので、大きさがわからないデータは保存できません。

| 型 | 要素を参照できる回数 | 保存場所 | リストの長さ |
|---|---|---|---|
| `list(t)` | 届いたときの 1 回 | なし | 制限なし |
| `list(t, n)` | 2 回以上でもよい | `n` 個分 | `n` 個まで |

`n` は最大値です。`n` 個以下なら、どの長さのリストでも渡せます。リストごとに長さが違ってもかまいません。合計のように、届いた値を
その場で足すだけなら、参照は 1 回なので `list(t)` で足ります。

気をつけること:

- 2 回以上参照するリストを `list(t)` と書くと、コンパイルが、理由を示して止まります。
- `n` 個より長いリストは渡さないでください。CPU で動かすときは、長くても止まらず、そのまま計算されます。
- 2 つのリストを `Enum.zip_with` や `Enum.zip_reduce` で一緒に使うとき、要素の参照はそれぞれ 1 回です。どちらも `list(t)` で足ります。
- `from_least` の最初の結果が出るのは、リストの最後の値が入った後です。そのため、1 つのストリームを分岐させ、片方だけをこのような関数に
  通してから `zip_with` で合流させることはできません。
- 求めた値も一緒に返したいときは、`[least | Enum.map(...)]` と書いて先頭に付けられます。`[値]` は、要素が 1 つのリストです。

### 引数には、リストのリストを渡せない

関数の引数には、今はリストのリスト（二次元配列）を渡せません。リストの要素にできるのは、数かタプルです。

行を順につなげた 1 つのリストにして渡し、関数の中で `Enum.chunk_every(n)` を使ってください。そこからは、`n` 個ずつの行が並んだ、リストのリストとして
計算できます。

3 つの品物を 2 人が買い、1 人ずつの買った個数を求める例です。1 行が 1 人分です。

```elixir
@spec row_totals(list(s16)) :: list(s32)
def row_totals(counts) do
  counts                                   # [1, 0, 2, 3, 1, 0]
  |> Enum.chunk_every(3)                   # [[1, 0, 2], [3, 1, 0]]
  |> Enum.map(fn row -> Enum.reduce(row, 0, &add/2) end)
end

@spec rows(list(s16)) :: list(s32)
definstance rows(counts), do: row_totals(counts)

counts = [[1, 0, 2], [3, 1, 0]]
rows(Enum.concat(counts))                 # [3, 4]
```

`Enum.concat/1` で、行をつなげて 1 つのリストにします。

`chunk_every` の後に続けられる計算は、次の 3 つです。どれも、`|>` で直接つなげて書きます。

| 続けて書くもの | 結果 |
|---|---|
| `Enum.map(fn row -> ... end)` で、中に `Enum.reduce` か `Enum.zip_reduce` を 1 つ | 行ごとに 1 つの値 |
| `Enum.flat_map(fn [first \| rest] -> Enum.map(rest, ...) end)` | 行の先頭の値を使って、残りの値を計算する |
| `Enum.zip_reduce(...)` で、途中の値をリストにする | [列ごとの合計](#column-totals) |

次のことは、まだできません。

- リストのリストを返す。
- `chunk_every` の結果に名前を付けて、後で使う。
- 行の長さを、行ごとに変える。最後の行だけは、Elixir と同じく、余った数だけの短い行になります。

行を、もう 1 つのリストと組み合わせることもできます。1 人ずつの代金を求める例です。

```elixir
@spec add_price(s16, s16, s40) :: s40
def add_price(price, count, sum), do: sum + price * count

@spec all_bills(list(s16, 256), list(s16)) :: list(s40)
def all_bills(prices, counts) do
  counts
  |> Enum.chunk_every(length(prices))
  |> Enum.map(fn row -> Enum.zip_reduce(row, prices, 0, &add_price/3) end)
end

@spec shop(list(s16, 256), list(s16)) :: list(s40)
definstance shop(prices, counts), do: all_bills(prices, counts)

shop([100, 200, 50], [1, 0, 2, 3, 1, 0])  # [200, 500]
```

1 人目は 100 × 1 + 200 × 0 + 50 × 2 = 200、2 人目は 100 × 3 + 200 × 1 + 50 × 0 = 500 です。行の長さは、`length(prices)` のように、
保存したリストの長さでも書けます。`prices` は行ごとに参照するので、`list(s16, 256)` です。行列とベクトルの積と同じ計算です。
### データの並列化（ベクトル化）

速くしたいときは、1 つの要素に複数の値を入れます。リストは 1 要素ずつ送られるので、同じ数の値を、より少ない回数で送れます。

複数の値を 1 つの要素にするには、タプルを使います。4 個ずつまとめると、送る回数は 4 分の 1 です。関数は、受け取った 4 個の値を
まとめて計算します。同時に計算する分、回路は大きくなります。

```elixir
@spec add4({s16, s16, s16, s16}, s40) :: s40
def add4({a, b, c, d}, sum), do: sum + a + b + c + d

@spec total4(list({s16, s16, s16, s16})) :: s40
def total4(xs), do: Enum.reduce(xs, 0, &add4/2)

@spec fast_total(list({s16, s16, s16, s16})) :: s40
definstance fast_total(xs), do: total4(xs)

fast_total([{1, 2, 3, 4}, {5, 6, 7, 8}])  # 36
```

8 個の値を、2 つの要素で送っています。1 個ずつなら、8 回かかります。

### 用途別の書き方

考え方は以上です。ここからは、目的ごとの書き方です。

#### 引数と結果の組み合わせ

`definstance` は、中の関数と同じ引数を受け取り、同じ結果を返します。

| 引数と結果 | 関数 | `definstance` を呼んだ結果 |
|---|---|---|
| リストを返す | `@spec doubled(list(s16)) :: list(s17)`<br>`def doubled(xs), do: Enum.map(xs, &double/1)` | `doubles([1, 2, 3])` → `[2, 4, 6]` |
| リストを 2 つ受け取る | `@spec bill(list(s16), list(s16)) :: s40`<br>`def bill(prices, counts), do: Enum.zip_reduce(prices, counts, 0, &add_price/3)` | `bills([100, 200], [3, 1])` → `500` |
| リストと 1 つの値を受け取る | `@spec scaled(list(s16), s8) :: list(s24)`<br>`def scaled(xs, k), do: Enum.map(xs, &times(&1, k))` | `scales([1, 2, 3], 10)` → `[10, 20, 30]` |

`double/1` は 2 倍、`times/2` は掛け算をする関数です。`add_price/3` は、上の代金の例の関数です。

**入力と違う長さのリストを返すときは、`out:` で長さを指定すると速くなります。** `rows(counts, out: 2)` のように書きます。FPGA は、出てくる長さが
わからないと、結果を何回かに分けて渡すからです。

#### リストの生成

リストを取らない関数の中で、範囲に対する `for` を書くと、1 つの値からリストを作れます。

```elixir
# step ずつ離れた n 行の、それぞれの先頭
@spec heads({u24, u16, u8}) :: list(u32)
def heads({at, step, n}), do: for(row <- 0..(n - 1)//1, do: at + row * step)

@spec rows_at({u24, u16, u8}) :: list(u32)
definstance rows_at(spec), do: heads(spec)

rows_at({1000, 100, 3})                   # [1000, 1100, 1200]
```

要素は 1 つずつ順に出ます。最も速い場合で、1 クロックに 1 つです。長さは範囲で決まり、上限はなく、空でもかまいません。範囲は 1 つで、1 ずつ増えるものに限ります。
Elixir の `0..-1` は下向きに数えるので、両端が整数の定数でないときは `//1` を付けます。`[値 | for ... end]` で先頭に値を足せます。

<a id="column-totals"></a>

#### 列ごとの集計

`Enum.reduce` で合計するときの途中の値は、ふつうは 1 つの数です。列ごとに合計するには、列の数だけの途中の値が要るので、途中の値をリストにします。

2 種類のセットの注文から、必要な部品の数を求める例です。

| | ねじ | ばね | 歯車 | 注文数 |
|---|---|---|---|---|
| セット A | 2 | 1 | 0 | 10 |
| セット B | 1 | 0 | 4 | 5 |
| 必要な数 | 25 | 10 | 20 | |

```elixir
@spec more(s16, u16, s40) :: s40
def more(parts, orders, sum), do: sum + parts * orders

@spec parts_needed(list(s16), list(u16), u9) :: list(s40)
def parts_needed(kits, orders, size) do
  kits
  |> Enum.chunk_every(size)
  |> Enum.zip_reduce(orders, List.duplicate(0, size), fn row, n, sums -> Enum.zip_with(row, sums, &more(&1, n, &2)) end)
end

@spec needs(list(s16), list(u16), u9) :: list(s40)
definstance needs(kits, orders, size), do: parts_needed(kits, orders, size)

needs([2, 1, 0, 1, 0, 4], [10, 5], 3)     # [25, 10, 20]
```

回路は、途中の値のリスト `sums` を FPGA のメモリに置きます。書き方には決まりがあります。

- **始まりの値**は `List.duplicate(値, size)` です。`size` は 1 以上で、整数でもかまいません。引数なら、メモリの大きさは `size` の型で決まります。
  `u9` なら 511 個までです。
- **`fn` の最後の式**は `Enum.zip_with(row, sums, f)` です。途中の値の幅は、`f` の `@spec` で決まります。
- **後ろに `Enum.map` を続けられます。** `kits` か `orders` だけを先に `Enum.reduce` で合計しておき、その値をこの `Enum.map` の中で使えます。合計は
  リストの終わりまで決まらないので、行の計算の中では使えません。
- **`size` が数個しかないと、** 1 要素に 1 クロックより長くかかります。書き終わっていない場所をもう一度読むときに、待つためです。

<a id="many-lists"></a>

#### 複数のリストの連続計算

たくさんのリストに同じ計算をするときは、`stream(list(t))` を受け取る形にして、リストを並べて渡します。1 回の呼び出しで済むので、1 つずつ呼ぶより速くなります。
小さい呼び出し 1 回には、KR260 で約 0.07 ms、Tang Primer 25K で約 12 ms かかるからです。

```elixir
@spec list_totals(stream(list(s16))) :: stream(s32)
definstance list_totals(lists), do: lists |> map(&total/1)

list_totals([[1, 2, 3], [10, 20]])        # [6, 30]
```

`map` は、リスト 1 つごとに `total/1` を使います。リストごとに `0` から足し始めます。

| 関数 | 書き方 | 結果 |
|---|---|---|
| リスト 1 つから値 | `lists \|> map(&total/1)` | `[6, 30]` |
| リスト 1 つからリスト | `lists \|> map(&doubled/1)` | `[[2, 4, 6], [20, 40]]` |
| 同じで、区切りなし | `lists \|> map(&doubled/1) \|> concat()` | `[2, 4, 6, 20, 40]` |
| リスト 2 つから | `zip_with(prices, counts, &bill/2)` | 組ごとに 1 つ |
| リストと値から | `zip_with(lists, ks, &scaled/2)` | リストごとに 1 つ。`ks` には、リスト 1 本ごとに値を 1 つ渡す。空のリストにも 1 つ要る |

`concat()` を付けると、FPGA では、出てくる要素の数を `out: 5` のように指定します。CPU では、なくてもかまいません。`concat()` がないときに `out:` を
書くなら、要素の合計を書きます。空のリストは 1 個と数えます。

#### 入力の形式

空のリストも渡せます。リストは、要素を並べたバイナリ（`EHLS.pack/2` の形）でも渡せます。`list_totals([<<1, 0, 2, 0>>], as: :binary)` のように
書けば、CPU は要素に触れません。要素を 1 つだけ渡す `f(:send, :x, value)` は使えません。

リスト 1 つを受け取るインスタンスの呼び出しには、`timeout:`、結果がリストのときの `out:` と `as: :binary` を付けられます。`:start` と `:stop` も使えます。
ほかのインスタンスの中からは呼べません。

#### 対応する `Enum` の関数

リストを受け取る関数の中に書けるものは、次のとおりです。

| 書き方 | 返すもの |
|---|---|
| `Enum.map(list, f)` | 同じ長さのリスト |
| `Enum.zip_with(a, b, f)`、`Enum.zip(a, b)` | 短いほうと同じ長さのリスト |
| `Enum.reduce(list, acc, f)` | 値 1 つ |
| `Enum.zip_reduce(a, b, acc, f)` | 値 1 つ。短いほうの長さまで |
| `list \|> Enum.chunk_every(n) \|> Enum.map(fn part -> ... end)` | 区切りごとに 1 つの値を並べたリスト。中身は `Enum.reduce` か `Enum.zip_reduce`。`n` は整数か、`list(t, n)` と書いたリストの `length`。Elixir と同じく、最後の区切りは短いことがある。`Enum.chunk_every(n, n, :discard)` と書くと、短い区切りは出ない |
| `list \|> Enum.chunk_every(n) \|> Enum.flat_map(fn [first \| rest] -> Enum.map(rest, f) end)` | 区切りの先頭の要素を、残りの要素の計算に使ったリスト。先頭の分は出てこない。`f` は `fn x -> ... end` か `&...` で、`first` を使える。`Enum.map(Enum.with_index(rest), fn {x, i} -> ... end)` とも書ける（`i` は 0 から）。`n` は 2 以上の整数 |

`Enum.reduce` と `Enum.zip_reduce` は、`Enum.reduce(part, 0, &add/2) + 1` のように、式の中にも書けます。このとき、渡す関数は `&add/2` のように
`@spec` のある関数にします。途中の値の幅を、その `@spec` から決めるためです。結果をそのまま返すときは、その場に書いた `fn x, acc -> ... end` でも
かまいません。`Enum.zip(a, b)` には、`Enum.map` か `Enum.reduce` を続けます。

<a id="board-memory"></a>

## メモリ

**ボードのメモリは、CPU 側の `Agent` が管理します。** Elixir で、プロセスの間で共有する状態を `Agent` に持たせるのと
同じです。違うのは、状態の置き場所がボードのメモリ（DDR）で、回路も直接使えることです。

大きなデータや、ある呼び出しで計算して後の呼び出しで使う値は、メモリに置きます。

<a id="memory-basic"></a>

### 基本構文

**メモリの読み書きは、CPU でも回路でもできます。使う関数は、どちらも `EHLS.Memory.read` と `EHLS.Memory.write` です。** 普通のコードに書くと CPU が実行し、
`definstance` の中に書くと回路が実行します。

2 つのリストをメモリに置き、足して、結果をメモリに書く例です。両方を見せるために、この例では、わざと CPU で初期値を書き、回路で更新しています。

インスタンスは、型が `memory` の引数でメモリを受け取ります。
読み書きする場所は `{番号, 個数}` で、型は `{u32, u32}` です。

```elixir
defmodule Vectors do
  use EHLS

  @spec plus(s16, s16) :: s16
  def plus(x, y), do: signed(x + y, 16)

  @spec sum(list(s16), list(s16)) :: list(s16)
  def sum(xs, ys), do: Enum.zip_with(xs, ys, &plus/2)

  @spec add(memory, stream({u32, u32}), stream({u32, u32}), stream({u32, u32})) :: :ok
  definstance add(mem, xs, ys, to) do
    sums = zip_with(EHLS.Memory.read(mem, xs), EHLS.Memory.read(mem, ys), &sum/2)
    EHLS.Memory.write(mem, to, sums)
  end
end
```

使う側は、普通の `Agent` と同じです。`Agent.update` や `Agent.get` に渡した関数が、メモリ `mem` を受け取ります。

```elixir
# Agent がメモリを持つ。符号付き 16 ビットの要素が 1,000,000 個
{:ok, _} = Agent.start_link(fn -> EHLS.Memory.new(:s16, 1_000_000) end, name: Data)

# メモリに初期値を設定（CPU で実行）
Agent.update(Data, fn mem ->
  EHLS.Memory.write(mem, [{0, 3}, {100, 3}], [[1, 2, 3], [4, 5, 6]])
  mem
end)

# メモリから読んで足し、結果をメモリに書く（回路で実行）
Agent.update(Data, fn mem ->
  Vectors.add(mem, [{0, 3}], [{100, 3}], [{200, 3}])
  mem
end)

# 結果をメモリから読む（CPU で実行）
Agent.get(Data, &EHLS.Memory.read(&1, [{200, 3}]))     # [[5, 7, 9]]
```

最初の `EHLS.Memory.write` は、離れた 2 か所に、1 回でまとめて書きます。`{番号, 個数}` のリストと、書く値のリストを、同じ順番で並べます。

| 場所 | 書く値 | 結果 |
|---|---|---|
| `{0, 3}`: 0 番から 3 個 | `[1, 2, 3]` | 0、1、2 番が 1, 2, 3 になる |
| `{100, 3}`: 100 番から 3 個 | `[4, 5, 6]` | 100、101、102 番が 4, 5, 6 になる |

`definstance` の中では、`EHLS.Memory.` を省いて `read(mem, ...)`、`write(mem, ...)` と短く書けます。この後の例では、短く書きます。普通のコードでも、モジュールに
`import EHLS.Memory, only: [read: 2, write: 3]` と書けば、短く書けます。

<a id="memory-ranges"></a>

### 範囲の読み書き

**メモリのどこを読み書きするかは、`read` と `write` に範囲で渡します。**

普通の Elixir では、`Agent` が持つリストの一部を `Enum.slice` で取り出します。`EHLS.Memory.read` は、これに当たります。

```elixir
# 普通の Elixir: 20 番から 3 個
Agent.get(Numbers, fn list -> Enum.slice(list, 20, 3) end)            # [1, 2, 3]

# Elixir HLS のメモリ: 20 番から 3 個
Agent.get(Data, fn mem -> EHLS.Memory.read(mem, [{20, 3}]) end)       # [[1, 2, 3]]
```

`Enum.slice` は、リスト全体を 1 つの値として扱います。ボードのメモリは大きいので、`read` と `write` で、必要な範囲だけをまとめて運びます。
範囲はいくつでも渡せるので、結果は範囲ごとのリストになります。

### 用途別の書き方

書き方は、**値を共有する範囲**で選びます。範囲が狭い順に並べます。

| 共有する範囲 | 値の保存先 | 記述方法 | 解説 |
|---|---|---|---|
| ① 1 つの `transform` の、前の要素と次の要素の間 | レジスタ。大きければ FPGA の内蔵メモリ | `transform` | 関数が返した状態が、次の要素のときに渡される（[説明](#state)） |
| ② 1 つのインスタンスの中の、いくつかの関数の間 | レジスタ | `EHLS.Agent` | どの関数も、同じ状態を順に更新する。後の版で `Agent` に統一する（[説明](#agent)） |
| ③ CPU と回路の間、別々に呼び出す回路の間 | ボードのメモリ | `Agent` と `EHLS.Memory.new` | `Agent` が、1 つずつ順に使わせる（[説明](#memory-basic)） |
| ④ CPU と、ブロックパッケージの回路の間 | FPGA の内蔵メモリ | CPU は `Agent` と `EHLS.Memory.of`、回路は `read` と `write` | CPU と回路のアクセスの調停はない。回路側の書き方は**廃止予定**（[説明](circuit_examples.ja.md#shared-memory)） |
| ⑤ どこからでも読むが、だれも書き換えない（LLM の重みなど） | ボードのメモリ | `EHLS.Memory.load` | 普通の値と同じように、引数で渡す。**廃止予定**（[説明](#memory-load)） |

```elixir
# ① 1 つの transform の中
xs |> transform(0, &f/2)

# ② 1 つのインスタンスの中
{:ok, n} = EHLS.Agent.start_link(0)
xs |> EHLS.Agent.update(n, &f/2)
ys |> EHLS.Agent.update(n, &g/2)

# ③ CPU と回路の間
Agent.start_link(fn -> EHLS.Memory.new(:s16, 1_000_000) end, name: Data)
Agent.update(Data, fn mem -> Vectors.add(mem, [{0, 3}], [{100, 3}], [{200, 3}]); mem end)

# ④ CPU と、ブロックパッケージの回路の間
Agent.start_link(fn -> EHLS.Memory.of(Wave, :samples) end, name: Samples)
Agent.update(Samples, fn mem -> EHLS.Memory.write(mem, [{0, 64}], [wave]); mem end)     # CPU
read(:samples, pos)                                                                     # 回路

# ⑤ だれも書き換えない
data = EHLS.Memory.load(EHLS.pack([1, 2, 3], :s16), :s16)
range_totals(data, [{0, 3}])
```

**0.4.0 では、回路だけでボードのメモリの読み書きを始めることはできません。** CPU 側で `Agent.update` を呼び、その中で `definstance` を呼んでください。
呼ばれた回路は、渡された `mem` を `read` と `write` で読み書きします。後の版で、回路側の記述も `Agent` に統一する予定です。

`read` は、場所 1 つにつき、リストを 1 つ返します。`write` は、場所 1 つにつき、リストを 1 つ書き、`:ok` を返します。

<a id="memory-load"></a>

#### 読み出し専用データ

録音した音や LLM の重みのように、だれも書き換えない大きなデータは、`EHLS.Memory.load` でボードのメモリに読み込みます。後は、普通の値と同じように、変数に入れて引数で渡します。
書き換わらないので、`Agent` は要りません。どのプロセスでも使えます。

> **廃止予定:** `EHLS.Memory.load` は、0.4.0 より後の版でなくします。普通の Elixir の値をそのまま引数で渡せば、回路が使えるようにします。
> 新しい書き方の細かい形は、まだ決まっていません。

```elixir
@spec range_totals(memory, stream({u32, u32})) :: stream(s32)
definstance range_totals(data, ranges) do
  read(data, ranges) |> map(&total/1)     # total/1 は「リスト」の最初の例の関数
end

data = EHLS.Memory.load(EHLS.pack([1, 2, 3, 10, 20], :s16), :s16)
range_totals(data, [{0, 3}, {3, 2}])      # [6, 30]
```

1 つのバイナリにするには大きすぎるデータは、少しずつ渡せます。バイナリを順に出す `Enumerable` なら何でもよく、全体の大きさを `bytes:` で指定します。

```elixir
sound = File.stream!("sound.raw", 2_097_152)
samples = EHLS.Memory.load(sound, :s16, bytes: File.stat!("sound.raw").size)
```

#### ストリームの記録

`ticks` のように止まらないデータも、メモリに記録できます。書く場所をリストで渡してください。[`chunk_every(100)`](#stream-to-lists) で 100 個ずつに区切り、
場所を 3 つ渡すと、300 個書いて終わります。場所のリストが要るのは、データが止まらないので、どこで終わるかを決める必要があるからです。

```elixir
@spec measured(u32) :: s16
def measured(tick), do: signed(tick, 16)

@spec record(memory, stream({u32, u32})) :: :ok
definstance record(mem, to) do
  write(mem, to, ticks(1000) |> map(&measured/1) |> chunk_every(100))
end

Agent.update(Data, fn mem ->
  record(mem, [{0, 100}, {100, 100}, {200, 100}])
  mem
end)
```

| データ | 書く場所 |
|---|---|
| 最初の 100 個 | `{0, 100}`: 0 番から |
| 次の 100 個 | `{100, 100}`: 100 番から |
| その次の 100 個 | `{200, 100}`: 200 番から |

もっと記録するときは、もう一度呼びます。呼び出しと呼び出しの間は、記録されません。その間に外で生まれたデータは、バッファの量を超えると
失われます（[バックプレッシャーとオーバーラン](#latest)）。

このようなインスタンスは、FPGA で動きます。CPU ではまだ動きません。

<a id="agent"></a>

### 回路の中での共有

1 つのインスタンスの中で、いくつかの関数が同じ値を使うときは、`EHLS.Agent` に持たせます。Elixir の `Agent` に当たる、回路の中で使うためのモジュールです。
例は、`EHLS.Agent` の説明（英語）にあります。

`Agent` と `EHLS.Agent` は、0.4.0 では次のように使い分けます。

| | `Agent` | `EHLS.Agent` |
|---|---|---|
| 書く場所 | CPU 側 | `definstance` の中 |
| 持つもの | 何でも。[ボードのメモリ](#board-memory)も持てる | 回路のレジスタに置く値。ボードのメモリは持てない |
| 共有する相手 | どのプロセスでも | 1 つのインスタンスの中の関数。名前を付けると、CPU からも読める |

> **統一する予定:** `EHLS.Agent` は、0.4.0 より後の版でなくし、回路の中でも Elixir の `Agent` で書けるようにします。

### 制約

**インスタンスについて**

- **メモリを扱う `definstance` では、メモリのほかの引数の型をすべて `stream(...)` と書き、1 つ以上置きます。呼ぶときは、リストを渡します。** 0.4.0 では、`u32` のような値や
  `list(...)` の引数は、メモリと一緒には使えません。引数が要るのは、回路が、渡されたリストの要素を 1 つずつ処理し、すべて処理すると呼び出しを終えるためです。
  読み書きする場所（`[{0, 3}]` など）を引数で渡せば足ります。値を渡したいときは、`[2, 10]` のように、場所ごとに 1 つずつ並べたリストにします。
- **1 回の呼び出しの中で、書いたものは読めません。** 回路は、読み出しと書き込みを同時に進めるからです。書いたものは、次の呼び出しか、
  [次のステップ](#memory-steps)で読みます。`write` の後に同じメモリを `read` すると、コンパイルエラーになります。書く場所と読む場所が重なる呼び出しは、Elixir で（`mix ehls.sim --calls`
  でも）例外になりますが、ボードの回路は気づきません。
- **メモリの外にはみ出す場所や、数の違うリストを渡すと、例外になります。** ボードの回路は例外を出せません。はみ出した所は 0 として読み、書くときは
  入る分だけを書きます。
- **使えるボードは、今は KR260 だけです。** 回路にメモリを渡せるランタイム（`c:EHLS.Runtime.storage?/0`）が要ります。ほかのランタイムでは、コンパイルが止まります。

**`Agent` について**

- 0.4.0 では、`Agent.update` や `Agent.get` を `definstance` の中に書くと、コンパイルエラーになります。
- `mem` を `Agent` の外に取り出して使うと、例外になります。`Agent` の代わりに `GenServer` に持たせることもできます。
- 渡した関数は、1 つずつ順番に動きます。その間、ほかのプロセスがメモリを変えることはありません。
- 5 秒より長くかかる関数には、`Agent.update(Data, fun, :infinity)` のように待ち時間を渡します。
- 途中で例外が起きると、`Agent` は終了します。スーパーバイザーが、新しいメモリで起動し直します。

### 高度な使い方

<a id="memory-steps"></a>

#### ステップの連続実行

メモリに順番に書く計算を、1 回の呼び出しで続けて進めるには、`each` を使います。説明は、`EHLS.Pipeline` の「Steps」（英語）にあります。

#### 分割書き込み

1 つのリストを何か所かに分けて書くときは、`write` に範囲のリストを渡します。1 つの範囲がいっぱいになると、続きを次の範囲に書きます。
範囲のリストは、`for` で値から作れます。

```elixir
@spec rows({u24, u16, u32, u8}) :: list({u32, u32})
def rows({at, step, size, n}), do: for(row <- 0..(n - 1)//1, do: {at + row * step, size})

@spec same(list(s16)) :: list(s16)
def same(xs), do: Enum.map(xs, & &1)

@spec spread(memory, stream({u32, u32}), stream({u24, u16, u32, u8})) :: :ok
definstance spread(mem, from, to), do: write(mem, map(to, &rows/1), mem |> read(from) |> map(&same/1))

Agent.update(Data, fn mem ->
  spread(mem, [{0, 6}], [{1000, 100, 2, 3}])  # 1000、1100、1200 から 2 つずつ
  mem
end)
```

#### 複数のメモリ

インスタンスは、メモリをいくつでも受け取れます。1 つのメモリに何度書いてもかまいません。一緒に使うメモリは、
`%{model: ..., vectors: ...}` のように、1 つの `Agent` に持たせます。

#### 書き込みと戻り値

`write` の後に `map(ys, &total/1)` と書くと、書いたリスト 1 つにつき、値が 1 つ返ります。

#### 要素の型

1 つのメモリを、回路ごとに違う型の要素で読めます。ある回路は 16 個ずつ、別の回路は 1 個ずつ、という使い方です。インスタンスの中では、`read` や
`write` の隣の関数の `@spec` が要素の型を決めます。外では `new` に渡した型になり、最後の引数で変えられます（`EHLS.Memory.read(mem, ranges, :s16)`）。
`new` などに渡す型は、`:s16` のようにアトムで書きます。複数の値を 1 つの要素にするときは、`{:u8, :s16}` のようにタプルで書きます。

<a id="nx"></a>

## Nx で書く計算

リスト全体の計算は、`Enum` の代わりに [Nx](https://hexdocs.pm/nx) の `defn` でも書けます。

> **開発中です。** 回路にできるのは Nx の一部で、名前や使い方は変わることがあります。ここには、0.4.0 でできることを書いています。

### 対応範囲

| できること | 使うもの |
|---|---|
| 整数のベクトル（一次元のテンソル）の計算 | `use EHLS.Nx` |
| 整数の行列とベクトルの積（`Nx.dot(weights, x)`）と、その結果の計算 | `use EHLS.Nx, through: :mlir` |
| `definstance` を書かずに、`defn` をそのまま呼んで FPGA で計算する（KR260 だけ） | `EHLS.NxBoard` |
| 浮動小数点のモデルのうち、行列の積だけを FPGA で計算する。残りは CPU で計算する（KR260 だけ） | `EHLS.NxMixed` |

回路が扱えるのは整数だけです。これ以外の、浮動小数点の計算や行列どうしの積などは、回路にできません。

この章では、整数のベクトルの計算を説明します。行列の計算と `EHLS.NxMixed` の使い方は、`EHLS.Nx`、`EHLS.NxBoard`、`EHLS.NxMixed` の
モジュールの説明（英語）にあります。

整数のベクトルでは、次の計算が書けます。

| | 書けるもの |
|---|---|
| 要素ごとの計算 | `+` `-` `*`、シフト、ビット演算、比較、`Nx.select`、`Nx.min`、`Nx.max`、`Nx.clip`、`Nx.abs`、`Nx.as_type` |
| ベクトル全体から 1 つの値 | `Nx.sum`、`Nx.reduce_max`、`Nx.reduce_min`、2 つのベクトルの `Nx.dot` |
| 決まった表を引く | `Nx.take` |

割り算、`if` と `cond`（代わりに `Nx.select`）、`Nx.sort`、`Nx.argmax`、ベクトルの一部の取り出し（`x[0]`）は書けません。書けないものを使うと、
コンパイルが、その名前を示して止まります。全部の一覧は `EHLS.Nx` にあります。

### 基本構文

`use EHLS.Nx` のモジュールに、`@spec` を付けた `defn` を書きます。

```elixir
defmodule Calc do
  use EHLS.Nx

  @spec sums(tensor(s16, {1024}), tensor(s16, {1024})) :: tensor(s17, {1024})
  defn sums(x, y), do: Nx.as_type(x, :s32) + Nx.as_type(y, :s32)

  @spec bill(tensor(s16, {1024}), tensor(s16, {1024})) :: s42
  defn bill(prices, counts), do: Nx.dot(Nx.as_type(prices, :s64), Nx.as_type(counts, :s64))
end
```

`tensor(s16, {1024})` は、1,024 要素までのベクトルです。短いベクトルも渡せます。

これを FPGA で計算する方法は、2 つあります。

#### `definstance` なしの実行（KR260 だけ）

FPGA で計算したい関数を、`Nx.Defn.compile` で 1 つずつ指定します。書いた関数だけが回路になります。

```elixir
# lib/calc.ex, Calc の下
vector = Nx.template({1024}, :s16)
Nx.Defn.compile(&Calc.sums/2, [vector, vector], compiler: EHLS.NxBoard)
Nx.Defn.compile(&Calc.bill/2, [vector, vector], compiler: EHLS.NxBoard)
```

```elixir
# config/config.exs
config :nx, :default_defn_options, compiler: EHLS.NxBoard
```

呼び方は、ふつうの Nx と同じです。

```elixir
xs = Nx.tensor([1, 2, 3], type: :s16)
ys = Nx.tensor([10, 20, 30], type: :s16)
Calc.sums(xs, ys)                                           # s32[3]  [11, 22, 33]

prices = Nx.tensor([100, 200], type: :s16)
counts = Nx.tensor([3, 1], type: :s16)
Calc.bill(prices, counts)                                   # s64  500
```

- **指定していない `defn` は、** 今までどおり CPU で計算します。上の `Nx.Defn.compile` の行を消すと、同じ呼び出しが CPU での計算になります。
- **指定した `defn` は、** 必ず回路で計算します。例と違う型や、1,024 個より長いベクトルを渡すと、エラーになります。
- **回路の記述を生成するコンピュータ（開発用）には、** EXLA、`iree-opt`、`mlir-opt` が要ります（[必要なツール](#nx-mlir)）。

この書き方ができるのは、`defn` だけです。ふつうの `def` は、`definstance` で置きます。

#### `definstance` での配置

別のモジュールの `definstance` で置きます。呼ぶときは、テンソルではなくリストを渡します。

```elixir
defmodule Circuits do
  use EHLS

  @spec added(stream(list(s16, 1024)), stream(list(s16, 1024))) :: stream(list(s17))
  definstance added(xs, ys), do: zip_with(xs, ys, &Calc.sums/2)

  @spec bills(stream(list(s16, 1024)), stream(list(s16, 1024))) :: stream(s42)
  definstance bills(prices, counts), do: zip_with(prices, counts, &Calc.bill/2)
end
```

```elixir
Circuits.added([[1, 2, 3]], [[10, 20, 30]])                 # [[11, 22, 33]]
Circuits.bills([[100, 200], [50]], [[3, 1], [4]])           # [500, 200]
```

回路では、ベクトルは[リスト](#lists)として 1 要素ずつ送られます。

### Nx との違い

- **幅が足りないと、コンパイルが止まります。** `x + y` のままだと、`s16` に収まらない値になることがあります。Nx は誤った値のまま続けますが、
  EHLS はコンパイルエラーにします。上の例のように、先に `Nx.as_type` で広げてください。回路の幅は、値が取りうる範囲から決まるので、
  広い型を書いても回路は大きくなりません。
- **ベクトルの長さは、計算に使えません。** `Nx.size` や `Nx.mean` は、コンパイルエラーになります。
- **引数を 2 回以上参照する計算は、** その引数を[ボードのメモリ](#board-memory)から `read(mem, places)` で渡します。最小値を求めてから、
  すべての要素から引くような計算です。ほかのストリームを渡すと、コンパイルが止まります。
- **一度に扱えるベクトルは 2 つまでです。** 長さは同じにします。

<a id="nx-mlir"></a>

### 必要なツール

**`definstance` を書かない方法**では、依存に次の 2 つを加えます。

```elixir
# mix.exs
{:nx, "~> 1.0"},
{:exla, "~> 1.1", runtime: false}
```

Nx はボードでも使うので、`runtime: false` を付けません。EXLA は、回路の記述を生成するときだけ使います。`runtime: false` を付けないと、
開発用のコンピュータ向けの EXLA がファームウェアに入り、`mix firmware` が止まります。

開発用のコンピュータには、次のものも要ります。

- `iree-opt`（Python のパッケージ `iree-base-compiler`。場所は `IREE_OPT` で指定します）
- `mlir-opt`（CIRCT に入っています。`CIRCT_BIN`）
- EXLA をコンパイルする C++ コンパイラ。g++ 13.3 では EXLA 1.1.0 をコンパイルできず、`CXX=clang++-18` ではできました。

先に、`MIX_TARGET` を設定しない端末で `mix compile` をします。`CXX` は、そのときだけ設定します。KR260 向けのビルド（`mix ehls.build` と
`mix firmware`）は、その後です。

**`definstance` で置く方法**では、Nx は、このモジュールをコンパイルするときだけ要ります。

```elixir
# mix.exs
{:nx, "~> 0.12", runtime: false}
```

ボードには要りません。Nx のないところでは、`Calc.Lists.sums([1, 2, 3], [10, 20, 30])` が、回路と同じ結果をリストで返します。
`Calc.sums` は Nx の関数のままで、テンソルを受け取ります。

<a id="shapes"></a>

## タグ付きタプル

ストリームやリストの 1 要素に、いくつかの値をまとめて入れるときは、タプルにします。形の違う値を混ぜるときは、Elixir のメッセージと同じように、
先頭のアトムで見分けます。

```elixir
@type order :: {:buy, u16, u8} | {:cancel, u16} | :none

@spec amount(order) :: s25
def amount({:buy, yen, count}), do: yen * count
def amount({:cancel, yen}), do: -yen
def amount(:none), do: 0

@spec amounts(stream(order)) :: stream(s25)
definstance amounts(orders), do: orders |> map(&amount/1)

amounts([{:buy, 120, 3}, {:cancel, 100}, :none])     # [360, -100, 0]
```

Elixir と違うのは、次の 3 つです。

- **値は、パターンで取り出します。** 形の違う値からは、`elem/2` では取り出せません。
- **値の大小は、比べられません。** `==` は使えます。
- **つなぐ関数どうしは、同じ型にします。** 前の関数の出力と次の関数の入力で、形の並びも同じにします。

型を変えて渡す方法などは、`EHLS` の「Values of several shapes」（英語）にあります。

## ストリーム

<a id="stream-functions"></a>

### ストリーム関数

関数をつないだパイプに名前を付けることもできます。ストリームを受け取る関数（ストリーム関数）で、モジュールに
`import EHLS.Stream` と書いて使います。CPU ではリストを受け取って Elixir のストリームを返すので、回路を作らずに普通のテストで処理を確かめられます。

```elixir
@spec plus_one(u18) :: u19
def plus_one(x), do: x + 1

@spec larger_plus_ones(stream(u32)) :: stream(u19)
def larger_plus_ones(x) do
  x |> map(&larger/1) |> map(&plus_one/1)
end

test "larger_plus_ones" do
  assert Enum.to_list(larger_plus_ones([0x0002_0005, 1])) == [16, 4]
end
```

Body には、次のものを書けます。`definstance` の Body にも、同じものを書けます。

| 書き方 | 意味 |
|---|---|
| `map(&f/1)`、`map(&f(&1, 3))` | 値を 1 つずつ関数に渡す。ほかの引数は、整数か、型を付けた引数（`k :: u8` なら `@spec` に `u8`） |
| `filter(&f/1)` | `f` が真になる値だけを通す |
| `transform(初期値, &f/2)` | 2 つ目の引数を状態として関数を置く（[説明](#state)） |
| `chunk_every(n, k, :discard) \|> map(&f/1)` | n 個の塊を k 個ごとに作り、関数に渡す。`Stream.chunk_every` と同じ（FIR フィルタなど）。`f(w :: tuple(t, n))` は `elem(w, i)` で読む |
| `chunk_every(n) \|> map(&f/1)` | ストリームを n 個ずつのリストに区切り、リストの関数に渡す（[説明](#stream-to-lists)） |
| `concat()` | リストの区切りをなくし、中の値を順に並べる |
| `zip_with(a, b, &f/2)` | 2 つのストリームを 1 つの関数に渡す（[説明](#join)） |
| `y = ...` | ストリームに名前を付ける。2 回使うと分岐になる（[説明](#join)） |
| `x \|> larger_plus_ones()` | ほかのストリーム関数を呼ぶ。別のモジュールの関数なら `x \|> Other.f()` |

次のものは、ストリーム関数にはありません。

| Elixir の書き方 | 代わりの書き方 |
|---|---|
| `Stream.flat_map(fn x -> [x, x] end)` | `transform` の関数で、`{[x, x], s}` を返す（[説明](#output-list)） |
| `Enum.sort()`、`Enum.take(n)` | 終わりのないデータには使えない。CPU で、受け取った結果に使う |
| `Stream.concat(a, b)` | 終わりのないデータの後には、つなげられない |

引数には、複数のストリーム（`stream(t), stream(u)`）や、リストのストリーム（`stream(list(t))`）も取れます。

<a id="state"></a>

### `transform`

#### 状態

Elixir の `Stream.transform/3` と同じく、値と今の状態を受け取り、`{[出力], 次の状態}` を返す関数を渡します。`[出力]` の中の値が、
出力のストリームに流れます。返した状態は、次の要素のときに渡されます。最初の要素に渡されるのが、`transform(0, ...)` の `0`、つまり初期値です。

```elixir
@spec total(u8, u16) :: {[u16], u16}
def total(x, sum) do
  next = sum + x &&& 0xFFFF
  {[next], next}                          # {[出力], 次の状態}
end

@spec totals(stream(u8)) :: stream(u16)
definstance totals(xs), do: xs |> transform(0, &total/2)

totals([1, 2, 3])                         # [1, 3, 6]
```

Elixir と違うのは、次の 2 つです。

- **状態は、次の呼び出しの最初の要素にも渡されます。** 続けて `totals([1])` を呼ぶと、結果は `[7]` です。`totals(:start)` で初期値に戻ります。
- **状態は、CPU から見えません。** 読みたい値は出力にして、`xs |> transform(0, &total/2) |> hold(:sum)` のように `hold` で保ち、`(:value, :sum)` で読みます。

<a id="output-list"></a>

#### 出力しない場合と複数の出力

出力のリストに入れた値の数だけ、ストリームに流れます。`[]` なら何も流れず、`[a, b]` なら 2 つが順に流れます。

値を 2 つずつ足して、和を 1 つ出す例です。1 つ目が来たときは、まだ足す相手がないので、`[]` を返します。

```elixir
@spec pair(u8, {u1, u8}) :: {[u9], {u1, u8}}
def pair(x, {0, _}), do: {[], {1, x}}                # 1 つ目。状態に覚えておく
def pair(x, {_, first}), do: {[first + x], {0, 0}}   # 2 つ目。和を出す

@spec pairs(stream(u8)) :: stream(u9)
definstance pairs(xs), do: xs |> transform({0, 0}, &pair/2)

pairs([1, 2, 3, 4], out: 2)               # [3, 7]
```

| 入力 | 関数が返すリスト | 出力のストリームに流れる値 |
|---|---|---|
| 1 | `[]` | なし |
| 2 | `[3]` | 3 |
| 3 | `[]` | なし |
| 4 | `[7]` | 7 |

このように、出ない場合や 2 つ以上出る場合があるときは、呼ぶときに、受け取る個数を `out:` で指定します（[ストリームの送受信](#out-count)）。

関数の `@spec` には、1 回に出す値の、最も多い個数を書きます。`definstance` の `@spec` は、`stream(u9)` のままです。

| 関数の出力の型 | 例 | 1 つの入力に対して出せる個数 |
|---|---|---|
| `[要素の型]` | `[u9]` | 0 個か 1 個 |
| `list(要素の型, n)` | `list(u8, 16)` | 0 個から n 個まで。n は 64 まで |

リストは `[a, b]`、`[h | t]`、`a ++ b` で作り、`if` の枝ごとに長さが違ってもかまいません。出力は 1 個ずつ順に出ます。
最も速い場合で、1 クロックに 1 個です。計算に何クロックもかかるときや、受け取る側が待たせるときは、遅くなります。

<a id="stream-to-lists"></a>

### リストへの分割（`chunk_every(n)`）

`chunk_every(n)` は、ストリームを n 個ずつのリストに区切ります。リストの関数や、メモリへの `write` に渡すときに使います。

```elixir
@spec threes(stream(s16)) :: stream(s32)
definstance threes(xs), do: xs |> chunk_every(3) |> map(&total/1)    # total/1 は「リスト」の最初の例の関数

threes([1, 2, 3, 4, 5])                   # [6]
threes([10, 20, 30])                      # [19]
```

n 個そろった分だけ、結果が出ます。余った `4, 5` は、次の呼び出しの値とつながります。2 回目の `19` は、4 + 5 + 10 です。ストリームには
終わりがないので、呼び出しの切れ目では区切らないからです。

- **余りも計算したいときは、** リストの関数で `Enum.chunk_every(n)` を使います。リストには終わりがあるので、余りは短いリストになります。
- **余りを捨てて、最初から数え直すときは、** `threes(:stop)`、`threes(:start)` の順に呼びます。
- **ストリーム関数を CPU で直接呼ぶと、** 呼び出しごとに最初から数えます。余りは残りません。

<a id="join"></a>

### 合流、分岐、インスタンスの呼び出し

**2 つのストリームを合わせる:** `zip_with(a, b, &f/2)` は、それぞれから 1 つずつ取って、一緒に関数へ渡します。`mixer(l, r)` が 2 つの値を足す
インスタンスなら、次のようになります。

```elixir
mixer([1, 2], [10, 20])                   # [11, 22]
```

FPGA への 1 回の呼び出しでは、両方に同じ長さを渡します。違うとエラーになります。

回路の中でつないだストリームどうしでは、先に来た値が、相手の値が来るまで待ちます。Elixir のように、短いほうに合わせて残りを捨てることは
ありません。

**1 つのストリームを 2 か所で使う:** `y = ...` でストリームに名前を付け、それを 2 回使うと分岐になります。引数を 2 回使っても同じです。どの要素も、両方の
枝に渡ります。CPU に返るのは最後の式だけで、それより前の式は、ストリームを受け取って終わるもの（シンク）で終えます。

```elixir
@spec tapped(stream(s16)) :: stream(s25)
definstance tapped(x) do
  y = x |> map(&smooth/1)
  y |> map(&low16/1) |> hold(:last)        # 一方の枝は、シンクで終える
  y |> map(&scale(&1, 3))                  # もう一方が、CPU に返る
end
```

**インスタンスの中でインスタンスを呼ぶ:** 呼ぶたびに回路が増えるのではなく、1 つしかない回路への配線になります。そのため、
**1 つのインスタンスを呼べるのは、1 か所だけ**です。2 か所で使うときは、`definstance` を 2 つ書きます。
ほかのインスタンスから呼んだものは、CPU からは呼べなくなります。

```elixir
@spec player(stream(s16)) :: stream(s16)
definstance player(samples) do
  samples |> map(&gain/1) |> fir_hw() |> map(&clip/1)    # fir_hw は、別の definstance
end
```

<a id="latest"></a>

### バックプレッシャーとオーバーラン

ストリームは、1 クロックに 1 要素まで進みます。受け渡しには、送る側の「ある」（valid）と受ける側の「受け取れる」（ready）の 2 本の信号を使い、
両方がそろったクロックでだけ要素が動きます。後ろが遅いと「受け取れる」が落ち、手前へ順に止まっていきます。

これはソースも同じです。どのソースも、「受け取れる」になるまで値を持って待ちます。ただし、データの発生源が外にあると、
待っている間も新しいデータが生まれます。その分はバッファにためます。ためられる量を超えると、あふれた分が失われます（オーバーラン）。

| ソース | 後ろが止まっている間 | 失われるとき |
|---|---|---|
| `ticks` | 次の値を持って待つ | 失われない |
| `usb_bulk_in()` | バッファにため、空くまで USB デバイスに次を求めない | 回路では失われない。データを出し続けるデバイスでは、デバイスの中のバッファがあふれたとき |
| `changes(...)` | いちばん新しい値を持つ | その間に何度も変わったとき。途中の値が失われる |

たとえばラジオの受信機（RTL-SDR）は、電波を受け続けます。長く待たせると、受信機の中のバッファがあふれます。

- **後ろがときどき遅れるだけなら、そのままでかまいません。** 平均で間に合っていれば、遅れた分はバッファが受け止めます。
- **後ろがいつも遅いときは、間に `latest(n)` を置きます。** 間に合わない分は捨てて、新しいデータを渡します。
  n 要素で 1 フレームです。このブロックは、書いているフレーム、最後にそろったフレーム、読んでいるフレームの 3 つを持ちます。
  手前を待たせることはなく、後ろにはフレームを丸ごと渡します。後ろが 1 フレームを終えるたびに、そのときいちばん新しい
  フレームを渡し、待っている間に次のフレームがそろえば、そちらに置き換えます。受信機のデータの FFT と、自分の速さで描く液晶は
  `... |> latest(480) |> map(&draw/1) |> lcd_ops()` のようにつなぎます。CPU ではすべての要素が通り、回路では、
  どのフレームが出るかは時間で決まります。

## CPU との通信

<a id="values"></a>

### 値のインスタンス

引数がどれも `u8` のような値のインスタンス（リストもストリームも受け取らないもの）は、値を受け取って値を返します。引数はいくつでもかまいません。

```elixir
larger_hw(0x0002_0005)              # 15: 引数を書き込み、回路が計算し、その結果が返る
larger_hw(:value)                   # 15: いま保たれている結果をもう一度読む
```

- **何が起きるか:** CPU が引数を回路のレジスタに書き込み、回路が 1 回計算し、結果は次の呼び出しまでレジスタに保たれます。
  呼んだ側は、自分の書き込みの結果を待ちます（回路の中では長くても数十マイクロ秒、AtomVM での呼び出し全体では数ミリ秒）。
- **最新の値だけが意味を持つ:** 値は、最新のものだけが意味を持つもの（音量、設定など）です。回路が計算している間に呼ぶと、
  計算が終わるのを待ちます。いくつも来たら、計算するのは最新のものだけです。`f(v, wait: false)` は、書き込むだけですぐに
  戻ります。
- **ほかのインスタンスから使う:** `definstance` の中で `k_hw(:value)` と書くと、その値への配線になります（[パラメータの接続](#levels)）。
  ほかのモジュールのインスタンスは `Other.k_hw(:value)`、ピンの値は `EHLS.GPIO.read(:switch0)` と書きます。
- **ピンだけなら、インスタンスは要りません。** CPU から `EHLS.GPIO.write(:led0, 1)` で出し、`EHLS.GPIO.read(:button0)` で読みます。

引数がすべて値の `definstance` からは、計算の回路と、その結果を持つレジスタが作られます。**`initial:` は、このレジスタの初期値（リセット値）です。**
起動してから最初に呼び出されるまでは、この値が読めます。書かなければ `0` です。

引数にリストやストリームがあると、このレジスタは作られないので、`initial:` を書くとコンパイルエラーになります。

```elixir
@spec volume(u8) :: u8
definstance volume(k), initial: 1, do: k

volume(:value)                            # 1    まだ呼んでいない
volume(5)
volume(:value)                            # 5
```

この値を音に掛けるなら、CPU が `volume(5)` を呼ぶまでは 1 倍です。`initial:` がなければ 0 倍なので、音が出ません。

結果がタプルなら、`initial:` もタプルで書きます。

```elixir
@spec sum_diff(u8, u8) :: {u9, s9}
def sum_diff(a, b), do: {a + b, a - b}

@spec both(u8, u8) :: {u9, s9}
definstance both(a, b), initial: {0, -1}, do: sum_diff(a, b)

both(:value)                              # {0, -1}    まだ呼んでいない
both(5, 3)                                # {8, 2}
```

FPGA をリセットせずに、アプリケーションだけを入れ替えたときは、前の結果が残ります。`both(:stop)`、`both(:start)` の順に呼ぶと、`initial:` の値に
戻ります。

<a id="levels"></a>

### パラメータの接続

ストリームの要素のほかに引数がある関数は、その引数に何をつなぐかを、配置するときに決めます。つなげるのは、値のインスタンス、
ピン、整数です。

```elixir
@spec scale(s16, u8) :: s25
def scale(x, k), do: x * k

@spec k_hw(u8) :: u8
definstance k_hw(k), initial: 1 do        # CPU が書く値。そのまま返す
  k
end

@spec scaled(stream(s16)) :: stream(s25)
definstance scaled(xs), do: xs |> map(&scale(&1, k_hw(:value)))

scaled([1, 2])                            # [1, 2]
k_hw(10)
scaled([1, 2])                            # [10, 20]
```

`k` は、`xs` の要素を 1 つ受け取るたびに読みます。`k_hw` の値が変わっただけでは、`scaled` は動きません。値が変わったときに
動かしたい処理は、`changes(k_hw(:value)) |> ...` と書きます。変わるたびに、新しい値が 1 つ届くストリームです。

`k_hw(:value)` のように、いつでも今の値を
読める配線を、リファレンスでは**レベル**（level）と呼びます。

<a id="cpu"></a>

### ストリームの送受信

**終わりのあるデータは、リストを受け取り、リストを返す関数で書きます**（[リスト](#lists)）。渡した分の結果が、そのまま返ります。

ストリームのインスタンスを CPU から呼ぶのは、音声のように、**終わりのないデータの続きを、少しずつ渡すとき**です。渡す分をリストにして呼ぶと、
結果もリストで返ります。状態は、次の呼び出しに続きます。

1 つ前の値との平均を出して、値の変化をなだらかにする例です。

```elixir
@spec average(u8, u8) :: {[u8], u8}
def average(x, before), do: {[(before + x) >>> 1], x}    # {[出力], 次の状態}

@spec average_hw(stream(u8)) :: stream(u8)
definstance average_hw(xs), do: xs |> transform(0, &average/2)

average_hw([10, 20])                      # [5, 15]
average_hw([30, 40])                      # [25, 35]    30 は、前の呼び出しの 20 と平均する
```

テストで、ボタンやセンサーの代わりに、決まった値を流すときにも使えます。最初の状態に戻すには、`average_hw(:stop)`、`average_hw(:start)` の順に呼びます。

0.4.0 では、メモリを使う回路の引数は、終わりのあるデータでも `stream(...)` と書きます（[メモリ](#board-memory)）。

<a id="out-count"></a>

#### 受け取る個数（`out:`）

ストリームには終わりがないので、FPGA は「これで全部」と知らせられません。そのため、CPU は受け取る個数を先に決めて、その数がそろうまで待ちます。
入力の数から決まらないときは、呼ぶときに `out:` で指定します。

| 通す関数 | 受け取る個数 | 呼び方 |
|---|---|---|
| `map`、`zip_with`、`chunk_every(n)`、関数が必ず `[y]` を返す `transform` | 入力の数から決まる | `f([1, 2])` |
| 関数が `[]` や `[a, b]` も返す `transform`、`filter`、`concat()`、ブロックパッケージの部品、途中で呼ぶ別の `definstance`（[`player`](#join) など） | `out:` で指定する | `f([1, 2], out: 4)` |

1 つの入力から、いつも 2 つ出す例です。いつも 2 個でも、`out:` が要ります。`list(u16, 2)` は「多くても 2 個」という意味だからです。

```elixir
@spec twice(u8, u1) :: {list(u16, 2), u1}
def twice(x, s), do: {[x, x * 2], s}

@spec twice_hw(stream(u8)) :: stream(u16)
definstance twice_hw(xs), do: xs |> transform(0, &twice/2)

twice_hw([1, 2], out: 4)                  # [1, 2, 2, 4]
```

`filter` のように、いくつ出るか呼ぶ前にわからないときは、残すかどうかの印を値に付けて、`map` で全部返します。出る数が入力と同じになるので、
`out:` は要りません。CPU で、印の付いたものだけを選びます。0.4.0 では、リストの関数でも `Enum.filter` は回路にできないので、同じようにします。

**0.4.0 では、`out:` の数が実際と違うと、次のようになります。**

- **`out:` より少なく出ると、** 5 秒待って時間切れ（`:timeout`）になります。
- **`out:` より多く出ると、** 残りが回路にたまり、次の呼び出しの結果の先頭に混ざります。
- **CPU で動かすときは、** `out:` を無視して全部返します。そのため、`mix test` では間違いが見つかりません。

時間切れになったときや、残りを捨てたいときは、`f(:stop)`、`f(:start)` の順に呼びます。要るのに `out:` を書かなかったときは、FPGA への呼び出しがすぐに
`:out_size_needed` のエラーになります。

0.4.0 の後の版で、FPGA が結果の終わりに印を付けるようにして、`out:` をなくす予定です。

#### ほかの呼び方

待たずに進める呼び方、入れるだけや受け取るだけの呼び方、要素を 1 つずつ入れる方法、速く渡せるバイナリの形は、`EHLS.Pipeline` の
「Calling an instance from the CPU」と「Calling with messages」（英語）にあります。

<a id="buffer"></a>

#### 出力バッファ

**ソースから始まる回路を読むと、呼んだあとのデータではなく、たまっている分から順に返ります。** 回路は、CPU が読む前から動いているからです。

```elixir
definstance logger, buffer: 1024 do       # 1024 要素までためる
  ticks(1000) |> map(&larger/1)
end

logger(:out, 100, as: :list)              # たまっている分から 100 個
```

今からのデータがほしいときは、先に `logger(:stop)`、`logger(:start)` の順に呼びます。たまっている分は捨てられ、初期状態から動きます。

いっぱいになると、ストリームは止まって待ちます。止めずに、入りきらない値を捨てるときは、`overflow: :drop` を付けます。詳しくは、
`EHLS.Pipeline` の「Until it is read」（英語）にあります。

<a id="events"></a>

### イベント

イベントは、値が届いたことをきっかけに、何かをしたいときに使います。ボタンが押されたら画面を変える、LED を切り替える、などです。
値が届くと、CPU のプロセスにはメッセージが送られ、回路ではその値がストリームに流れます。受け取る側は、複数あってもかまいません。

`Phoenix.PubSub` と同じように、トピックを付けて出し、同じトピックを購読して受け取ります。

```elixir
# 出す回路。ボタンが押されるたびに、押された回数を出す
definstance presses do
  changes(:button0, :rising) |> transform(0, &count/2) |> EHLS.PubSub.broadcast(:presses)
end

# 別の回路で受け取る。回数の最下位ビット（low_bit）で、押されるたびに LED を切り替える
definstance lit do
  EHLS.PubSub.subscribe(:presses) |> map(&low_bit/1) |> pin_out(:led0)
end

# CPU のプロセスで受け取る
EHLS.PubSub.subscribe(:presses)                   # GenServer の init/1 などで

def handle_info({:presses, n}, st), do: ...
```

- **出す側は、待ちません。** 値が速く届きすぎて、受け取りが間に合わないと、入りきらないイベントは捨てられます。1 つも失いたくないデータは、ストリームで
  渡してください。届くことを保証する方法は、0.4.0 の後の課題です。
- **CPU からは、イベントを出せません。** CPU から回路を動かすときは、インスタンスを呼んで値を渡します。
- **プロセスが受け取れるのは、** 購読した後のイベントだけです。Tang Primer 25K では、1 つのトピックを同時に購読できるプロセスは、4 つまでです。
- **イベントの値は、32 ビットまでの整数 1 つです。**
- **CPU で動くインスタンスは、** まだイベントを出せません。

値の変化をイベントにする方法は `EHLS.Pipeline` の「Events」に、受け取り方の指定は `EHLS.PubSub` に、インスタンスを
監視ツリーに入れる方法は `EHLS.Server` にあります（どれも英語）。

<a id="pitfalls"></a>

## 注意事項

- **終点の書き忘れ:** パイプがストリームのまま終わると、CPU に返すストリームとして受け付けられます。関数の最後の式が
  戻り値になるのと同じです。読む人がいなければ、すぐに止まります。`mix ehls.compile` が CPU との端の一覧を表示するので、
  そこで気づけます。CPU に返さないなら、`hold(name)` や `run()` で終えます。
- **`:ok` の意味:** 入れるだけの呼び出しが返す `:ok` は、メモリから読み終えたという意味です。音なら、鳴るのはこれからです。
- **順に呼んで止まる:** 大きな入力を入れるだけの呼び出しのあとに、受け取るだけの呼び出しをすると、誰も出力を読まないので
  入力が止まり、時間切れになります。入れて受け取る呼び方か、メッセージを使います。
- **`wait: false` のすぐ後の `:value`:** 回路がまだ計算を終えていなければ、`:value` は前の結果のことがあります。待つ呼び方なら、
  自分の書き込みの結果が返ります。
- **ストリームの途中で値が変わる:** 値につないだ関数は、要素を 1 つ受け取るたびにその値を読むので、変わると次の要素から
  効きます。CPU のストリーム関数は、リスト全体に 1 つの値を使います。両者は、値が変わらない間は一致します。

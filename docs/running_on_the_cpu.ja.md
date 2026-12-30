# CPU と NIF で動かす

[English](running_on_the_cpu.md) | 日本語

`definstance` で書いた処理は、FPGA の回路にするほかに、CPU でも動かせます。CPU での動き方は 2 つです。

| 動き方 | 指定 | 使えるところ |
|---|---|---|
| Elixir のまま動く | `on: :beam` | どこでも（ボードがなくても動く） |
| NIF（C に変換して動かす） | `on: :nif` | AtomVM で動くボード（Tang Primer 25K）。KR260 ではまだ使えない |

NIF は、Elixir から呼べる、C で書いた関数です。C は EHLS が Elixir のコードから作るので、自分で書く必要はありません。
どちらで動かすかは、インスタンスごとに選べます。書き方は、FPGA の回路にするときと同じです。NIF が使えないところ（`mix test` など）では、`on: :nif` と書いたものも Elixir のまま動きます。

## 何も指定しないとき

FPGA があれば回路になり、なければ Elixir のまま CPU で動きます。そのため、同じアプリケーションを、ボードがあってもなくても動かせます。

- **FPGA があるとき**（ボード向けのビルドや、回路を作る `mix ehls.compile`、`mix ehls.sim`）、インスタンスは回路です。
- **ないとき**（`mix test` や `iex -S mix`）、インスタンスはプロセスです。最初の呼び出しで始まり、状態を覚えます。
  呼び方も結果も、回路のときと同じです。

FPGA につながった部品を使うもの（`usb_bulk_in()` や `i2s_out()` など）は、CPU では動きません。CPU で動くソースは `ticks` です。

## インスタンスを NIF にする

`on: :nif` と書きます。

```elixir
@spec totals(stream(u8)) :: stream(u16)
definstance totals(xs), on: :nif do
  xs |> transform(0, &total/2)
end
```

アプリケーション全体の指定は、`config` に書きます。インスタンスに書いた `on:` が優先します。

| 決めること | `config :elixir_hls, ...` | 環境変数 |
|---|---|---|
| FPGA か CPU か | `placement: :fpga` / `:cpu` | `EHLS_PLACEMENT` |
| CPU では NIF か Elixir か | `cpu: :nif` / `:beam` | `EHLS_CPU` |

### どのくらい速くなるか

同じインスタンスを `on: :beam` と `on: :nif` で動かし、Tang Primer 25K の AtomVM で比べました。1 要素あたりの時間です。Elixir のコードも
機械語に変換してあります（1,024 要素のリストを渡し、5 回のうち最速のもの）。

| 処理 | Elixir | NIF |
|---|---|---|
| 足し算、2 倍、合計の 3 段 | 312 µs | 68 µs |
| 16 項の FIR フィルタ（`chunk_every(16, 1, :discard) \|> map(&fir/1)`） | 22.6 ms | 71 µs |

FIR フィルタの Elixir の時間には、計算のほかに、1 要素ごとに 16 個のタプルを作る処理や `Enum.reduce` の処理も含まれます。

AtomVM には、Elixir のコードを機械語へ変換する JIT の機能もあるので、NIF にする効果は限られます。それでも、単純な計算を
繰り返すような処理などでは、効果が出やすくなります。

### FPGA と組み合わせる

FPGA と NIF の両方を使うこともできます。たとえば Tang Primer 25K の USB ホストでは、クロック単位の正確さが要る USB バスの制御を FPGA の回路で、
USB パケットの制御を NIF で実装しています。FPGA がないシステムでは、すべてを NIF にすることもできます。

## モジュールを NIF にする

`definstance` だけでなく、`GenServer` などの普通のモジュールも NIF にできます。`use EHLS, on: :nif` と書きます。

```elixir
defmodule MyApp.Driver do
  use GenServer
  use EHLS, on: :nif

  @impl true
  def handle_call({:get, k}, _from, s), do: {:reply, Map.get(s, k), s}
end
```

コールバックと、そこから呼ぶ関数が C になります。Elixir や OTP のモジュールの関数や `receive` などは、C にはならず、Elixir として動きます。

- **ほかのプロセスを待たせる長さ:** C は、2 ms ごとにほかのプロセスへ順番を譲ります。変えるときは `use EHLS, on: :nif, slice_ms: 5` のように
  書きます。この時間より短い呼び出しは、途中で切られません。
- **サーバー同士の呼び出しを速くする:** `direct: true` と書き、モジュール名で登録したサーバーは、NIF にしたほかのモジュールから、メッセージなしで直接呼ばれます。

詳しくは `EHLS.NIF.Module` にあります。

## 型の幅を超える値に注意する

次の関数に 255 を渡すと、動かす場所で結果が違います。

```elixir
@spec next(u8) :: u8
def next(n), do: n + 1
```

| 動かす場所 | `next(255)` |
|---|---|
| Elixir（`mix test`） | 256 |
| NIF、FPGA | 0 |

一周させたいときは、`n + 1 &&& 0xFF` と書いてください。どこでも 0 になります。

結果が違うのは、`@spec` に `u8` などの型がある関数を、NIF が FPGA と同じ幅で計算するからです。Elixir の整数には幅がありません。
`integer` など普通の型の関数は、NIF でも Elixir と同じ結果です。

幅を超える値は、2 つの方法で見つけられます。

- **`mix ehls.compile --target cpu`** は、型に収まる引数で C と Elixir を比べ、途中で値が幅を超える例を表示します。
- **`EHLS.TypeCheck`** は、アプリのコードが実際に渡す値を、テストで確かめます。`test/test_helper.exs` に 1 行足します。

```elixir
ExUnit.start()
EHLS.TypeCheck.start()
```

NIF になる関数の引数や結果が型の幅を超えると、`mix test` が失敗し、関数名、引数、`@spec` を表示します。関数の書き方は変わりません。
詳しくは `EHLS.TypeCheck` にあります。

## FPGA のインスタンスの一部を CPU で動かす

FPGA に入りきらない大きな関数は、その関数だけを CPU で動かせます。`map` や `transform` に `on: :cpu` と書きます。この関数は NIF になります。

```elixir
definstance radio, overflow: :drop, buffer: 512 do
  usb_bulk_in() |> map(&demod/1) |> transform(0, &level/2, on: :cpu) |> i2s_out()
end

radio(:cpu_start, batch: 8192)             # CPU で動かすプロセスを始める
```

インスタンスは、そこで `radio__pre` と `radio__post` の 2 つの回路に分かれます。間のプロセスが、データをまとめて受け取り、関数を通して、
次の回路に渡します。CPU が追いついているかは `radio(:cpu_stats, pid)` で分かります。`pid` は `radio(:cpu_start, ...)` の返り値です。

決まったペースを守らなければならない処理には向きません。AtomVM は一度に 1 つのプロセスしか動かさないので、数十ミリ秒遅れることがあります。
その間のデータは、前後の回路のバッファ（`buffer:`）にためておく必要があります。

詳しくは `EHLS.Pipeline` の "Stages on the CPU" にあります。

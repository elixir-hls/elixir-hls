# はじめに

Elixir で関数を書き、FPGA に配置して、CPU で動く Elixir から呼ぶところまでです。呼ぶと、FPGA の回路で計算した結果が
返ってきます。まず値を 1 つずつ、次にたくさんの値をストリームとして扱います。ボードに載せる前に、同じ回路を手元の
シミュレーションで確かめます。

どの書き方がどんな回路になるかは、[Elixir の記述とハードウェア](elixir_to_hardware.ja.md)で説明しています。先に読むと、この手順がわかりやすくなります。

このガイドは、次の 2 つのボードで使えます。

| | Sipeed Tang Primer 25K | AMD Kria KR260 |
|---|---|---|
| CPU で Elixir を動かすもの | AtomVM | Nerves（Linux の上の Erlang VM） |
| 回路を作るツール | Gowin IDE | Vivado |
| ボードに送る方法 | `mix ehls.run` | `mix firmware` と `mix burn` / `mix upload` |

違うのは、準備（1 章と 2 章）と、ボードで動かす手順（6 章）です。関数と `definstance` の書き方、シミュレーションでの確かめ方は同じです。
ほかのボードも、そのボードのバックエンド（`EHLS.Backend`）を作れば使えます。

## 1. 必要なもの

**手元で回路を作って確かめるために:**

- Elixir 1.18 以降と、python3。
- シミュレータの Icarus Verilog。Ubuntu / Debian では `sudo apt install iverilog`、macOS では `brew install icarus-verilog`。
- CIRCT 1.160.0（LLVM のプロジェクトの、回路のためのコンパイラ）の 2 つのプログラム、`hlstool` と `mlir-opt`。
  リリースは 1 GB を超えるので、次のようにこの 2 つだけを取り出します（Linux、x86-64）。

```sh
mkdir -p ~/tools/circt-1.160.0/bin
curl -fsSL https://github.com/llvm/circt/releases/download/firtool-1.160.0/circt-full-static-linux-x64.tar.gz |
  tar -xz -C ~/tools/circt-1.160.0/bin --strip-components=2 --wildcards '*/bin/hlstool' '*/bin/mlir-opt'
export CIRCT_BIN=~/tools/circt-1.160.0/bin      # シェルの設定ファイルにも書いておきます
```

**Tang Primer 25K で動かすために:**

- Sipeed Tang Primer 25K と Dock、SDRAM モジュール。
- Gowin IDE、openFPGALoader、Zephyr のワークスペースと SDK。
- ボードの土台 [atomvm-tang25k](https://github.com/elixir-hls/atomvm-tang25k)（LiteX の SoC と AtomVM）のために、
  rebar3 を含む Erlang/OTP、cmake、ninja、gperf。土台そのものはプロジェクトと一緒に入り、`mix ehls.setup`（2 章）で
  用意します。

**KR260 で動かすために:**

- KR260 と microSD カード、LAN のケーブル。ボードのブートファームウェアは 1.08 以降が要ります（確かめ方と更新のしかたは
  [nerves_system_kr260](https://github.com/elixir-hls/nerves_system_kr260#boot-firmware)）。
- Vivado 2024.2 と、`dtc`（Ubuntu / Debian では `sudo apt install device-tree-compiler`）。
- Nerves の開発環境。[Nerves のインストール手順](https://hexdocs.pm/nerves/installation.html)のとおりに用意します。
  手順にある apt のパッケージは、すべて入れます（`libmnl-dev` がないと、2 章の `mix ehls.setup` が途中で止まります）。
  Erlang/OTP は 29 を使います。

## 2. プロジェクト

### Tang Primer 25K

新しいプロジェクトを作る `mix ehls.new` を、最初に一度だけインストールします。ほかに何も必要としない archive です。

```sh
mix archive.install hex ehls_new
```

そのうえで、次のようにします。

```sh
mix ehls.new first_kernel         # Tang Primer 25K 向け（--target tang25k_riscv が既定）
cd first_kernel
mix deps.get
mix ehls.setup                    # マシンに一度だけ: ボードの土台（LiteX、AtomVM。数十分）
```

`mix ehls.setup` は、用意したものを `~/.cache/ehls` に土台の版ごとに置きます。そのマシンのプロジェクトはそれを共有し、
同じ版を使う別のプロジェクトは、用意済みのものをそのまま使います。

できたプロジェクトの `mix.exs` には Tang Primer 25K のターゲットが依存関係として入っていて、Elixir HLS もそれと一緒に入ります。
プロジェクトには、例の `lib/first_kernel.ex` とそのテスト（`mix test`）、ボードまでの手順を書いた README も入っています。

### KR260

KR260 では、ふつうの Nerves のプロジェクトを作り、KR260 と Elixir HLS を加えます。

```sh
mix nerves.new first_kernel
cd first_kernel
```

`mix.exs` を次のように変えます。`...` は、もとからある内容です。

```elixir
  @all_targets [:kr260, ...]          # :kr260 を足す

  def project do
    [
      ...
      erlc_paths: ["build/gen"],        # mix ehls.build が作る hw_kernels.erl の場所
      ...
    ]
  end

  defp deps do
    [
      ...
      # ほかのボードの nerves_system_... の行は、すべて消す
      {:nerves_system_kr260, "~> 0.2.0", runtime: false, targets: :kr260},
      {:ehls_kr260, github: "elixir-hls/ehls_kr260"}
    ]
  end
```

ほかのボードの `nerves_system_...` の行を残すと、`nerves_system_br` の版が合わず、`mix deps.get` が失敗することがあります。

`config/config.exs` の `import Config` の後に、ボードを書きます。

```elixir
config :elixir_hls, target: :kr260
```

`lib/first_kernel/application.ex` で、起動時に FPGA へ回路を読み込むプロセスを加えます。`else` の側の `target_children` です。

```elixir
    defp target_children() do
      [
        {EHLS.Nerves.FPGA, otp_app: :first_kernel}
      ]
    end
```

最後に、`.gitignore` に `/build/` と `/priv/ehls/` を加え、次のようにします。

```sh
mix deps.get
mix ehls.setup                    # マシンに一度だけ: LiteX
```

ここからは、どちらのボードでも同じです。プロジェクトの `lib/` に、自分のモジュールを書いていきます。

## 3. 関数を書く

`lib/first_kernel.ex`:

```elixir
defmodule FirstKernel do
  use EHLS

  # the larger of the two 16-bit halves, times three
  @spec larger(u32) :: u18
  def larger(x) do
    a = x &&& 0xFFFF
    b = x >>> 16
    if a > b, do: a * 3, else: b * 3
  end

  @spec plus_one(u18) :: u19
  def plus_one(x) do
    x + 1
  end

  @spec larger_plus_one(u32) :: u19
  def larger_plus_one(x) do
    plus_one(larger(x))
  end
end
```

どれも、1 つの値を受け取って 1 つの値を返す関数です。`larger_plus_one` はほかの 2 つを呼びます。`@spec` の型は、
回路での値の幅です。`u32` は符号なし 32 ビットで、65,535 × 3 には 18 ビット要ります。型が狭すぎれば、5 の手順で見つかります。

どれも普通の Elixir の関数です。`iex -S mix` で呼べます。

```elixir
iex> FirstKernel.larger(0x0002_0005)
15
iex> FirstKernel.larger_plus_one(0x0002_0005)
16
```

## 4. FPGA に配置する

関数を定義しただけでは、FPGA に回路は置かれません。`definstance` で、関数を実体として FPGA に配置
します。`FirstKernel` に次を加えます。

```elixir
  @spec larger_plus_one_hw(u32) :: u19
  definstance larger_plus_one_hw(x) do
    larger_plus_one(x)
  end
```

引数が 1 つの値（型が `u32` など）のインスタンスは、値を受け取って値を返します。CPU で `larger_plus_one_hw(0x0002_0005)` を呼ぶと、引数が
回路に書き込まれ、回路が計算し、その結果が返ってきます。結果は次に呼ぶまで回路に保たれていて、
`larger_plus_one_hw(:value)` でもう一度読めます。

処理は関数に書き、`definstance` にはその関数を置くのが基本です。

## 5. ボードに載せる前に確かめる

ここは、開発用のコンピュータで実行します。ボードは要りません。

まず、配置したインスタンスを `iex -S mix` で呼んで、結果を見ます。FPGA がないので、インスタンスは CPU の上で、
Elixir の関数として動きます。

```elixir
iex> FirstKernel.larger_plus_one_hw(0x0002_0005)
16
iex> FirstKernel.larger_plus_one_hw(:value)
16
```

次に、回路を作り、関数と同じ結果になるかをシミュレーションで確かめます。

```sh
mix ehls.compile lib/first_kernel.ex     # 回路の記述を生成し、関数ごとに確かめる
mix ehls.sim lib/first_kernel.ex         # 配置したものを、呼んで確かめる
```

`mix ehls.compile` は、CIRCT で関数ごとの回路を SystemVerilog にし、iverilog で関数と比べます。テストは自動で作られます。
入力は境界の値と乱数で、期待値は同じ関数を Elixir で動かした結果です（詳しくは `mix help ehls.compile`）。
`mix ehls.sim` は、配置したものを CPU と同じように使って確かめます。ランダムな値で呼び、前の計算が終わる前に次を
呼ぶことも混ぜて、保たれた結果を 1 つずつ確かめます。最後に出る行の中に、次のような行があります。

```
RESULT first_kernel_larger_plus_one_hw__level: vectors=2011 errors=0 latency=1..1   FirstKernel.larger_plus_one_hw__level (u32 -> u19, 0 state words, static)
RESULT larger_plus_one_hw[0..0]: calls=2000 held=1585 errors=0
```

`errors=0` は、回路が関数と同じ結果を出したということです。合わない回路があると、そこで止まります。

`ticks` や `hold` を使うコードをここで確かめるときは、SoC の指定が要ります（`mix help ehls.compile` の「Without a board」、英語）。

関数をいくつもつなぎ、分岐や合流、リスト、ボードのメモリーのデータを使うインスタンスは、自分で書いた呼び出しで全体をシミュレーションできます。
最後の値が `[{MyApp, :matrix, [xs, ranges, [out: 2]]}, ...]` である Elixir のファイルを用意し、`mix ehls.sim --calls calls.exs lib/my_app.ex` とします。
部品ごとの確認では分からないこと、たとえば途中で止まる回路を、ボードに載せる前に見つけられます（`mix help ehls.sim`）。

## 6. ボードで動かす

### Tang Primer 25K

このボードでは、CPU で AtomVM が動いていて、アプリは AtomVM の決まりどおり `start/0` から始まります。`FirstKernel` に次を加えます。

```elixir
  def start do
    IO.inspect(larger_plus_one_hw(0x0002_0005))
    IO.inspect(larger_plus_one_hw(:value))
  end
```

`config/config.exs` で、ボードで最初に動かすモジュールを `FirstKernel` にします。

```elixir
config :elixir_hls, target: :tang25k_riscv, start: FirstKernel
```

`mix ehls.run` が、回路を FPGA のシステム（SoC）に組み込み、ボードに書き込んで動かします。

```sh
mix ehls.doctor      # 最初に一度: このマシンにあるもの、足りないもの
mix ehls.run         # 回路（mix ehls.compile と同じく確かめる）、SoC（Gowin で数分）、その SoC 用の AtomVM、
                     # アプリを作り、ボードに送って動かし、コンソールを表示する
```

コンソールに、ボードの回路で計算した結果が出ます。3 章で CPU の `larger_plus_one` が返したのと同じです。

```
16
16
```

`mix ehls.run` は、前回から変わったところだけを作り直します。`start/0` だけを変えたときは、アプリだけを作り直し、SoC
は作り直しません。Gowin IDE が自動で見つからないときは、このマシンでの場所を `config/local.exs`
に書きます（どれが必要かは `mix ehls.doctor` が示します）。SoC がタイミングを満たさないときは、
`deps/ehls_tang25k_riscv/scripts/sweep_soc.sh` で配置の設定を探します。ボードの電源を入れた直後や書き込みの直後に
実行が失敗したときは、もう一度実行します。

```sh
mix ehls.console              # ビルドせずにボードのコンソールをもう一度見る（次の mix ehls.run の前に閉じる）
mix ehls.flash --standalone   # SoC とアプリをフラッシュに書く。電源を入れるとアプリが動く
mix ehls.clean                # build/ を消す。次のビルドはすべてを作り直す
```

### KR260

`MIX_TARGET=kr260` を付けると、Mix は KR260 向けに作ります。

```sh
export MIX_TARGET=kr260
mix deps.get
mix ehls.doctor             # 最初に一度: このマシンにあるもの、足りないもの
mix ehls.build              # 回路（mix ehls.compile と同じく確かめる）と、FPGA に書き込むファイル（Vivado）
mix firmware                # 回路とアプリを入れた Nerves のファームウェア
mix burn                    # ファームウェアを microSD カードに書く
```

最初の `mix ehls.build` は、16 スレッドの CPU で 3 分ほどかかりました。それより前に出る `:hw_kernels.pipeline/1 is undefined` という警告は、
問題ありません。このモジュールは `mix ehls.build` が作ります。

`MIX_TARGET` を設定した端末では、`iex -S mix` や `mix test` を使いません。3 章から 5 章の確認は、別の端末でします。

カードを KR260 に入れ、LAN につないで電源を入れます。起動したら、`ssh nerves.local` でボードの IEx に入り、インスタンスを呼びます。
つながらないときは、LAN のケーブルをボードの別の口に差し替えてみてください。`mix nerves.new` が作る設定で使えるのは、`eth0` の口だけです。

```elixir
iex> FirstKernel.larger_plus_one_hw(0x0002_0005)
16
iex> FirstKernel.larger_plus_one_hw(:value)
16
```

ボードの回路で計算した結果です。3 章で CPU の `larger_plus_one` が返したのと同じです。

2 回目からは、カードを抜かずに、LAN から送れます。

```sh
mix ehls.build && mix firmware && mix upload nerves.local
```

`mix ehls.build` は、前回から変わったところだけを作り直します。回路が変わらなければ、Vivado は動きません。

## 7. たくさんの値: ストリーム

値が次々に来るとき（音のサンプル、一定の間隔で読むセンサー）は、回路はそれをストリームとして受け取ります。値は
1 つずつ順に関数を通り、前の値を計算している間に次の値が入ってきます。型が `stream(t)` の引数がストリームで、`map(&f/1)` は
1 つ 1 つの値を `f` に通します。`FirstKernel` に次を加えます。

```elixir
  @spec scale(u19, u8) :: u27
  def scale(x, k) do
    x * k
  end

  # a value the CPU sets: k_hw(10) makes it 10
  @spec k_hw(u8) :: u8
  definstance k_hw(k), initial: 1 do
    k
  end

  # each value through larger_plus_one, then times what k_hw holds
  @spec many_hw(stream(u32)) :: stream(u27)
  definstance many_hw(words) do
    words |> map(&larger_plus_one/1) |> map(&scale(&1, k_hw(:value)))
  end
```

`many_hw` は同じ `larger_plus_one` を配置し、Elixir と同じようにパイプ（`|>`）で `scale` をつないでいます。`scale` の `k`
は `k_hw` の値につながっています。`definstance` の中の `k_hw(:value)` は、CPU で同じ式が値を読むのと同じく、その値への
配線です。リストを渡すとリストが返ります。

**Tang Primer 25K** では、`start/0` を次のようにします。

```elixir
  def start do
    IO.inspect(larger_plus_one_hw(0x0002_0005))
    IO.inspect(larger_plus_one_hw(:value))
    IO.inspect(many_hw([0x0002_0005, 1, 0x0001_0000]))
    k_hw(10)
    IO.inspect(many_hw([0x0002_0005, 1, 0x0001_0000]))
  end
```

もう一度動かします（`mix ehls.run`）。

```
16
16
[16, 4, 4]
[160, 40, 40]
```

**KR260** では、もう一度ボードに送り（6 章）、IEx で呼びます。

```elixir
iex> FirstKernel.larger_plus_one_hw(0x0002_0005)
16
iex> FirstKernel.many_hw([0x0002_0005, 1, 0x0001_0000])
[16, 4, 4]
iex> FirstKernel.k_hw(10)
10
iex> FirstKernel.many_hw([0x0002_0005, 1, 0x0001_0000])
[160, 40, 40]
```

リストの要素が 1 つずつ回路を通りました。`k_hw(10)` の後は、同じストリームが 10 倍で出てきます。リストの代わりに
binary を渡すこともでき、そのときは binary が返ります。

## 次に読むもの

- [Elixir の記述とハードウェア](elixir_to_hardware.ja.md): Elixir のどの書き方が、どんな回路になるか。まだなら、先に読んでください。
- [書き方と決まり](syntax_and_rules.ja.md): 書けるものの一覧、リスト、メモリ、イベント、間違えやすいこと。
- [ハードウェアを記述する Elixir](describing_hardware.ja.md): GPIO や USB のような部品を自分で作る。
- [回路でよく出てくるもの](circuit_examples.ja.md): エッジ検出、波形の生成、ROM、RAM、クロックドメインなどの短い例。
- [ブロックパッケージの作り方](block_packages.ja.md): 作った回路を、名前で使える部品にする。
- リファレンス（英語。HexDocs のモジュールの説明）: `EHLS`（関数に書けるもの: 型、式、状態を持つ関数、メモリ、
  レベル）、`EHLS.Pipeline`（インスタンスと CPU からの呼び出し）、`EHLS.Stream`（インスタンスがつなぐ関数）、`EHLS.Agent`、
  `EHLS.PubSub`（イベント）、`EHLS.Server`、`EHLS.GPIO`、`EHLS.Backend`、`EHLS.NIF.Module`（CPU の上で C として動く
  `GenServer`）、Mix タスク。
- ほかのツールの流れに回路を渡す: `mix ehls.verilog --instance NAME` は、FPGA に置いたインスタンス 1 つを単体の Verilog
  モジュールとして書き出します。`mix ehls.verilog --soc` は、設計全体を CPU を除いた SoC として書き出し、テストベンチで使えます。
- [ehls_tang25k_riscv](https://github.com/elixir-hls/ehls_tang25k_riscv): ボードのスクリプト、タイミング、サンプル。ピンの小さな例は
  [`gpio_demo.ex`](https://github.com/elixir-hls/ehls_tang25k_riscv/blob/main/examples/lib/gpio_demo.ex)（ボードの LED とボタン）。
- [ehls_kr260](https://github.com/elixir-hls/ehls_kr260): KR260 で使えるピンと USB、必要なもの。
- [elixir-hls-fm-radio](https://github.com/elixir-hls/elixir-hls-fm-radio): 動く例。FM ステレオ放送の復調をすべて Elixir で書き、FPGA で
  動かす受信機。

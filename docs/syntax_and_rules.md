# Syntax and rules

English | [日本語](syntax_and_rules.ja.md)

What a function and a `definstance` can hold, and the rules. It is not to be read from the beginning: look up what you need in the table below while
you write. If you are new, read [Elixir code and hardware](elixir_to_hardware.md) first.

| To look up | See |
|---|---|
| The types, expressions and loops of a function | [Function syntax](#in-a-function) |
| What a `definstance` can hold | [`definstance` syntax](#in-a-definstance) |
| Computing on a whole list | [Lists](#lists), [Nx](#nx) |
| Large data | [Memory](#board-memory) |
| Giving no value for an input, or several | [No output, or several](#output-list) |
| Using many past values (a delay line) | [The example of RAM](circuit_examples.md#ram) |
| One state used in several places | [Sharing within a circuit](#agent) |
| Values of different kinds in one stream | [Tagged tuples](#shapes) |
| Another circuit by the value | `EHLS.Pipeline`, "Steps" |
| A pipe with a name, used elsewhere too | [Stream functions](#stream-functions) |
| Joining and splitting streams | [Joining, forking, calling an instance](#join) |
| A function that cannot keep up | [Backpressure and overruns](#latest) |
| Changing a setting from the CPU | [Value instances](#values), [Parameter connections](#levels) |
| Exchanging data with the CPU | [Stream transfers](#cpu), [Events](#events) |
| Something does not work as expected | [Pitfalls](#pitfalls) |

<a id="in-a-function"></a>

## Function syntax

```elixir
@spec larger(u32) :: u18
def larger(x) do
  a = x &&& 0xFFFF
  b = x >>> 16
  if a > b, do: a * 3, else: b * 3
end
```

A type is the width of a value in the circuit: `u18` is an unsigned number of 18 bits, `s16` a signed one of 16. On the CPU a function computes with
Elixir's integers and cuts nothing, so each type is made as wide as its values become. `larger` gives at most 65,535 × 3, which takes 18
bits. Where a value leaves its type and that changes a result, `mix ehls.compile` stops with it, `65536 is outside u16`: make the type wider,
or write the wrap, `n + 1 &&& 0xFFFF` or `signed(x, 16)`.

| Kind | What can be written |
|---|---|
| Types | `u1`..`u64` (unsigned), `s1`..`s64` (signed) and tuples of them; the argument and the result up to 64 bits |
| Values of several shapes | `{:add, u32, u32} \| {:keep, u32} \| :none` in the `@spec` of a `def`: an atom of its own first in each, or alone. Taken apart by clauses, `case` or a `fn`'s clauses, made as a result ([tagged tuples](#shapes)) |
| Expressions | `+ - *`, `&&& \|\|\| ^^^` (or `bxor/2`), shifts (by a constant or an unsigned value; `x <<< k` keeps every bit, as in Elixir, so it is up to `x`'s bits plus the largest amount `k`'s type allows: narrow `k` when that passes 64), comparisons, `and or not`, `abs`, `max`, `min`, tuples, `signed(x, n)` / `unsigned(x, n)` |
| Choices | `if`, `case`, `cond`, several clauses with patterns and guards (the last one matching everything); a pattern may name a module attribute holding an integer, a boolean or a tuple of them (read when the module ends) |
| Calls | other functions with such a `@spec`, of the module or of another module of `use EHLS` (expanded where called), in a pipe too: `x \|> f() \|> g(1)` |
| Loops | `for k <- a..b, reduce:` with a fixed range (one circuit used again) and `Enum.reduce(a..b, ...)` (unrolled) |
| Tables | `Enum.at(@t, i)` (a list of integers in a module attribute) |
| Anonymous functions | `fn x, sum -> sum + x end` or `&(&1 + 1)` as an argument of an `Enum` function; not put into a variable and called later |

What a function of lists can hold is in [Lists](#lists), and what works on streams, such as `map` and `transform`, in [Stream functions](#stream-functions).

**What cannot:** division (`div`, `rem`, `/`), floats, lists (except [an output list](#output-list) and [functions of lists](#lists)), maps, strings, atoms (except in values of several shapes), functions of other modules (except
`Enum.reduce` over a range, and those with such a `@spec` of another module of `use EHLS`), a function calling itself,
exceptions, I/O, processes and messages. A value wired into an instance ([Parameter connections](#levels)) is up to 32 bits, as is each value of an `EHLS.Agent` with a name; the other values up to 64.

**Mind equal names:** where you use a function of another module (`Other.f(x)`), a function of one name in both modules is a compile error.
The details are in `EHLS`, "Calls".

<a id="in-a-definstance"></a>

## `definstance` syntax

`definstance` **makes one circuit in the FPGA**.

Defining a function with `def` makes no hardware. The function is the drawing, and `definstance` builds the real thing from it.

```elixir
@spec price(u16, u8) :: u24
def price(yen, count), do: yen * count             # the drawing: no circuit from this alone

@spec shop_a(u16, u8) :: u24
definstance shop_a(yen, count) do                  # one circuit
  price(yen, count)
end

@spec shop_b(u16, u8) :: u24
definstance shop_b(yen, count) do                  # another one, from the same drawing
  price(yen, count)
end

shop_a(120, 3)     # 360
shop_b(200, 2)     # 400
```

`shop_a` and `shop_b` are separate circuits. Each has its own multiplier, and both can work at the same time.

Its other role is to be **the place for what only hardware has**: pins and USB, a clock at a steady rate, wires between circuits
([the list](#only-in-definstance)). A `def` runs on the CPU too, so it holds only the computation.

On the KR260, an Nx `defn` can be computed in the FPGA with no `definstance` written. The compiler then makes the circuit for you
([explained](#nx)).

### Basic syntax

The types are in a `@spec`, as with `def`.

```elixir
@spec name(types of the arguments) :: type of the result
definstance name(arguments), options do
  body
end
```

The type of an argument decides what is passed.

| Type | Example | What is passed |
|---|---|---|
| type of a value | `u16`, `{s16, s16}` | one value |
| `list(element type)` | `list(u8)`, `list({s16, s16})` | one list, of any length |
| `list(element type, longest length)` | `list(s16, 1024)` | one list, which the function may read more than once ([explained](#lists)) |
| `stream(element type)` | `stream(u8)`, `stream(list(u8))` | a stream: a list of its elements, in order |
| `memory` | `memory` | the board's memory, passed in an `Agent` (KR260 only, [explained](#board-memory)) |

The type of a value is an integer, `u1` to `u64` or `s1` to `s64`, or a tuple such as `{s16, s16}`. The elements of lists and streams may be
[tagged tuples](#shapes) too, and those of a stream may be lists. Any type can be given a name, as in `@type point :: {s16, s16}`.

- **The result** has the same types, except `memory`. That of one that gives nothing and ends in `write`, `hold`, `run` or `broadcast` is `:ok`.
- **Without arguments** there is no `@spec`: `definstance clock(), do: ticks(1000) |> map(&low/1)`.
- **The types agree with those of the functions inside.** A difference that changes no value, such as a `u8` into a `u16`, is allowed. What goes to a function
  of a `list(t, n)` is written `list(t, n)` in the `@spec` too, or `stream(list(t, n))` for a stream.
- **A stream cannot come together with single values or lists.** Lists and single values can come together.

Options are written only when needed.

| Key | Example | Meaning |
|---|---|---|
| `on:` | `on: :cpu` | Where it runs: `:fpga` or `:cpu`. Without it, the FPGA on a board that has one, the CPU where there is none (`mix test`) |
| `initial:` | `initial: 3` | The initial value of the register that holds the result. Only where every argument is a value ([explained](#values)) |
| `buffer:` | `buffer: 1024` | How many elements gather before the CPU reads. Only where the result is a stream ([explained](#buffer)) |
| `overflow:` | `overflow: :drop` | What happens when there is no more room: `:wait` (waits, as without it) or `:drop` (drops). Only where the result is a stream ([explained](#buffer)) |

### What the body can hold

The body of a `definstance` that takes values or lists is a calculation, as in a `def`. The body of one that takes streams, or has no arguments, is a pipe
that joins functions.

**Write the calculation in a `def` with a `@spec`, and use that in the body.** Written so, it works whatever the arguments are.

```elixir
@spec double(u8) :: u9
def double(x), do: x * 2

@spec sum(list(u8)) :: u32
def sum(xs), do: Enum.reduce(xs, 0, fn x, acc -> acc + x end)

@spec double_hw(u8) :: u9
definstance double_hw(x), do: double(x)             # a value: call it

@spec sum_hw(list(u8)) :: u32
definstance sum_hw(xs), do: sum(xs)                 # a list: call it

@spec doubles_hw(stream(u8)) :: stream(u9)
definstance doubles_hw(xs), do: xs |> map(&double/1)  # a stream: give it to map
```

What a [stream function](#stream-functions) holds (`map`, `transform`, `zip_with`, `chunk_every`, ...) can be written in the body of streams as it is.

**In 0.4.0 some calculations cannot be written directly in the body.** Put them in a function, as above.

| Arguments | Works | Compile error |
|---|---|---|
| values | `x * 2 + 1`, `if`, `y = x + 1`, `half(double(x))` | `x \|> double() \|> half()` |
| lists | `xs \|> sum() \|> half()`, `s = sum(xs)` | `sum(xs) + 1`, `if`, `Enum.map(xs, &double/1)` |
| streams, or no arguments | `xs \|> map(&double/1)`, `ys = xs \|> map(&double/1)` | `xs \|> map(&(&1 * 2))` |

<a id="only-in-definstance"></a>

These can be written only in the body of a `definstance`:

| Kind | Written |
|---|---|
| devices | the board's parts: `changes(pin, edge)`, `sample(pin)`, `pin_out(pin)`, `usb_bulk_in()`, `i2s_out()`, ... |
| built-in hardware functions | `ticks(rate)`, `hold(name)`, `run()`, `latest(n)` ([the list](#hardware-functions)) |
| wires to other instances | `x \|> other_hw()` ([explained](#join)), `map(&f(&1, k_hw(:value)))` ([explained](#levels)), `flat_map(fn {:add, x, y} -> add_hw([x], [y]); ... end)` (explained in `EHLS.Pipeline`, "Steps") |
| memory operations | the board's memory: `read(mem, ranges)`, `write(mem, ranges, lists)`, `each(steps, fn step -> ... end)` ([explained](#board-memory))<br>a value held in the circuit: `x \|> EHLS.Agent.update(n, &f/2)` ([explained](#agent)) |

The output of a function in the pipe and the input of the next one must agree in type. A narrowing that would change a value stops the compile.

The rules in more detail: `EHLS` (what a function can hold) and `EHLS.Pipeline` (what a `definstance` can place, calling it from
the CPU).

<a id="hardware-functions"></a>

#### Built-in hardware functions

Functions that can be used in a `definstance` without being declared. Those of pins and USB need their block package named first, in
`use EHLS, blocks: [...]`; these four do not.

| Function | Example | Meaning |
|---|---|---|
| `ticks(rate)` | `ticks(1000) \|> ...` | gives a value `rate` times a second |
| `hold(name)` | `... \|> hold(:level)` | keeps the last value that came, for the CPU to read at any time |
| `run()` | `... \|> run()` | drops the values that come; put it last where no output is needed |
| `latest(n)` | `... \|> latest(480) \|> ...` | hands on new data, `n` elements at a time, and drops what there is no time for ([explained](#latest)) |

<a id="lists"></a>

## Lists

### How a list differs from a stream

A list is a row of values that ends. A function takes the whole list, computes to its last value and then gives one result. For computing, begin with lists.

A stream is a row of values without an end. It is for data that does not stop, such as a button's or a sensor's. A function placed with `map` or `transform`
takes the values one at a time. Each time a value arrives, it runs and updates the result. Which value is the last is not known, so it does not wait
for all of them: it gives the result so far, one after the other.

| | List | Stream |
|---|---|---|
| An end | yes | no |
| The function gets | one list | one value |
| The total of `1, 2, 3` | `6`: once, at the end | `1, 3, 6`: the total so far, again and again |
| When more data follows | begins again from the initial value | a function with a state goes on from where it was |
| What is over after parts of three | a shorter last part | goes on with the values that come next ([explained](#stream-to-lists)) |

In the circuit the values of a list arrive one after the other too. The last one carries a mark, and there the function can give its result.

The `definstance` is called as the function in it, and has the same `@spec`.

```elixir
@spec add(s16, s32) :: s32
def add(x, sum), do: sum + x

@spec total(list(s16)) :: s32
def total(xs), do: Enum.reduce(xs, 0, &add/2)

@spec total_hw(list(s16)) :: s32
definstance total_hw(xs), do: total(xs)

total_hw([1, 2, 3])                       # 6
```

`0` is the initial value, and each call adds up from `0`.

### When a function reads a list more than once

This example finds the smallest value of a list and then subtracts it from every element. The smallest is known only after the last element, so
the subtraction reads the list from its first element again. The function reads the whole list twice.

```elixir
@spec smaller(s16, s16) :: s16
def smaller(x, least), do: min(x, least)

@spec from_least(list(s16, 1024)) :: list(s17)
def from_least(xs) do
  least = Enum.reduce(xs, 32_767, &smaller/2)   # the first reading
  Enum.map(xs, &(&1 - least))                   # the second reading
end

@spec heights(list(s16, 1024)) :: list(s17)
definstance heights(xs), do: from_least(xs)

heights([5, 3, 9])                        # [2, 0, 6]
```

In such a case, say how long the list may be, as in `list(s16, 1024)`. The circuit needs a place to store the list for the second reading.

A list is sent to the circuit of the function one element at a time. The whole list is not handed over at once. Unless it is stored, the value of
an element can be read only once, when it arrives. The size of the place is settled when the circuit is made, so data of unknown size cannot be
stored.

| Type | An element can be read | Room to store | Length of the list |
|---|---|---|---|
| `list(t)` | once, when it arrives | none | any |
| `list(t, n)` | more than once | for `n` elements | up to `n` |

`n` is a maximum. A list of any length up to `n` will do, and the lists may differ in length. A total only adds each value as it comes, which is
one reading, so `list(t)` is enough.

Mind these:

- With `list(t)` for a list read more than once, the compile stops and says why.
- Do not give a list longer than `n`. On the CPU it does not stop: the longer list is computed as it is.
- Two lists used together, with `Enum.zip_with` or `Enum.zip_reduce`, have each element read once. Both can be `list(t)`.
- The first result of `from_least` comes out only after the last value of the list went in. So a stream cannot be forked, sent through such a
  function on one branch, and joined again with `zip_with`.
- To give the value found as well, put it first: `[least | Enum.map(...)]`. `[value]` is a list of one element.

### An argument cannot be a list of lists

For now, the argument of a function cannot be a list of lists (a two-dimensional array). The elements of a list are numbers or tuples.

Put the rows one after the other into one list, give that, and use `Enum.chunk_every(n)` in the function. From there on it is a list of lists, rows of `n` each,
and you compute with it as such.

Two people buy three goods. How many does each buy? A row is one person.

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

`Enum.concat/1` puts the rows into one list.

Three things can follow `chunk_every`, each joined to it with `|>`:

| What follows | The result |
|---|---|
| `Enum.map(fn row -> ... end)` with one `Enum.reduce` or `Enum.zip_reduce` in it | a value for each row |
| `Enum.flat_map(fn [first \| rest] -> Enum.map(rest, ...) end)` | the first value of the row used to compute the others |
| `Enum.zip_reduce(...)` with a list as the value on the way | [the totals of the columns](#column-totals) |

These are not possible yet:

- Returning a list of lists.
- Giving the result of `chunk_every` a name to use it later.
- Rows of different lengths. Only the last row is shorter, as in Elixir, if fewer values are left.

A row can also be combined with another list. This is what each person pays:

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

The first pays 100 × 1 + 200 × 0 + 50 × 2 = 200, the second 100 × 3 + 200 × 1 + 50 × 0 = 500. The length of a row can be that of a kept list, such as
`length(prices)`. `prices` is read for each row, so it is `list(s16, 256)`. This is the same computation as a matrix times a vector.
### Data parallelism (vectorization)

To go faster, put several values in one element. A list is sent one element at a time, so the same values go over in fewer transfers.

A tuple makes one element of several values. With four in each, there are a quarter of the transfers. The function computes with the four values
together, and the circuit is larger for that.

```elixir
@spec add4({s16, s16, s16, s16}, s40) :: s40
def add4({a, b, c, d}, sum), do: sum + a + b + c + d

@spec total4(list({s16, s16, s16, s16})) :: s40
def total4(xs), do: Enum.reduce(xs, 0, &add4/2)

@spec fast_total(list({s16, s16, s16, s16})) :: s40
definstance fast_total(xs), do: total4(xs)

fast_total([{1, 2, 3, 4}, {5, 6, 7, 8}])  # 36
```

Eight values go over as two elements. One by one it would take eight.

### List patterns

These are the ideas. What follows is how to write each thing.

#### Arguments and results

A `definstance` takes the arguments of the function inside and gives its result.

| Arguments and result | The function | A call of the `definstance` |
|---|---|---|
| gives a list | `@spec doubled(list(s16)) :: list(s17)`<br>`def doubled(xs), do: Enum.map(xs, &double/1)` | `doubles([1, 2, 3])` → `[2, 4, 6]` |
| takes two lists | `@spec bill(list(s16), list(s16)) :: s40`<br>`def bill(prices, counts), do: Enum.zip_reduce(prices, counts, 0, &add_price/3)` | `bills([100, 200], [3, 1])` → `500` |
| takes a list and a single value | `@spec scaled(list(s16), s8) :: list(s24)`<br>`def scaled(xs, k), do: Enum.map(xs, &times(&1, k))` | `scales([1, 2, 3], 10)` → `[10, 20, 30]` |

`double/1` doubles a value and `times/2` multiplies two. `add_price/3` is the function of the example of prices above.

**Where the result is a list of another length than the input, giving the length as `out:` is faster:** `rows(counts, out: 2)`. When the FPGA does not
know how many come out, the result is fetched in several goes.

#### List generation

A value may also say what list it stands for. `for` over a range makes it, in a function that takes no list:

```elixir
# the first element of each of n rows, `step` apart
@spec heads({u24, u16, u8}) :: list(u32)
def heads({at, step, n}), do: for(row <- 0..(n - 1)//1, do: at + row * step)

@spec rows_at({u24, u16, u8}) :: list(u32)
definstance rows_at(spec), do: heads(spec)

rows_at({1000, 100, 3})                   # [1000, 1100, 1200]
```

The elements come one after the other, at best one a clock, and the list may be as long as the range says, or empty. One range, going up by one: write `//1` unless both of its
ends are integers, since `0..-1` counts down in Elixir. `[value | for ... end]` puts a value before them.

<a id="column-totals"></a>

#### Column totals

What `Enum.reduce` carries along for a total is usually one number. A total of each column needs as many as there are columns, so what is carried
along is a list.

Here the orders of two kits say how many parts are needed:

| | screws | springs | gears | orders |
|---|---|---|---|---|
| Kit A | 2 | 1 | 0 | 10 |
| Kit B | 1 | 0 | 4 | 5 |
| Needed | 25 | 10 | 20 | |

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

The circuit keeps the list carried along, `sums`, in the FPGA's memory. It is written so:

- **It begins** with `List.duplicate(value, size)`. `size` is 1 at least, and may be an integer. Where it is an argument, its type says how large the memory
  is: up to 511 places for a `u9`.
- **The `fn` ends** in `Enum.zip_with(row, sums, f)`. `f`'s `@spec` says how wide a place is.
- **An `Enum.map` may follow.** A total of `kits` or `orders` alone, made with `Enum.reduce` before, can be used in this `Enum.map`. It is known only when the
  list has ended, so the rows cannot use it.
- **With a `size` of a few elements** each element takes more than a clock: a place that is read again before it is written waits.

<a id="many-lists"></a>

#### Many lists in one call

To compute the same for many lists, take a `stream(list(t))` and give the lists together. It is one call, and faster than one for each: a small
call takes about 0.07 ms on the KR260 and about 12 ms on the Tang Primer 25K.

```elixir
@spec list_totals(stream(list(s16))) :: stream(s32)
definstance list_totals(lists), do: lists |> map(&total/1)

list_totals([[1, 2, 3], [10, 20]])        # [6, 30]
```

`map` uses `total/1` for each list, and each is added up from `0`.

| Function | Written | Result |
|---|---|---|
| a value from a list | `lists \|> map(&total/1)` | `[6, 30]` |
| a list from a list | `lists \|> map(&doubled/1)` | `[[2, 4, 6], [20, 40]]` |
| the same, without the bounds | `lists \|> map(&doubled/1) \|> concat()` | `[2, 4, 6, 20, 40]` |
| of two lists | `zip_with(prices, counts, &bill/2)` | one for each pair |
| of lists and a value | `zip_with(lists, ks, &scaled/2)` | one for each list; `ks` has one value for each list, an empty one too |

With `concat()` a call to the FPGA says how many elements come out, `out: 5`. On the CPU it may be left out. Without `concat()`, `out:` is the total of
the elements, where an empty list counts as one.

#### Input formats

An empty list may be given too. A list may also be a binary of its elements in the packed format (`EHLS.pack/2`),
`list_totals([<<1, 0, 2, 0>>], as: :binary)`, which the CPU then does not go through. `f(:send, :x, value)` of a single element is not there for lists.

A call of an instance of one list takes `timeout:`, and `out:` and `as: :binary` where the result is a list. `:start` and `:stop` are there too. It cannot
be called inside another instance.

#### Supported `Enum` functions

In a function that takes a list:

| Written | Gives |
|---|---|
| `Enum.map(list, f)` | a list as long |
| `Enum.zip_with(a, b, f)`, `Enum.zip(a, b)` | a list as long as the shorter one |
| `Enum.reduce(list, acc, f)` | one value |
| `Enum.zip_reduce(a, b, acc, f)` | one value, over as many elements as the shorter has |
| `list \|> Enum.chunk_every(n) \|> Enum.map(fn part -> ... end)` | a list of one value for each part: an `Enum.reduce` or `Enum.zip_reduce` of the part. `n` is an integer, or the `length` of a list written `list(t, n)`; the last part may be shorter, as in Elixir. `Enum.chunk_every(n, n, :discard)` gives no shorter one |
| `list \|> Enum.chunk_every(n) \|> Enum.flat_map(fn [first \| rest] -> Enum.map(rest, f) end)` | a list of what each part's first element and each one after it give; none for the first itself. `f`: `fn x -> ... end` or `&...`, which may use `first`. `Enum.map(Enum.with_index(rest), fn {x, i} -> ... end)` as well, `i` from 0. `n` is an integer from 2 on |

`Enum.reduce` and `Enum.zip_reduce` may stand in an expression, `Enum.reduce(part, 0, &add/2) + 1`. The function given is then one with a `@spec`, as
`&add/2`, which says how wide the value carried along is. Where the result is given as it is, a function written in place, `fn x, acc -> ... end`,
will do. `Enum.zip(a, b)` is followed by `Enum.map` or `Enum.reduce`.

<a id="board-memory"></a>

## Memory

**An `Agent` on the CPU's side manages the board's memory.** It is as in Elixir, where an `Agent` holds the
state that processes share. The difference is that the state is in the board's memory, the DDR, where the circuits use it too.

Large data, and what one call computes and a later one needs, go there.

<a id="memory-basic"></a>

### Basic syntax

**Both the CPU and a circuit can read and write the memory, with the same functions, `EHLS.Memory.read` and `EHLS.Memory.write`.** In ordinary code the CPU runs them, and in a
`definstance` the circuit does.

In the example, two lists are put into the memory and added, and the result is written there. To show both, the example has the CPU write the initial values and a circuit update the memory, on purpose.

An instance takes the memory as an argument of the type `memory`.
A place to read or write is `{number, count}`, of the type `{u32, u32}`.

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

Its use is that of any `Agent`: the function given to `Agent.update` or `Agent.get` takes the memory, `mem`.

```elixir
# the Agent holds a memory: 1,000,000 elements, signed values of 16 bits
{:ok, _} = Agent.start_link(fn -> EHLS.Memory.new(:s16, 1_000_000) end, name: Data)

# set initial values in the memory (runs on the CPU)
Agent.update(Data, fn mem ->
  EHLS.Memory.write(mem, [{0, 3}, {100, 3}], [[1, 2, 3], [4, 5, 6]])
  mem
end)

# read from the memory, add, and write the result there (runs in the circuit)
Agent.update(Data, fn mem ->
  Vectors.add(mem, [{0, 3}], [{100, 3}], [{200, 3}])
  mem
end)

# read the result from the memory (runs on the CPU)
Agent.get(Data, &EHLS.Memory.read(&1, [{200, 3}]))     # [[5, 7, 9]]
```

The first `EHLS.Memory.write` writes to two separate places in one go. The list of places, each `{number, count}`, and the list of the values to write are in the same order.

| Place | Values | Result |
|---|---|---|
| `{0, 3}`: three from number 0 | `[1, 2, 3]` | numbers 0, 1 and 2 become 1, 2, 3 |
| `{100, 3}`: three from number 100 | `[4, 5, 6]` | numbers 100, 101 and 102 become 4, 5, 6 |

In a `definstance`, `EHLS.Memory.` can be left out: `read(mem, ...)` and `write(mem, ...)`. The examples from here on are written so. Ordinary code can use the short form too, in a
module with `import EHLS.Memory, only: [read: 2, write: 3]`.

<a id="memory-ranges"></a>

### Reading and writing ranges

**`read` and `write` are given the ranges of the memory to read or write.**

In plain Elixir, `Enum.slice` takes a part of a list that an `Agent` holds. `EHLS.Memory.read` does the same for a memory.

```elixir
# plain Elixir: three from number 20
Agent.get(Numbers, fn list -> Enum.slice(list, 20, 3) end)            # [1, 2, 3]

# a memory of Elixir HLS: three from number 20
Agent.get(Data, fn mem -> EHLS.Memory.read(mem, [{20, 3}]) end)       # [[1, 2, 3]]
```

`Enum.slice` works on the whole list as one value. The board's memory is large, so `read` and `write` move only the ranges that are needed, each in one go.
Any number of ranges can be given, so the result is a list for each.

### Memory patterns

What to write depends on **where the value is shared**. The narrowest comes first.

| Shared | Where the value is kept | Written with | Explanation |
|---|---|---|---|
| 1. from one element to the next, within one `transform` | registers; the FPGA's built-in memory when large | `transform` | the state the function gives is handed over with the next element ([more](#state)) |
| 2. between several functions of one instance | registers | `EHLS.Agent` | the functions update the same state in turn; to become `Agent` in a later version ([more](#agent)) |
| 3. between the CPU and circuits, or circuits called separately | the board's memory | `Agent` and `EHLS.Memory.new` | the `Agent` lets them use it one at a time ([more](#memory-basic)) |
| 4. between the CPU and the circuit of a block package | the FPGA's built-in memory | the CPU `Agent` and `EHLS.Memory.of`, the circuit `read` and `write` | nothing arbitrates between the CPU and the circuit; the circuit's form is **to be removed** ([more](circuit_examples.md#shared-memory)) |
| 5. read from anywhere, written by nobody (the weights of an LLM, say) | the board's memory | `EHLS.Memory.load` | given as an argument, like any other value; **to be removed** ([more](#memory-load)) |

```elixir
# 1. within one transform
xs |> transform(0, &f/2)

# 2. within one instance
{:ok, n} = EHLS.Agent.start_link(0)
xs |> EHLS.Agent.update(n, &f/2)
ys |> EHLS.Agent.update(n, &g/2)

# 3. between the CPU and circuits
Agent.start_link(fn -> EHLS.Memory.new(:s16, 1_000_000) end, name: Data)
Agent.update(Data, fn mem -> Vectors.add(mem, [{0, 3}], [{100, 3}], [{200, 3}]); mem end)

# 4. between the CPU and the circuit of a block package
Agent.start_link(fn -> EHLS.Memory.of(Wave, :samples) end, name: Samples)
Agent.update(Samples, fn mem -> EHLS.Memory.write(mem, [{0, 64}], [wave]); mem end)     # CPU
read(:samples, pos)                                                                     # the circuit

# 5. written by nobody
data = EHLS.Memory.load(EHLS.pack([1, 2, 3], :s16), :s16)
range_totals(data, [{0, 3}])
```

**In 0.4.0 a circuit cannot start reading or writing the board's memory by itself.** Call `Agent.update` on the CPU's side, and call the `definstance` inside it.
The circuit then reads and writes the `mem` it is given, with `read` and `write`. In a later version the circuit's side is to be written with `Agent` too.

`read` gives a list for each place. `write` writes a list to each place and gives `:ok`.

<a id="memory-load"></a>

#### Read-only data

Large data that nobody writes, recorded sound or the weights of an LLM, is loaded into the board's memory with `EHLS.Memory.load`. From then on it is a value like any other, kept in a
variable and given as an argument. As it does not change it needs no `Agent`, and every process may use it.

> **To be removed:** `EHLS.Memory.load` goes away in a version after 0.4.0. An ordinary Elixir value given as an argument will then be enough for a circuit to use it. The details of
> the new form are not decided yet.

```elixir
@spec range_totals(memory, stream({u32, u32})) :: stream(s32)
definstance range_totals(data, ranges) do
  read(data, ranges) |> map(&total/1)     # total/1 is the first function of "Lists"
end

data = EHLS.Memory.load(EHLS.pack([1, 2, 3, 10, 20], :s16), :s16)
range_totals(data, [{0, 3}, {3, 2}])      # [6, 30]
```

What is too large to be one binary comes in pieces, from any enumerable of binaries, with `bytes:` how many there are in all:

```elixir
sound = File.stream!("sound.raw", 2_097_152)
samples = EHLS.Memory.load(sound, :s16, bytes: File.stat!("sound.raw").size)
```

#### Recording a stream

Data that does not stop, as from `ticks`, can be recorded in a memory too. Give the places to write to as a list. With [`chunk_every(100)`](#stream-to-lists) making parts of 100
and three places given, 300 are written and the call ends. The list of places is needed because the data does not stop: something has to say where to end.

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

| Data | Where it is written |
|---|---|
| the first 100 | `{0, 100}`: from number 0 on |
| the next 100 | `{100, 100}`: from number 100 on |
| the 100 after those | `{200, 100}`: from number 200 on |

To record more, call it again. Nothing is recorded between the calls: of the data that arises outside meanwhile, what is more than the buffer holds is lost
([backpressure and overruns](#latest)).

Such an instance runs in the FPGA, not yet on the CPU.

<a id="agent"></a>

### Sharing within a circuit

When several functions of one instance use the same value, an `EHLS.Agent` holds it. This module is what Elixir's `Agent` is, for use inside a circuit. `EHLS.Agent` has an
example.

In 0.4.0 `Agent` and `EHLS.Agent` are used as follows.

| | `Agent` | `EHLS.Agent` |
|---|---|---|
| Written | on the CPU's side | in a `definstance` |
| Holds | anything, [the board's memory](#board-memory) too | a value in the circuit's registers, not the board's memory |
| Shared by | any process | the functions of one instance. With a name, the CPU can read it too |

> **To be unified:** `EHLS.Agent` goes away in a version after 0.4.0, when Elixir's `Agent` can be written inside a circuit too.

### Constraints

**Of an instance**

- **In a `definstance` that uses a memory, the type of every other argument is written `stream(...)`, and there is at least one. The call gives it a list.** In 0.4.0 a value, `u32`
  say, or a `list(...)` cannot be an argument together with a memory. An argument is needed because the circuit works through the elements of the list it is given, one by one, and
  the call ends when all are done. The places to read and write, `[{0, 3}]` and the like, are enough. To give values, make a list of them, one for each place, as `[2, 10]`.
- **A call cannot read what it writes,** because the circuit reads and writes at the same time. Read it in the next call, or in the
  [next step](#memory-steps). A `read` after a `write` to the same
  memory is a compile error. A call whose places to read and write overlap raises in Elixir, and so in `mix ehls.sim --calls`; the circuit on the board does not
  notice.
- **A place beyond the memory raises, and so does a list of another length than its place.** A circuit on the board cannot raise: it reads 0 there and writes
  what fits.
- **Of the boards only the KR260 has it now.** It takes a runtime that gives the circuits a memory (`c:EHLS.Runtime.storage?/0`); with another one the compile stops.

**Of the `Agent`**

- In 0.4.0, `Agent.update`, `Agent.get` and the like in a `definstance` are a compile error.
- Taking `mem` out of the `Agent` and using it elsewhere raises. A `GenServer` may hold it in place of an `Agent`.
- The functions given to it run one after the other. While one runs, no other process changes the memory.
- A function that takes longer than 5 seconds needs a timeout: `Agent.update(Data, fun, :infinity)`.
- An exception ends the `Agent`, and its supervisor starts it anew with a new memory.

### Advanced use

<a id="memory-steps"></a>

#### Steps in a row

`each` goes on through calculations that write to the memory one after the other, in one call. It is explained in `EHLS.Pipeline`, "Steps".

#### Scattered writes

One list may go to several places: `write` then takes a list of ranges for it, and goes on from one into the next. `for` makes such a list from
a value:

```elixir
@spec rows({u24, u16, u32, u8}) :: list({u32, u32})
def rows({at, step, size, n}), do: for(row <- 0..(n - 1)//1, do: {at + row * step, size})

@spec same(list(s16)) :: list(s16)
def same(xs), do: Enum.map(xs, & &1)

@spec spread(memory, stream({u32, u32}), stream({u24, u16, u32, u8})) :: :ok
definstance spread(mem, from, to), do: write(mem, map(to, &rows/1), mem |> read(from) |> map(&same/1))

Agent.update(Data, fn mem ->
  spread(mem, [{0, 6}], [{1000, 100, 2, 3}])  # two at 1000, two at 1100, two at 1200
  mem
end)
```

#### Multiple memories

An instance may have several memories, and write to one more than once. Memories that are used together are one `Agent`'s, `%{model: ..., vectors: ...}`.

#### Writes with a return value

`map(ys, &total/1)` after the `write` gives one value for each list written.

#### Element types

One memory may be read as elements of several types: 16 values at once by one circuit, one by one by another. In an instance an element is what the
function next to `read` or `write` says in its `@spec`; outside, what `new` was given, or a last argument, `EHLS.Memory.read(mem, ranges, :s16)`.
The type given to `new` and the others is an atom, `:s16`. For several values in one element, it is a tuple, `{:u8, :s16}`.

<a id="nx"></a>

## Calculations written with Nx

A calculation on whole lists may be written with [Nx](https://hexdocs.pm/nx)'s `defn` instead of `Enum`.

> **In development.** Only a part of Nx can become a circuit, and names and usage may change. This is what works in 0.4.0.

### Supported features

| What can be done | With |
|---|---|
| Calculate with vectors of integers (tensors of one dimension) | `use EHLS.Nx` |
| Multiply a matrix of integers by a vector, `Nx.dot(weights, x)`, and calculate with the result | `use EHLS.Nx, through: :mlir` |
| Call a `defn` as it is and have the FPGA calculate it, with no `definstance` written (KR260 only) | `EHLS.NxBoard` |
| Calculate the matrix products of a model of floats in the FPGA, and the rest on the CPU (KR260 only) | `EHLS.NxMixed` |

A circuit takes integers only. Anything else, a calculation in floats or a matrix by a matrix for instance, cannot become a circuit.

This chapter is about vectors of integers. Matrices and `EHLS.NxMixed` are in the documentation of the modules `EHLS.Nx`, `EHLS.NxBoard` and `EHLS.NxMixed`.

With vectors of integers these can be written:

| | |
|---|---|
| For each element | `+` `-` `*`, shifts, bit operations, comparisons, `Nx.select`, `Nx.min`, `Nx.max`, `Nx.clip`, `Nx.abs`, `Nx.as_type` |
| One value of a whole vector | `Nx.sum`, `Nx.reduce_max`, `Nx.reduce_min`, `Nx.dot` of two vectors |
| From a fixed table | `Nx.take` |

Division, `if` and `cond` (`Nx.select` in their place), `Nx.sort`, `Nx.argmax` and parts of a vector (`x[0]`) cannot. The compile stops at what cannot
be written and names it. `EHLS.Nx` has the whole list.

### Basic syntax

Write a `defn` with a `@spec` in a module with `use EHLS.Nx`.

```elixir
defmodule Calc do
  use EHLS.Nx

  @spec sums(tensor(s16, {1024}), tensor(s16, {1024})) :: tensor(s17, {1024})
  defn sums(x, y), do: Nx.as_type(x, :s32) + Nx.as_type(y, :s32)

  @spec bill(tensor(s16, {1024}), tensor(s16, {1024})) :: s42
  defn bill(prices, counts), do: Nx.dot(Nx.as_type(prices, :s64), Nx.as_type(counts, :s64))
end
```

`tensor(s16, {1024})` is a vector of up to 1,024 elements; a shorter one will do.

There are two ways to have the FPGA calculate it.

#### Running without a `definstance` (KR260 only)

Name each function the FPGA is to calculate, with `Nx.Defn.compile`. Only those become circuits.

```elixir
# lib/calc.ex, below Calc
vector = Nx.template({1024}, :s16)
Nx.Defn.compile(&Calc.sums/2, [vector, vector], compiler: EHLS.NxBoard)
Nx.Defn.compile(&Calc.bill/2, [vector, vector], compiler: EHLS.NxBoard)
```

```elixir
# config/config.exs
config :nx, :default_defn_options, compiler: EHLS.NxBoard
```

They are called as any function of Nx:

```elixir
xs = Nx.tensor([1, 2, 3], type: :s16)
ys = Nx.tensor([10, 20, 30], type: :s16)
Calc.sums(xs, ys)                                           # s32[3]  [11, 22, 33]

prices = Nx.tensor([100, 200], type: :s16)
counts = Nx.tensor([3, 1], type: :s16)
Calc.bill(prices, counts)                                   # s64  500
```

- **A `defn` that is not named** is calculated on the CPU as before. Without the lines of `Nx.Defn.compile` above, the same calls are calculated on the CPU.
- **A `defn` that is named** is always calculated by its circuit. Another type than in the example, or more than 1,024 elements, is an error.
- **The computer you develop on** needs EXLA, `iree-opt` and `mlir-opt` ([what is needed](#nx-mlir)).

Only a `defn` can be used so. An ordinary `def` is placed by a `definstance`.

#### Placement by a `definstance`

A `definstance` of another module places it. It is called with lists, not tensors.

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

In the circuit a vector is a [list](#lists), sent one element at a time.

### Differences from Nx

- **A width too small stops the compile.** `x + y` as it is may leave `s16`. Nx goes on with a wrong value; EHLS gives a compile error. Widen
  first with `Nx.as_type`, as above. The circuit is as wide as the values can become, so a wide type does not make it larger.
- **The length of a vector cannot be used in the calculation.** `Nx.size` and `Nx.mean` are compile errors.
- **An argument read more than once,** as when the smallest value is found and then subtracted from every element, is given from the
  [board's memory](#board-memory), `read(mem, places)`. With another stream there the compile stops.
- **Two vectors at a time at most,** of one length.

<a id="nx-mlir"></a>

### Required tools

**With no `definstance`**, add these two dependencies:

```elixir
# mix.exs
{:nx, "~> 1.0"},
{:exla, "~> 1.1", runtime: false}
```

The board uses Nx too, so it has no `runtime: false`. EXLA is only used while the circuits are made. Without `runtime: false` the EXLA of the computer you develop on goes into the
firmware, and `mix firmware` stops.

The computer you develop on also needs:

- `iree-opt`, of the Python package `iree-base-compiler`; `IREE_OPT` says where it is
- `mlir-opt`, which comes with CIRCT; `CIRCT_BIN`
- a C++ compiler for EXLA. EXLA 1.1.0 did not compile with g++ 13.3, and did with `CXX=clang++-18`.

First run `mix compile` in a terminal without `MIX_TARGET`, and set `CXX` for that alone. The builds for the KR260, `mix ehls.build` and `mix firmware`, come after it.

**With a `definstance`**, Nx is needed only where this module is compiled:

```elixir
# mix.exs
{:nx, "~> 0.12", runtime: false}
```

The board does not need it. Where there is no Nx, `Calc.Lists.sums([1, 2, 3], [10, 20, 30])` gives over lists what the circuit gives. `Calc.sums` stays a
function of Nx and takes tensors.

<a id="shapes"></a>

## Tagged tuples

To put several values into one element of a stream or a list, make them a tuple. To mix values of different shapes, tell them apart by the atom at their
beginning, as messages are in Elixir.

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

Three things differ from Elixir:

- **Take the values out with patterns.** `elem/2` does not work on values of different shapes.
- **Which of two is greater cannot be asked.** `==` can.
- **Functions joined to each other have the same type:** what one gives and the next takes have the same shapes, in the same order.

How to pass a value on as another type, and more, is in `EHLS`, "Values of several shapes".

## Streams

<a id="stream-functions"></a>

### Stream functions

A pipe of functions can have a name of its own: a function taking a stream (a stream function), in a module with `import EHLS.Stream`. On the CPU it
takes a list and gives an Elixir stream, so an ordinary test checks what it computes without making a circuit:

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

These can be in the body, and the same in the body of a `definstance`:

| Written | Means |
|---|---|
| `map(&f/1)`, `map(&f(&1, 3))` | gives the function one value at a time; its other arguments are integers, or arguments with a type (`u8` in the `@spec`) |
| `filter(&f/1)` | passes only the values for which `f` is true |
| `transform(initial, &f/2)` | places a function with its second argument as the state ([explained](#state)) |
| `chunk_every(n, k, :discard) \|> map(&f/1)` | a function of n elements, a chunk every k, as `Stream.chunk_every` (an FIR filter, say); `f(w :: tuple(t, n))` reads `elem(w, i)` |
| `chunk_every(n) \|> map(&f/1)` | cuts the stream into lists of n for a function of lists ([explained](#stream-to-lists)) |
| `concat()` | takes away the bounds of the lists: their values, in order |
| `zip_with(a, b, &f/2)` | two streams into one function ([explained](#join)) |
| `y = ...` | names a stream; used twice it is a fork ([explained](#join)) |
| `x \|> larger_plus_ones()` | calls another stream function; one of another module is `x \|> Other.f()` |

These are not among the stream functions:

| In Elixir | Instead |
|---|---|
| `Stream.flat_map(fn x -> [x, x] end)` | the function of a `transform` gives `{[x, x], s}` ([explained](#output-list)) |
| `Enum.sort()`, `Enum.take(n)` | not for data without an end; used on the CPU, on the result received |
| `Stream.concat(a, b)` | nothing comes after data without an end |

The arguments may be several streams (`stream(t), stream(u)`) and streams of lists (`stream(list(t))`).

<a id="state"></a>

### `transform`

#### State

As for Elixir's `Stream.transform/3`, the function takes the value and the state now, and gives `{[output], next_state}`. The value in
`[output]` goes into the output stream. The state is handed over with the next element. The first element gets the `0` of `transform(0, ...)`, the initial value.

```elixir
@spec total(u8, u16) :: {[u16], u16}
def total(x, sum) do
  next = sum + x &&& 0xFFFF
  {[next], next}                          # {[output], next_state}
end

@spec totals(stream(u8)) :: stream(u16)
definstance totals(xs), do: xs |> transform(0, &total/2)

totals([1, 2, 3])                         # [1, 3, 6]
```

Two things are not as in Elixir:

- **The first element of the next call gets the state too.** `totals([1])` called next gives `[7]`. `totals(:start)` takes the state back to the initial one.
- **The CPU does not see the state.** Make the value to be read an output, keep it with `hold`, as in `xs |> transform(0, &total/2) |> hold(:sum)`, and read it with `(:value, :sum)`.

<a id="output-list"></a>

#### No output, or several

As many values go into the stream as the output list holds: none for `[]`, two in order for `[a, b]`.

This example adds the values two by two and gives each sum. When the first of two comes there is nothing to add it to yet, so the function returns `[]`.

```elixir
@spec pair(u8, {u1, u8}) :: {[u9], {u1, u8}}
def pair(x, {0, _}), do: {[], {1, x}}                # the first: kept in the state
def pair(x, {_, first}), do: {[first + x], {0, 0}}   # the second: the sum comes out

@spec pairs(stream(u8)) :: stream(u9)
definstance pairs(xs), do: xs |> transform({0, 0}, &pair/2)

pairs([1, 2, 3, 4], out: 2)               # [3, 7]
```

| Input | The list the function returns | What goes into the output stream |
|---|---|---|
| 1 | `[]` | nothing |
| 2 | `[3]` | 3 |
| 3 | `[]` | nothing |
| 4 | `[7]` | 7 |

Where a function gives none for some inputs, or more than one, as here, the call says how many values to take with `out:` ([Stream transfers](#out-count)).

The function's `@spec` says the most values it gives at a time. That of the `definstance` stays `stream(u9)`.

| Type of the function's output | Example | How many for one input |
|---|---|---|
| `[element type]` | `[u9]` | none or one |
| `list(element type, n)` | `list(u8, 16)` | none up to n, n at most 64 |

A list is made with `[a, b]`, `[h | t]` or `a ++ b`, and the branches of an `if` may give different lengths. The values come one after the other, at best
one a clock: slower where the calculation takes several clocks, or where what takes them makes them wait.

<a id="stream-to-lists"></a>

### Splitting into lists (`chunk_every(n)`)

`chunk_every(n)` cuts a stream into lists of n values, for a function of lists or a `write` into a memory.

```elixir
@spec threes(stream(s16)) :: stream(s32)
definstance threes(xs), do: xs |> chunk_every(3) |> map(&total/1)    # total/1 is the first function of "Lists"

threes([1, 2, 3, 4, 5])                   # [6]
threes([10, 20, 30])                      # [19]
```

A result comes for each three that are complete. The `4, 5` left over go on with the values of the next call: the `19` is 4 + 5 + 10. A stream has no
end, so where a call ends is no bound.

- **To compute what is left over too,** use `Enum.chunk_every(n)` in a function of lists. A list has an end, so what is left is a shorter list.
- **To drop what is left and count anew,** call `threes(:stop)`, then `threes(:start)`.
- **A stream function called directly on the CPU** counts from the beginning at each call. Nothing is left over from the one before.

<a id="join"></a>

### Joining, forking, calling an instance

**Two streams together:** `zip_with(a, b, &f/2)` takes one element of each and gives both to the function. With `mixer(l, r)`, an instance that adds two
values:

```elixir
mixer([1, 2], [10, 20])                   # [11, 22]
```

One call to the FPGA gives both the same length. Different lengths are an error.

Between streams joined inside a circuit, a value that comes first waits for the other's. Unlike in Elixir, nothing is thrown away to match the
shorter one.

**One stream used twice:** `y = ...` names a stream, and a name used twice, or an argument, is a fork: every element goes to each
branch. Only the last expression goes to the CPU; one before it ends in something taking the stream away (a sink):

```elixir
@spec tapped(stream(s16)) :: stream(s25)
definstance tapped(x) do
  y = x |> map(&smooth/1)
  y |> map(&low16/1) |> hold(:last)        # one branch into a sink
  y |> map(&scale(&1, 3))                  # the other, the instance's output
end
```

**An instance called inside an instance:** a call does not make another circuit. It is a wire to the one there is, so **an instance can be called in
one place only**. To use it in two, write two `definstance`. One that another
instance calls can no longer be called from the CPU.

```elixir
@spec player(stream(s16)) :: stream(s16)
definstance player(samples) do
  samples |> map(&gain/1) |> fir_hw() |> map(&clip/1)    # fir_hw is another definstance
end
```

<a id="latest"></a>

### Backpressure and overruns

A stream moves at most one element a clock. Two signals hand an element over: "I have one" (valid) from the sender and "I can take it"
(ready) from the receiver, and it moves only in a clock with both. When what comes after is slow, ready drops, and the parts before it
stop one after another.

A source does the same: every source holds its value until ready. But where the data arises outside, new data goes on arising
meanwhile. It is gathered in a buffer, and once there is more than the buffer holds, the rest is lost (an overrun).

| Source | While what comes after stands still | When data is lost |
|---|---|---|
| `ticks` | holds its next value | never |
| `usb_bulk_in()` | gathers data in a buffer, and does not ask the USB device for more until there is room | not in the circuit; with a device that sends all the time, when the buffer inside the device overflows |
| `changes(...)` | holds the newest value | when there are several changes meanwhile: the values between are lost |

A radio receiver (RTL-SDR), for example, goes on receiving. Kept waiting for long, the buffer inside it overflows.

- **Where what comes after is only late at times, nothing is needed.** If it keeps up on average, the buffer takes up the delay.
- **Where what comes after is always slower, put `latest(n)` between.** It drops what there is no time for and hands on new data. A frame
  is `n` elements. The block keeps the frame being written, the last complete one and the one being read: it never makes the part
  before it wait, and the part after it gets whole frames, the newest complete one each time it has finished the one before (a
  frame complete while another waits replaces it). An FFT of a receiver's data and a display drawing at its own pace are joined so:
  `... |> latest(480) |> map(&draw/1) |> lcd_ops()`. On the CPU every element passes; in the circuit which frames go
  out depends on time.

## Communication with the CPU

<a id="values"></a>

### Value instances

An instance whose arguments are all values such as `u8`, neither lists nor streams, takes values and gives a value. There can be any number of them.

```elixir
larger_hw(0x0002_0005)              # 15: writes the argument, the circuit computes, the call returns its result
larger_hw(:value)                   # 15: the result held now, read again
```

- **What happens:** the CPU writes the argument into the circuit's registers, the circuit computes once, and the result
  is held in a register until the next call. The caller waits for the result of its own write (tens of microseconds at
  most in the circuit; a few milliseconds for the whole call on AtomVM).
- **Only the latest counts:** a value is something of which only its latest matters (a volume, a setting). A call made
  while the circuit computes waits for it; if several come, only the latest is computed. `f(v, wait: false)` writes
  and returns at once.
- **From another instance:** in a `definstance`, `k_hw(:value)` is a wire to the value ([Parameter connections](#levels)).
  An instance of another module is written `Other.k_hw(:value)`; a pin's value, `EHLS.GPIO.read(:switch0)`.
- **Pins alone need no instance.** From the CPU `EHLS.GPIO.write(:led0, 1)` sets one and `EHLS.GPIO.read(:button0)` reads one.

A `definstance` whose arguments are all values becomes a circuit that computes and a register that holds its result. **`initial:` is the initial value (the
reset value) of this register.** It is what is read from the start until the first call. Without it the value is `0`.

With a list or a stream among the arguments there is no such register, so writing `initial:` is a compile error.

```elixir
@spec volume(u8) :: u8
definstance volume(k), initial: 1, do: k

volume(:value)                            # 1    not called yet
volume(5)
volume(:value)                            # 5
```

If sound is multiplied by this value, it is by 1 until the CPU calls `volume(5)`. Without `initial:` it would be by 0, and there would be no sound.

Where the result is a tuple, so is `initial:`.

```elixir
@spec sum_diff(u8, u8) :: {u9, s9}
def sum_diff(a, b), do: {a + b, a - b}

@spec both(u8, u8) :: {u9, s9}
definstance both(a, b), initial: {0, -1}, do: sum_diff(a, b)

both(:value)                              # {0, -1}    not called yet
both(5, 3)                                # {8, 2}
```

When the application is replaced without resetting the FPGA, the previous result stays. `both(:stop)`, then `both(:start)`, brings back the value of
`initial:`.

<a id="levels"></a>

### Parameter connections

When a function has arguments besides the stream's element, the place where it is placed says what each is wired to: an instance
of values, a pin or an integer.

```elixir
@spec scale(s16, u8) :: s25
def scale(x, k), do: x * k

@spec k_hw(u8) :: u8
definstance k_hw(k), initial: 1 do        # a value the CPU sets, given back as it is
  k
end

@spec scaled(stream(s16)) :: stream(s25)
definstance scaled(xs), do: xs |> map(&scale(&1, k_hw(:value)))

scaled([1, 2])                            # [1, 2]
k_hw(10)
scaled([1, 2])                            # [10, 20]
```

`k` is read each time an element of `xs` is taken; a change of `k_hw` alone does not make `scaled` run. What is to
run when the value changes is written `changes(k_hw(:value)) |> ...`, a stream of each new value.

The reference calls a wire such as `k_hw(:value)`, whose value now can be read at any time, a **level**.

<a id="cpu"></a>

### Stream transfers

**For data that has an end, write a function that takes a list and gives a list** ([Lists](#lists)). The result of what you gave comes back as it is.

An instance of streams is called from the CPU to give it **data without an end, such as sound, a part at a time**. Give each part as a list, and its result
comes back as a list. The state goes on into the next call.

Here each value is averaged with the one before it, which smooths the changes.

```elixir
@spec average(u8, u8) :: {[u8], u8}
def average(x, before), do: {[(before + x) >>> 1], x}    # {[output], next_state}

@spec average_hw(stream(u8)) :: stream(u8)
definstance average_hw(xs), do: xs |> transform(0, &average/2)

average_hw([10, 20])                      # [5, 15]
average_hw([30, 40])                      # [25, 35]    30 is averaged with the 20 of the call before
```

It also serves in tests, to give fixed values in place of a button or a sensor. To return to the initial state, call `average_hw(:stop)`, then `average_hw(:start)`.

In 0.4.0 the arguments of a circuit that uses a memory are written `stream(...)` even for data that has an end ([memory](#board-memory)).

<a id="out-count"></a>

#### How many to take (`out:`)

A stream has no end, so the FPGA cannot say "that is all". The CPU therefore settles beforehand how many values to take, and waits until that many have
come. Where the number does not follow from the input, the call gives it as `out:`.

| Through | How many to take | Call |
|---|---|---|
| `map`, `zip_with`, `chunk_every(n)`, a `transform` whose function always gives `[y]` | follows from the input | `f([1, 2])` |
| a `transform` whose function also gives `[]` or `[a, b]`, `filter`, `concat()`, a part of a block package, another `definstance` called on the way (as in [`player`](#join)) | given as `out:` | `f([1, 2], out: 4)` |

Here every input gives two values. Even so `out:` is needed, since `list(u16, 2)` means "at most two".

```elixir
@spec twice(u8, u1) :: {list(u16, 2), u1}
def twice(x, s), do: {[x, x * 2], s}

@spec twice_hw(stream(u8)) :: stream(u16)
definstance twice_hw(xs), do: xs |> transform(0, &twice/2)

twice_hw([1, 2], out: 4)                  # [1, 2, 2, 4]
```

Where you cannot know before the call how many come out, as with `filter`, give each value a mark that says whether to keep it, and return them all with
`map`. As many come out as go in, so `out:` is not needed, and the CPU picks the marked ones. In 0.4.0 do the same in a function of lists, where
`Enum.filter` cannot become a circuit.

**In 0.4.0, when `out:` is not the number that really comes out:**

- **When fewer come out,** the call waits 5 seconds and ends in a `:timeout`.
- **When more come out,** the rest stays in the circuit and comes first in the result of the next call.
- **On the CPU,** `out:` is ignored and everything is returned, so `mix test` does not find the mistake.

After a `:timeout`, or to drop the rest, call `f(:stop)`, then `f(:start)`. Where `out:` is needed and left out, a call to the FPGA raises
`:out_size_needed` at once.

In a version after 0.4.0 the FPGA is to mark the end of a result, and `out:` is to go away.

#### Other calls

Calls that do not wait, calls that only give or only take, giving one element at a time, and binaries, which are faster, are in `EHLS.Pipeline`,
"Calling an instance from the CPU" and "Calling with messages".

<a id="buffer"></a>

#### Output buffers

**Reading a circuit that begins with a source gives what has gathered, oldest first, not what comes after the call.** The circuit has been running since
before the CPU reads.

```elixir
definstance logger, buffer: 1024 do       # gathers up to 1024 elements
  ticks(1000) |> map(&larger/1)
end

logger(:out, 100, as: :list)              # 100 of what has gathered, oldest first
```

For fresh data, call `logger(:stop)`, then `logger(:start)`, first. What has gathered is dropped, and the circuit runs from its initial state.

When the buffer is full, the stream stands still and waits. To keep it going and drop what does not fit, add `overflow: :drop`. More is in
`EHLS.Pipeline`, "Until it is read".

<a id="events"></a>

### Events

Use an event when the arrival of a value is to set something off: a button is pressed, and the screen changes or an LED switches.
When a value arrives, a process on the CPU gets a message, and in a circuit the value comes in a stream. There may be several receivers.

As with `Phoenix.PubSub`, a value is published under a topic, and whoever subscribes to that topic receives it.

```elixir
# the circuit that publishes: at each press, how many there have been
definstance presses do
  changes(:button0, :rising) |> transform(0, &count/2) |> EHLS.PubSub.broadcast(:presses)
end

# another circuit receives them: the lowest bit of the count (low_bit) switches the LED at each press
definstance lit do
  EHLS.PubSub.subscribe(:presses) |> map(&low_bit/1) |> pin_out(:led0)
end

# a process on the CPU receives them
EHLS.PubSub.subscribe(:presses)                   # in a GenServer's init/1, say

def handle_info({:presses, n}, st), do: ...
```

- **The publisher does not wait.** Events that come too fast to be received and do not fit are dropped. Data of which nothing may be lost goes in a stream.
  A way to be sure that they arrive is for after 0.4.0.
- **The CPU cannot publish events.** To set a circuit off from the CPU, call an instance with the value.
- **A process receives** only the events after its subscription. On the Tang Primer 25K up to 4 processes can subscribe to a topic at once.
- **The value of an event** is one integer of up to 32 bits.
- **An instance on the CPU** does not publish events yet.

Making events of a value's changes is in `EHLS.Pipeline`, "Events"; the options for receiving in `EHLS.PubSub`;
an instance in a supervision tree in `EHLS.Server`.

<a id="pitfalls"></a>

## Pitfalls

- **A forgotten sink:** a pipe that ends in a stream is taken as a stream back to the CPU, as a function's last
  expression is its result. Nobody reads it, so it soon stops. `mix ehls.compile` lists the CPU ends, which shows it. If
  nothing is to go back to the CPU, end with `hold(name)` or `run()`.
- **What `:ok` means:** a call that only gives returns `:ok` once the memory has been read. Sound still has to come out.
- **Calling in sequence:** a large input given by a call that only gives, then a call that only takes, stands still:
  nobody reads the output, so the input stops, and the call times out. Use a call that gives and takes, or messages.
- **`wait: false`, then `:value`:** `:value` may still be the previous result, as the circuit has not finished; a call
  that waits gives the result of its own write.
- **A value changing in the middle of a stream:** a function wired to a value reads it at each element, so a change
  takes effect from the next element; on the CPU the same stream function uses one value for the whole list. They agree
  while the value does not change.

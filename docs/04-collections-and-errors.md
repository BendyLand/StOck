# 4. Collections, Errors & Files

[← 3. Data Modeling & Pattern Matching](03-data-and-matching.md) · [Docs Home](README.md) · **Next:** [5. Packages, Testing & Distribution →](05-modules-testing-and-more.md)

StOck comes with a batteries-included standard library so you can manipulate collections, handle missing data or I/O errors without surprise crashes, and read/write files right away.

---

## 1. Everyday Collections

Most standard collections come in **immutable** forms (safe to share freely) and **mutable** forms (great for building results inside a function). All of them are available out of the box without needing imports!

### Immutable: `List`, `Map`, and `Set`

```st
// List: ordered sequence (prepend fast with ::)
val nums = List(10, 20, 30)
val more = 5 :: nums
println(more.filter(_ >= 10).map(_ * 2)) // List(20, 40, 60)

// Map: key-value lookup built with `key -> value` pairs (or `(key, value)` tuples)
val capitals = Map(
	"France" -> "Paris",
	"Japan" -> "Tokyo"
)
println(capitals.get("Japan"))               // Some(Tokyo)
println(capitals.getOrElse("Brazil", "N/A")) // N/A

// Set: unique elements
val tags = Set("cli", "fast", "cli")
println(tags.contains("fast")) // true
println(tags.size)             // 2
```

> **Tip:** `a -> b` constructs a 2-element `(a, b)` tuple anywhere—ideal for `Map("a" -> 1, "b" -> 2)`—`xs*` unpacks any sequence inside collection constructors or variadic calls (e.g. `List(0, nums*, 40)`), and `++` concatenates collections, strings, bytes, and lazy iterators! For custom multi-key sorting, pass a composable `Ordering` to `.sorted(...)`, e.g. `words.sorted(Ordering.by((w: String) => w.length).reverse.thenBy((w: String) => w))`.

### Lazy Streaming Views (`Iterator[T]`)

When processing large files, directory trees, or infinite sequences without allocating intermediate lists, call `.iterator` (or `Iterator.from`, `Iterator.iterate`, `Iterator.unfold`, `Fs.lines`, `Fs.walkDirIter`):

```st
val firstSquares = Iterator.from(1)
	.filter(_ % 2 == 1)
	.map(n => n * n)
	.take(4)
	.toList
println(firstSquares) // List(1, 9, 25, 49)
```

### Mutable Builders: `ArrayBuffer`, `MutableMap`, `MutableSet`

When accumulating items in a loop, use `ArrayBuffer`. In-place mutators (`.append`, `.push`, `.pop`, `.insert`, `.removeAt`, `.clear`) modify the buffer directly, while non-mutating combinators (`.map`, `.filter`, `.distinct`, `.sorted`) preserve the collection type and return a new `ArrayBuffer` (call `.toList` whenever you want an immutable `List` at the end):

```st
val buf = ArrayBuffer.empty[String]
buf.append("first")
buf.append("second")
println(buf.toList) // List(first, second)

val counts = MutableMap.empty[String, Int]
for word <- List("apple", "pear", "apple") do
	val prev = counts.getOrElse(word, 0)
	counts.put(word, prev + 1)

println(counts.getOrElse("apple", 0)) // 2
```

*(Need queues or heaps? StOck also includes `Deque[T]` and `PriorityQueue[T]`—check the [Standard Library Reference](index.html#mod-deque) for details!)*

---

## 2. Missing Values with `Option[T]`

Instead of `null` pointer surprises, functions that might not find a value return **`Option[T]`**, which is either `Some(value)` or `None`:

```st
def findFirstNumber(words: List[String]): Option[Int] =
	for w <- words do
		w.toIntOpt match
			case Some(n) => return Some(n)
			case None    => ()
	None

val found = findFirstNumber(List("skip", "42", "99"))
println(found.getOrElse(0))     // 42
println(found.map(_ + 8))       // Some(50)
```

---

## 3. Recoverable Errors with `Result[T, E]`

Operations that can fail (like parsing user input or opening a file) return **`Result[T, E]`**, which is either `Ok(value)` or `Err(error)`—no hidden exceptions!

```st
def parsePort(raw: String): Result[Int, String] =
	raw.trim.toIntOpt match
		case Some(p) if p >= 1 && p <= 65535 => Ok(p)
		case Some(p) => Err(s"Port out of range: $p")
		case None    => Err(s"Not a valid integer: '$raw'")

parsePort("8080") match
	case Ok(port) => println(s"Listening on $port")
	case Err(msg) => eprintln(s"Config error: $msg")
```

Handy shortcuts on both `Option` and `Result`:
- **`expr?` early-return operator** — unwraps `Some(v)` / `Ok(v)` or immediately unwinds active `defer`s and returns `None` / `Err(e)` from the nearest enclosing `def` or `=>` lambda! *(Inside `xs.map(x => parse(x)?)`, `?` returns from the lambda itself; use a `for` loop when you want `?` to exit the outer `def`.)*
- **Monadic `for ... yield`** — chains multiple `Option`s or `Result`s cleanly without nested `match` blocks:

```st
def parseRange(loRaw: String, hiRaw: String): Result[(Int, Int), String] =
	val lo = parsePort(loRaw)?
	val hi = parsePort(hiRaw)?
	if lo <= hi then Ok((lo, hi)) else Err("lo must be <= hi")

val sumRes =
	for
		a <- parsePort("80")
		b <- parsePort("443")
	yield a + b
println(sumRes) // Ok(523)
```

- `.getOrElse(default)` — unwrap the value or fall back to `default`
- `.map(fn)` / `.flatMap(fn)` — transform the success value if present
- `.unwrap` — extract the value immediately (aborts the program if `None` / `Err`; handy in quick scripts)

---

## 4. Files, Streaming Lines & Guaranteed Cleanup with `defer`

Use `Path` to join file paths cleanly and `Fs` to read, stream, or write files.

When opening a streaming `File` handle (or temporary directory), **`defer`** schedules cleanup code to run automatically at the end of the current block—even if you exit early with `?`, `return`, `break`, or `continue`!

```st
def countNonEmptyLines(filePath: String): Result[Int, IoError] =
	val file = Fs.open(filePath, "r")?
	defer file.close() // Guaranteed to run on Ok or early `?` Err return!

	Ok(file.lines.filter(line => line.trim.nonEmpty).count)
```

For smaller text files, `Fs.readString(path)` and `Fs.writeString(path, content)` handle opening and closing in a single call:

```st
val readmePath = Path.join("docs", "README.md")
Fs.readLines(readmePath) match
	case Ok(lines) => println(s"Read ${lines.length} lines from $readmePath")
	case Err(err)  => eprintln(s"Could not read file: ${err.message}")
```

*(Working with structured configs, archives, CLI flags, sockets, or web APIs? The standard library also includes symmetric typed `Json.encode` / `Json.decode[T]` and `Toml.encode` / `Toml.decode[T]`, `Csv`, `Gzip`/`Zlib`/`Deflate`, `Tar` & `Zip`, `Fs.chmod(path, 0o755)`, `Console.isTty` / `readPassword`, `Process.quote` / `splitCmd`, `Cli.spec`, `Net` (TCP, TLS 1.3, UDP, Unix domain sockets), and `Http` (client + local `Http.serve` / `Http.serveAsync` server)—browse [`index.html`](index.html#stdlib) for examples!)*

---

**Previous:** [← 3. Data Modeling & Pattern Matching](03-data-and-matching.md) · **Next:** [5. Packages, Testing & Distribution →](05-modules-testing-and-more.md)

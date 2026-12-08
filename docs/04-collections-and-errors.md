# 4. Collections, Errors & Files

[← 3. Data Modeling & Pattern Matching](03-data-and-matching.md) · [Docs Home](README.md) · **Next:** [5. Packages, Testing & Bytecode →](05-modules-testing-and-more.md)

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

// Map: key-value lookup built from (key, value) tuple pairs
val capitals = Map(
	("France", "Paris"),
	("Japan", "Tokyo")
)
println(capitals.get("Japan"))               // Some(Tokyo)
println(capitals.getOrElse("Brazil", "N/A")) // N/A

// Set: unique elements
val tags = Set("cli", "fast", "cli")
println(tags.contains("fast")) // true
println(tags.size)             // 2
```

> **Note for Scala/Rust users:** `Map` entries are written as `(key, value)` tuples—for example, `Map(("a", 1), ("b", 2))`.

### Mutable Builders: `ArrayBuffer`, `MutableMap`, `MutableSet`

When accumulating items in a loop, use `ArrayBuffer` (then call `.toList` if you want an immutable result at the end):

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
- `.getOrElse(default)` — unwrap the value or fall back to `default`
- `.map(fn)` / `.flatMap(fn)` — transform the success value if present
- `.unwrap` — extract the value immediately (aborts the program if `None` / `Err`; handy in quick scripts)

---

## 4. Files, Paths & Guaranteed Cleanup with `defer`

Use `Path` to join file paths cleanly and `Fs` to read or write files.

When opening a streaming `File` handle (or temporary directory), **`defer`** schedules cleanup code to run automatically at the end of the current block—even if you exit early with `return`, `break`, or `continue`!

```st
def countNonEmptyLines(filePath: String): Result[Int, IoError] =
	Fs.open(filePath, "r") match
		case Err(e) => Err(e)
		case Ok(file) =>
			defer file.close() // Guaranteed to run when this case block exits!

			var count = 0
			var keepReading = true
			while keepReading do
				file.readLineOpt() match
					case Ok(Some(line)) =>
						if line.trim.nonEmpty then
							count += 1
					case _ =>
						keepReading = false
			Ok(count)
```

For smaller text files, `Fs.readString(path)` and `Fs.writeString(path, content)` handle opening and closing in a single call:

```st
val readmePath = Path.join("docs", "README.md")
Fs.readLines(readmePath) match
	case Ok(lines) => println(s"Read ${lines.length} lines from $readmePath")
	case Err(err)  => eprintln(s"Could not read file: ${err.message}")
```

---

**Previous:** [← 3. Data Modeling & Pattern Matching](03-data-and-matching.md) · **Next:** [5. Packages, Testing & Bytecode →](05-modules-testing-and-more.md)

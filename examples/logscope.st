#!/usr/bin/env stock
// logscope — a small log analyzer written in StOck.
//
// Reads structured application logs such as
//
//   2026-12-01T10:15:02Z INFO  [auth] user=alice ip=10.0.0.4 latency=123ms msg="login ok"
//
// and prints a report: level breakdown, per-component latency percentiles,
// the most frequent error messages, a per-minute traffic histogram, and any
// malformed lines (with file:line references).
//
// Usage:
//   logscope [--top N] [--min-level LEVEL] [--component NAME] [--since ISO8601]
//            [--format text|csv] [--quiet-malformed] <file.log | -> ...
//
// Exit codes: 0 = ok, 1 = ERROR/FATAL entries present (with --fail-on-error), 2 = usage / IO error.

import std.text.{StringBuilder}

// ---------------------------------------------------------------------------
// Model
// ---------------------------------------------------------------------------

enum Level:
	case Debug
	case Info
	case Warn
	case Error
	case Fatal

	def severity: Int =
		this match
			case Level.Debug => 0
			case Level.Info  => 1
			case Level.Warn  => 2
			case Level.Error => 3
			case Level.Fatal => 4

	def name: String =
		this match
			case Level.Debug => "DEBUG"
			case Level.Info  => "INFO"
			case Level.Warn  => "WARN"
			case Level.Error => "ERROR"
			case Level.Fatal => "FATAL"

object Levels:
	val all: List[Level] = List(Level.Debug, Level.Info, Level.Warn, Level.Error, Level.Fatal)

	def parse(raw: String): Option[Level] =
		raw.trim.toUpperCase match
			case "DEBUG" | "TRACE"   => Some(Level.Debug)
			case "INFO"              => Some(Level.Info)
			case "WARN" | "WARNING"  => Some(Level.Warn)
			case "ERROR" | "ERR"     => Some(Level.Error)
			case "FATAL" | "CRIT"    => Some(Level.Fatal)
			case _                   => None

case class LogEntry(
	source: String,
	lineNo: Int,
	timestamp: DateTime,
	level: Level,
	component: String,
	fields: Map[String, String],
	message: String
):
	def latencyMs: Option[Int] =
		fields.get("latency").flatMap(raw =>
			if raw.endsWith("ms") then raw.dropRight(2).toIntOpt
			else if raw.endsWith("s") then raw.dropRight(1).toIntOpt.map(_ * 1000)
			else raw.toIntOpt
		)

	def minuteBucket: String = timestamp.toIso8601.take(16)

case class Malformed(source: String, lineNo: Int, reason: String, text: String)

enum OutputFormat:
	case Text
	case Csv

case class Options(
	files: List[String],
	top: Int,
	minLevel: Level,
	component: Option[String],
	since: Option[DateTime],
	format: OutputFormat,
	showMalformed: Boolean,
	failOnError: Boolean
)

// ---------------------------------------------------------------------------
// Command line parsing
// ---------------------------------------------------------------------------

object Cli:
	val usage: String =
		"usage: logscope [--top N] [--min-level LEVEL] [--component NAME] [--since ISO8601]\n" +
		"                [--format text|csv] [--quiet-malformed] [--fail-on-error] <file.log | -> ..."

	def defaults: Options =
		Options(Nil, 5, Level.Debug, None, None, OutputFormat.Text, true, false)

	def parse(args: List[String]): Result[Options, String] =
		var opts = defaults
		var rest = args
		var error: Option[String] = None
		var files: List[String] = Nil
		while rest.nonEmpty && error.isEmpty do
			val flag = rest.head
			val value = rest.drop(1).headOption
			var consumed = 1
			flag match
				case "--top" =>
					value.flatMap(_.toIntOpt) match
						case Some(n) if n > 0 =>
							opts = opts.copy(top = n)
							consumed = 2
						case _ => error = Some("--top expects a positive integer")
				case "--min-level" =>
					value.flatMap(v => Levels.parse(v)) match
						case Some(lvl) =>
							opts = opts.copy(minLevel = lvl)
							consumed = 2
						case None => error = Some("--min-level expects one of DEBUG, INFO, WARN, ERROR, FATAL")
				case "--component" =>
					value match
						case Some(c) =>
							opts = opts.copy(component = Some(c))
							consumed = 2
						case None => error = Some("--component expects a name")
				case "--since" =>
					value.map(v => DateTime.parseIso8601(v)) match
						case Some(Ok(dt)) =>
							opts = opts.copy(since = Some(dt))
							consumed = 2
						case _ => error = Some("--since expects an ISO-8601 timestamp")
				case "--format" =>
					value match
						case Some("text") =>
							opts = opts.copy(format = OutputFormat.Text)
							consumed = 2
						case Some("csv") =>
							opts = opts.copy(format = OutputFormat.Csv)
							consumed = 2
						case _ => error = Some("--format expects 'text' or 'csv'")
				case "--quiet-malformed" => opts = opts.copy(showMalformed = false)
				case "--fail-on-error"   => opts = opts.copy(failOnError = true)
				case "-h" | "--help"     => error = Some(usage)
				case other =>
					if other.startsWith("--") then error = Some(s"unknown option '$other'")
					else files = other :: files
			rest = rest.drop(consumed)
		error match
			case Some(msg) => Err(msg)
			case None =>
				if files.isEmpty then Err("no input files given\n" + usage)
				else Ok(opts.copy(files = files.reverse))

// ---------------------------------------------------------------------------
// Parsing log lines
// ---------------------------------------------------------------------------

object LineParser:
	// <timestamp> <LEVEL> [component] key=value key="quoted value" ...
	val header: Regex = Regex.mustCompile("^(\\S+)\\s+([A-Za-z]+)\\s+\\[([^\\]]+)\\]\\s*(.*)$")
	val pair: Regex = Regex.mustCompile("([A-Za-z_][A-Za-z0-9_.-]*)=(\"[^\"]*\"|\\S+)")

	def unquote(v: String): String =
		if v.length >= 2 && v.startsWith("\"") && v.endsWith("\"") then v.drop(1).dropRight(1) else v

	def parseFields(body: String): Map[String, String] =
		val pairs = pair.findAll(body).map(m => (m.groups(0), unquote(m.groups(1))))
		Map.fromSeq(pairs)

	def parse(source: String, lineNo: Int, line: String): Result[LogEntry, Malformed] =
		header.findFirst(line) match
			case None => Err(Malformed(source, lineNo, "does not match '<time> <LEVEL> [component] ...'", line))
			case Some(m) =>
				val g = m.groups
				DateTime.parseIso8601(g(0)) match
					case Err(_) => Err(Malformed(source, lineNo, s"bad timestamp '${g(0)}'", line))
					case Ok(ts) =>
						Levels.parse(g(1)) match
							case None => Err(Malformed(source, lineNo, s"unknown level '${g(1)}'", line))
							case Some(level) =>
								val fields = parseFields(g(3))
								val message = fields.getOrElse("msg", g(3))
								Ok(LogEntry(source, lineNo, ts, level, g(2), fields, message))

// ---------------------------------------------------------------------------
// Reading inputs (streaming, with deterministic cleanup)
// ---------------------------------------------------------------------------

case class Loaded(entries: List[LogEntry], malformed: List[Malformed], linesRead: Int)

object Reader:
	def isBlankOrComment(line: String): Boolean =
		val t = line.trim
		t.isEmpty || t.startsWith("#")

	// Appends parsed entries / malformed lines into growable buffers (amortized O(1) per line).
	def consume(source: String, lines: List[String], entries: ArrayBuffer[LogEntry], bad: ArrayBuffer[Malformed]): Int =
		var n = 0
		for line <- lines do
			n += 1
			if !isBlankOrComment(line) then
				LineParser.parse(source, n, line) match
					case Ok(e)  => entries.append(e)
					case Err(m) => bad.append(m)
		n

	// Streams a file line by line; `defer` closes the handle on every exit path.
	def readFile(path: String): Result[List[String], String] =
		Fs.open(path, "r") match
			case Err(e) => Err(s"$path: $e")
			case Ok(fh) =>
				defer fh.close()
				val lines = ArrayBuffer[String]()
				var failure: Option[String] = None
				var done = false
				while !done do
					fh.readLineOpt() match
						case Ok(Some(l)) => lines.append(l)
						case Ok(None)    => done = true
						case Err(e) =>
							failure = Some(s"$path: $e")
							done = true
				failure match
					case Some(msg) => Err(msg)
					case None      => Ok(lines.toList)

	def load(files: List[String]): Result[Loaded, String] =
		val entries = ArrayBuffer[LogEntry]()
		val bad = ArrayBuffer[Malformed]()
		var linesRead = 0
		var failure: Option[String] = None
		for f <- files do
			if failure.isEmpty then
				val lines = if f == "-" then Ok(StdIn.readLines()) else readFile(f)
				lines match
					case Ok(ls) => linesRead += consume(if f == "-" then "<stdin>" else f, ls, entries, bad)
					case Err(msg) => failure = Some(msg)
		failure match
			case Some(msg) => Err(msg)
			case None      => Ok(Loaded(entries.toList, bad.toList, linesRead))

// ---------------------------------------------------------------------------
// Statistics
// ---------------------------------------------------------------------------

case class LatencyStats(count: Int, p50: Int, p95: Int, p99: Int, max: Int, mean: Double)

object Stats:
	def percentile(sorted: List[Int], p: Int): Int =
		if sorted.isEmpty then 0
		else
			val rank = Math.ceil(sorted.length * p / 100.0).toInt
			val idx = Math.max(0, Math.min(sorted.length - 1, rank - 1))
			sorted(idx)

	def latency(samples: List[Int]): LatencyStats =
		val sorted = samples.sorted
		val total = sorted.foldLeft(0)(_ + _)
		val mean = if sorted.isEmpty then 0.0 else total.toDouble / sorted.length
		LatencyStats(sorted.length, percentile(sorted, 50), percentile(sorted, 95), percentile(sorted, 99),
			if sorted.isEmpty then 0 else sorted.last, mean)

	def countBy[K](entries: List[LogEntry], key: LogEntry => K): List[(K, Int)] =
		val counts = MutableMap.empty[K, Int]
		for e <- entries do
			val k = key(e)
			counts(k) = counts.getOrElse(k, 0) + 1
		counts.toList

	def topN(pairs: List[(String, Int)], n: Int): List[(String, Int)] =
		pairs.sortWith((a, b) => if a._2 != b._2 then a._2 > b._2 else a._1 < b._1).take(n)

	def filter(entries: List[LogEntry], opts: Options): List[LogEntry] =
		entries.filter(e =>
			e.level.severity >= opts.minLevel.severity &&
			opts.component.forall(c => c == e.component) &&
			opts.since.forall(s => e.timestamp.unixMillis >= s.unixMillis)
		)

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------

object Render:
	def bar(value: Int, maxValue: Int, width: Int): String =
		if maxValue <= 0 then ""
		else
			val n = Math.max(if value > 0 then 1 else 0, value * width / maxValue)
			"#".repeat(n)

	def pct(part: Int, whole: Int): String =
		if whole == 0 then "0.0%"
		else StdOut.format("%.1f%%", part * 100.0 / whole)

	def table(headers: List[String], rows: List[List[String]]): String =
		val widths = headers.zipWithIndex.map((h, i) =>
			rows.foldLeft(h.length)((w, r) => Math.max(w, r(i).length))
		)
		val sb = StringBuilder()
		def line(cells: List[String]): Unit =
			val padded = cells.zipWithIndex.map((c, i) =>
				if i == 0 || headers(i) == "" then c.padRight(widths(i), ' ') else c.padLeft(widths(i), ' ')
			)
			sb.append("  " + padded.mkString("  ").trimEnd + "\n")
		line(headers)
		line(widths.map(w => "-".repeat(w)))
		for r <- rows do line(r)
		sb.toString

	def csvEscape(v: String): String =
		if v.contains(",") || v.contains("\"") then "\"" + v.replace("\"", "\"\"") + "\"" else v

	def text(opts: Options, loaded: Loaded, entries: List[LogEntry]): String =
		val out = StringBuilder()
		val total = entries.length
		val files = opts.files.mkString(", ")
		out.append(s"logscope report — ${loaded.linesRead} line(s) read from $files\n")
		out.append(s"  entries analysed: $total (malformed: ${loaded.malformed.length})\n")
		if entries.nonEmpty then
			val first = entries.minBy(_.timestamp.unixMillis).timestamp.toIso8601
			val last = entries.maxBy(_.timestamp.unixMillis).timestamp.toIso8601
			out.append(s"  time range:       $first .. $last\n")

		// Levels
		out.append("\nLevels\n")
		val byLevel = Stats.countBy(entries, _.level.name).toMap
		val maxLevel = byLevel.values.foldLeft(0)((m, v) => Math.max(m, v))
		val levelRows = for lvl <- Levels.all yield
			val n = byLevel.getOrElse(lvl.name, 0)
			List(lvl.name, n.toString, pct(n, total), bar(n, maxLevel, 30))
		out.append(table(List("level", "count", "share", ""), levelRows))

		// Components with latency percentiles
		out.append("\nComponents\n")
		val byComponent = entries.groupBy(_.component).toList.sortBy(_._1)
		val compRows = byComponent.map((name, es) =>
			val lat = Stats.latency(es.flatMap(_.latencyMs.toList))
			val errors = es.count(_.level.severity >= Level.Error.severity)
			List(name, es.length.toString, errors.toString,
				if lat.count == 0 then "-" else lat.p50.toString,
				if lat.count == 0 then "-" else lat.p95.toString,
				if lat.count == 0 then "-" else lat.p99.toString,
				if lat.count == 0 then "-" else lat.max.toString)
		)
		out.append(table(List("component", "entries", "errors", "p50ms", "p95ms", "p99ms", "maxms"), compRows))

		// Top error messages
		val problems = entries.filter(_.level.severity >= Level.Warn.severity)
		out.append(s"\nTop ${opts.top} warning/error messages\n")
		if problems.isEmpty then out.append("  (none)\n")
		else
			val top = Stats.topN(Stats.countBy(problems, e => s"[${e.component}] ${e.message}"), opts.top)
			out.append(table(List("message", "count"), top.map((m, n) => List(m, n.toString))))

		// Busiest users / IPs
		val users = Stats.countBy(entries.filter(_.fields.contains("user")), _.fields.getOrElse("user", "?"))
		if users.nonEmpty then
			out.append(s"\nTop ${opts.top} users\n")
			out.append(table(List("user", "entries"), Stats.topN(users, opts.top).map((u, n) => List(u, n.toString))))
		val ips = entries.flatMap(_.fields.get("ip").toList).toSet
		out.append(s"\nDistinct client IPs: ${ips.size}\n")

		// Traffic per minute
		out.append("\nTraffic per minute\n")
		val perMinute = Stats.countBy(entries, _.minuteBucket).sortBy(_._1)
		val peak = perMinute.foldLeft(0)((m, p) => Math.max(m, p._2))
		for (minute, n) <- perMinute do
			out.append(s"  ${minute.replace("T", " ")}  ${n.toString.padLeft(4, ' ')}  ${bar(n, peak, 40)}\n")

		// Malformed lines
		if opts.showMalformed && loaded.malformed.nonEmpty then
			out.append(s"\nMalformed lines (${loaded.malformed.length})\n")
			for m <- loaded.malformed.take(10) do
				out.append(s"  ${m.source}:${m.lineNo}: ${m.reason}\n")
			if loaded.malformed.length > 10 then
				out.append(s"  ... and ${loaded.malformed.length - 10} more\n")
		out.toString

	def csv(entries: List[LogEntry]): String =
		val out = StringBuilder()
		out.append("timestamp,level,component,latency_ms,user,message\n")
		for e <- entries do
			val cells = List(
				e.timestamp.toIso8601,
				e.level.name,
				e.component,
				e.latencyMs.map(_.toString).getOrElse(""),
				e.fields.getOrElse("user", ""),
				e.message
			)
			out.append(cells.map(csvEscape).mkString(",") + "\n")
		out.toString

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

@main def main(args: List[String]): Unit =
	Cli.parse(args) match
		case Err(msg) =>
			eprintln(s"logscope: $msg")
			Sys.exit(2)
		case Ok(opts) =>
			Reader.load(opts.files) match
				case Err(msg) =>
					eprintln(s"logscope: $msg")
					Sys.exit(2)
				case Ok(loaded) =>
					val entries = Stats.filter(loaded.entries, opts)
					opts.format match
						case OutputFormat.Text => print(Render.text(opts, loaded, entries))
						case OutputFormat.Csv  => print(Render.csv(entries))
					val hasErrors = entries.exists(_.level.severity >= Level.Error.severity)
					if opts.failOnError && hasErrors then Sys.exit(1)

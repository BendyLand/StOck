enum Bucket:
	case Empty
	case Entry(key: String, value: Int, next: Bucket)

class StringIntMap:
	private val bucketCount: Int
	private val buckets: Array[Bucket]
	private var itemCount: Int = 0

	def this(count: Int) =
		val safeCount = if count < 1 then 1 else count
		bucketCount = safeCount
		buckets = new Array[Bucket](safeCount)
		var i = 0
		while i < safeCount do
			buckets(i) = Bucket.Empty
			i += 1

	def this() =
		this(4)

	def size: Int = itemCount
	def bucketCapacity: Int = bucketCount

	private def hash(key: String): Int =
		var h = 7
		var i = 0
		while i < key.length do
			h = (h * 31 + (key.charAt(i) - ' ')) % 100003
			i += 1
		val r = h % bucketCount
		if r < 0 then r + bucketCount else r

	private def updateChain(chain: Bucket, key: String, value: Int): Bucket =
		chain match
			case Bucket.Empty =>
				itemCount += 1
				Bucket.Entry(key, value, Bucket.Empty)
			case Bucket.Entry(k, v, next) =>
				if k == key then
					Bucket.Entry(key, value, next)
				else
					Bucket.Entry(k, v, updateChain(next, key, value))

	private def removeChain(chain: Bucket, key: String): Bucket =
		chain match
			case Bucket.Empty =>
				Bucket.Empty
			case Bucket.Entry(k, v, next) =>
				if k == key then
					itemCount -= 1
					next
				else
					Bucket.Entry(k, v, removeChain(next, key))

	def put(key: String, value: Int): Unit =
		val idx = hash(key)
		buckets(idx) = updateChain(buckets(idx), key, value)

	def remove(key: String): Unit =
		val idx = hash(key)
		buckets(idx) = removeChain(buckets(idx), key)

	def getOrElse(key: String, fallback: Int): Int =
		var cur = buckets(hash(key))
		var ans = fallback
		var done = false
		while !done do
			cur match
				case Bucket.Empty =>
					done = true
				case Bucket.Entry(k, v, next) =>
					if k == key then
						ans = v
						done = true
					else
						cur = next
		ans

class DNode(val key: Int, var value: Int):
	var prev: DNode = this
	var next: DNode = this

	def this(sentinelKey: Int) =
		this(sentinelKey, 0)

class LruCache:
	private val capacity: Int
	private val head: DNode = DNode(-1)
	private val tail: DNode = DNode(-2)
	private var count: Int = 0

	def this(cap: Int) =
		capacity = if cap < 1 then 1 else cap
		head.next = tail
		tail.prev = head

	def this(cap: Int, warmKey: Int, warmVal: Int) =
		this(cap)
		put(warmKey, warmVal)

	private def detach(node: DNode): Unit =
		val p = node.prev
		val n = node.next
		p.next = n
		n.prev = p

	private def attachFront(node: DNode): Unit =
		val first = head.next
		node.prev = head
		node.next = first
		head.next = node
		first.prev = node

	private def findNode(key: Int): DNode =
		var cur = head.next
		var found: DNode = head
		while cur != tail && found == head do
			if cur.key == key then
				found = cur
			cur = cur.next
		found

	def get(key: Int): Int =
		val node = findNode(key)
		if node == head then
			-1
		else
			detach(node)
			attachFront(node)
			node.value

	def put(key: Int, value: Int): Unit =
		val existing = findNode(key)
		if existing != head then
			existing.value = value
			detach(existing)
			attachFront(existing)
		else
			if count == capacity then
				val victim = tail.prev
				detach(victim)
				count -= 1
			val fresh = DNode(key, value)
			attachFront(fresh)
			count += 1

	def orderCode: Int =
		var code = 0
		var cur = head.next
		while cur != tail do
			code = code * 10 + cur.key
			cur = cur.next
		code

	def valueSum: Int =
		var total = 0
		var cur = head.next
		while cur != tail do
			total += cur.value
			cur = cur.next
		total

@main def runExplicitCtors(): Unit =
	val map = StringIntMap(2)
	var i = 1
	while i <= 6 do
		map.put(s"item_$i", i * 10)
		i += 1

	map.put("item_3", 999)
	map.remove("item_2")

	val k3 = "xx_item_3_yy".substring(3, 9)
	val k2 = "xx_item_2_yy".substring(3, 9)
	val k5 = "xx_item_5_yy".substring(3, 9)

	val v3 = map.getOrElse(k3, -1)
	val v2 = map.getOrElse(k2, -1)
	val v5 = map.getOrElse(k5, -1)

	// Test 0-arg delegating constructor and clamped negative capacity
	val defaultMap = StringIntMap()
	defaultMap.put("k", 42)
	val clampedMap = StringIntMap(-5)
	clampedMap.put("a", 7)
	clampedMap.put("b", 8)
	val overloadSum =
		defaultMap.getOrElse("k", 0) +
		clampedMap.getOrElse("a", 0) +
		clampedMap.getOrElse("b", 0)

	// Starts pre-warmed with (1 -> 10) via 3-arg delegating constructor
	val lru = LruCache(3, 1, 10)
	lru.put(2, 20)
	lru.put(3, 30)
	val hit1 = lru.get(1)     // order: 1, 3, 2
	lru.put(4, 40)            // evicts 2 -> order: 4, 1, 3
	val miss2 = lru.get(2)    // -1
	lru.put(3, 300)           // order: 3, 4, 1
	lru.put(5, 50)            // evicts 1 -> order: 5, 3, 4

	println(s"Map lookups: $v3, $v2, $v5 | size: ${map.size}")
	println(s"Ctor overloads: sum=$overloadSum | caps=${defaultMap.bucketCapacity},${clampedMap.bucketCapacity}")
	println(s"LRU hit/miss: $hit1, $miss2 | order: ${lru.orderCode} | sum: ${lru.valueSum}")

package codec

enum Packet:
	case Ping(seq: Int)
	case Payload(channel: Int, data: List[Int])
	case Transform(inner: Packet, mapFn: Int => Int)

object Defaults:
	val headerWeight: Int = 100

object Processor:
	private def sumMapped(items: List[Int], fn: Int => Int): Int =
		var total = 0
		for x <- items do
			total += fn(x)
		total

	def decode(pkt: Packet): Int =
		pkt match
			case Packet.Ping(seq) =>
				seq
			case Packet.Payload(ch, data) =>
				ch * Defaults.headerWeight + sumMapped(data, x => x)
			case Packet.Transform(inner, fn) =>
				inner match
					case Packet.Payload(ch, data) =>
						ch * Defaults.headerWeight + sumMapped(data, fn)
					case _ =>
						fn(decode(inner))

	def makeAck(pkt: Packet): Packet =
		Packet.Ping(decode(pkt) + 1)

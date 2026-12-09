package main

import "codec"

@main def runCrossPackageAdt(): Unit =
	val base = codec.Packet.Payload(3, 10 :: 20 :: 30 :: Nil)
	val localBias = 5

	// Closure allocated in `main` (capturing `localBias`) executed inside `codec`
	val wrapped = codec.Packet.Transform(base, x => x * 2 + localBias)
	val score = codec.Processor.decode(wrapped) // 3*100 + (25 + 45 + 65) = 435

	// `enum` constructed in `codec` and pattern-matched in `main`
	val ack = codec.Processor.makeAck(wrapped)
	val ackSeq = ack match
		case codec.Packet.Ping(seq) => seq + codec.Defaults.headerWeight
		case _                      => -1

	println(s"Decoded score: $score")
	println(s"Ack seq in main: $ackSeq")

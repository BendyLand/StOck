enum Maybe[T]:
	case Empty
	case Just(value: T)

case class Job(id: Int, retries: Int, weight: Int, active: Boolean)

trait Stage[A, B]:
	def step(input: A): B

	def runAll(items: List[A]): List[B] =
		var acc: List[B] = Nil
		for x <- items do
			acc = step(x) :: acc
		acc.reverse

class JobScorer(val bonus: Int, val cap: Int) extends Stage[Job, Maybe[(Int, Int)]]:
	def step(job: Job): Maybe[(Int, Int)] =
		if !job.active then
			Maybe.Empty
		else
			val raw = job.weight * (job.retries + 1) + bonus
			val clamped = if raw > cap then cap else raw
			Maybe.Just((job.id, clamped))

object ResultAnalyzer:
	def summarize(xs: List[Maybe[(Int, Int)]], highCutoff: Int): (Int, Int, Int) =
		var dropped = 0
		var highSum = 0
		var lowSum = 0
		for item <- xs do
			item match
				case Maybe.Empty =>
					dropped += 1
				case Maybe.Just((1 | 5, score)) if score >= highCutoff =>
					highSum += score * 2
				case Maybe.Just((id, score)) if score >= highCutoff =>
					highSum += score + id
				case Maybe.Just((id, score)) =>
					lowSum += score * 10 + id
		(dropped, highSum, lowSum)

@main def runGenericTraitAndMatchStress(): Unit =
	val j1 = Job(1, 2, 10, true)
	val j2 = j1.copy(active = false, id = 2)
	val j3 = j1.copy(weight = 20, id = 3)
	val j4 = Job(4, 0, 7, true)
	val j5 = Job(5, 1, 15, true)

	val stage: Stage[Job, Maybe[(Int, Int)]] = JobScorer(5, 50)
	val outcomes = stage.runAll(j1 :: j2 :: j3 :: j4 :: j5 :: Nil)
	val (dropped, high, low) = ResultAnalyzer.summarize(outcomes, 35)

	println(s"Pipeline summary: dropped=$dropped, high=$high, low=$low")

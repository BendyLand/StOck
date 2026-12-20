// shipctl.st — Self-contained StOck release bundler, encrypted vault & local artifact mirror CLI
import std.cli.Cli
import std.toml.Toml
import std.json.Json
import std.compress.Gzip
import std.archive.{Tar, TarEntry, Zip}
import std.crypto.Crypto
import std.encoding.Base64
import std.http.{Http, HttpResponse}
import std.fs.Fs
import std.path.Path
import std.os.Sys
import std.process.Process

enum ReleaseChannel:
	case Alpha
	case Beta
	case Stable

case class ReleaseConfig(
	name: String,
	version: String,
	channel: ReleaseChannel,
	entrypoint: String,
	notes: Option[String],
	extraFiles: List[String]
)

case class ReleaseReceipt(
	releaseId: String,
	name: String,
	version: String,
	channel: ReleaseChannel,
	tarGzSha256: String,
	zipSha256: String,
	encryptedTokenB64: String,
	installedOutput: String
)

def buildSpec() =
	Cli.spec("shipctl", "Self-contained release packager, AEAD token sealer, and HTTP mirror verifier")
		.version("1.0.0")
		.requiredOption("workspace", "w", "Path to release workspace containing release.toml")
		.option("secret", "s", "Secret token to seal into receipt", Some("default-release-token"))

def runPipeline(workspace: String, secretToken: String): Result[ReleaseReceipt, String] = {
	val manifestPath = Path.join(workspace, "release.toml")
	val tomlRaw = Fs.readText(manifestPath).mapErr(_.message)?
	val cfg = Toml.decode[ReleaseConfig](tomlRaw)?

	val srcDir = Path.join(workspace, "src")
	val distDir = Path.join(workspace, "dist")
	Fs.mkdirAll(distDir).mapErr(_.message)?

	val tgzPath = Path.join(distDir, s"${cfg.name}-${cfg.version}.tar.gz")
	val zipPath = Path.join(distDir, s"${cfg.name}-${cfg.version}.zip")
	val tgzBytes = Tar.packDir(srcDir, tgzPath, true).mapErr(_.message)?
	val zipBytes = Zip.packDir(srcDir, zipPath).mapErr(_.message)?

	val tgzSha = Crypto.sha256(tgzBytes)
	val zipSha = Crypto.sha256(zipBytes)
	val relId = Crypto.uuidV7()

	// Seal deployment secret with a deterministic key derived via BLAKE3 + random 24-byte XChaCha20-Poly1305 nonce
	val vaultKey = Crypto.blake3Bytes(s"shipctl-vault:${cfg.name}:${cfg.version}", 32)
	val aad = s"$relId:${cfg.channel}"
	val sealedToken = Crypto.encrypt(vaultKey, secretToken, aad)?
	val unsealedCheck = Crypto.decryptString(vaultKey, sealedToken, aad)?
	if unsealedCheck != secretToken then {
		return Err("vault round-trip mismatch")
	}

	// Serve release index (gzipped JSON) & .tar.gz artifact from an ephemeral local HTTP/1.1 mirror
	val mirror = Http.serveAsync("127.0.0.1:0", req => {
		req.path match {
			case "/index.json" =>
				val idxJson = Json.encode(cfg)
				HttpResponse.bytes(Gzip.compress(idxJson), "application/json")
					.withHeader("Content-Encoding", "gzip")
			case "/artifact.tar.gz" =>
				HttpResponse.bytes(tgzBytes, "application/gzip")
					.withHeader("X-Sha256", tgzSha)
			case _ =>
				HttpResponse.notFound()
		}
	}).mapErr(_.message)?
	defer mirror.close()

	// Fetch & verify index (transparently gunzipped by std.http) + download & verify tarball
	val idxResp = Http.get(s"${mirror.url}/index.json").mapErr(_.message)?
	val fetchedCfg = Json.decode[ReleaseConfig](idxResp.body)?
	if fetchedCfg != cfg then {
		return Err("fetched ReleaseConfig did not match local release.toml")
	}

	val dlResp = Http.get(s"${mirror.url}/artifact.tar.gz").mapErr(_.message)?
	if Crypto.sha256(dlResp.bodyBytes) != tgzSha then {
		return Err("downloaded artifact SHA-256 mismatch")
	}

	val installDir = Path.join(workspace, "installed")
	Tar.extractBytes(dlResp.bodyBytes, installDir).mapErr(_.message)?
	val binPath = Path.join(installDir, cfg.entrypoint)

	val runOut =
		if Sys.os() == "windows" then "windows-skip-exec"
		else {
			Fs.chmod(binPath, 0o755).mapErr(_.message)?
			val quotedArg = Process.quote(s"${cfg.name}@${cfg.version}")
			val argv = Process.splitCmd(s"${Process.quote(binPath)} $quotedArg")?
			val pr = Process.run(argv).mapErr(_.message)?
			pr.stdout.trim
		}

	Ok(ReleaseReceipt(
		releaseId = relId,
		name = cfg.name,
		version = cfg.version,
		channel = cfg.channel,
		tarGzSha256 = tgzSha,
		zipSha256 = zipSha,
		encryptedTokenB64 = Base64.encode(sealedToken),
		installedOutput = runOut
	))
}

@main def main(args: List[String]): Unit = {
	val spec = buildSpec()
	spec.parse(args) match {
		case Err(msg) =>
			eprintln(msg)
			Sys.exit(2)
		case Ok(parsed) =>
			if parsed.helpRequested || parsed.versionRequested then {
				println(parsed.helpText)
				return ()
			}
			val ws = parsed.getOrElse("workspace", "")
			val sec = parsed.getOrElse("secret", "default-release-token")
			runPipeline(ws, sec) match {
				case Ok(receipt) =>
					println(Json.encode(receipt))
				case Err(err) =>
					eprintln(s"shipctl error: $err")
					Sys.exit(1)
			}
	}
}

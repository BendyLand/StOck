import std.test.*
import std.fs.Fs
import std.path.Path
import std.os.Sys
import std.process.Process
import std.toml.Toml
import std.json.Json
import std.archive.{Tar, Zip}
import std.crypto.Crypto
import std.encoding.Base64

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

@test("lock-in end-to-end CLI tool: TOML manifest -> Tar.gz/Zip -> AEAD vault -> HTTP mirror -> stock bundle native binary")
def testLockInShipCtlAndNativeBundle(): Unit = {
	val stockExe = assertOk(Sys.exePath())
	val tmp = assertOk(Fs.tempDir("stock-lockin-"))
	defer Fs.removeAll(tmp)

	// Prepare sample project workspace for shipctl
	val ws = Path.join(tmp, "proj")
	val srcBinDir = Path.join(ws, "src/bin")
	val srcConfDir = Path.join(ws, "src/conf")
	assertOk(Fs.mkdirAll(srcBinDir))
	assertOk(Fs.mkdirAll(srcConfDir))

	val entryScript = Path.join(srcBinDir, "app.sh")
	assertOk(Fs.writeText(entryScript, "#!/bin/sh\necho \"launched:$1\"\n"))
	assertOk(Fs.writeText(Path.join(srcConfDir, "defaults.json"), "{\"workers\":4}\n"))

	val cfg = ReleaseConfig(
		name = "orbit-agent",
		version = "2.4.0",
		channel = ReleaseChannel.Stable,
		entrypoint = "bin/app.sh",
		notes = Some("Zero-C-FFI self-contained release"),
		extraFiles = List("conf/defaults.json")
	)
	assertOk(Fs.writeText(Path.join(ws, "release.toml"), Toml.encode(cfg)))

	// 1. Bundle examples/shipctl.st into a standalone native executable (`stock bundle`)
	val bundledBin = Path.join(tmp, if Sys.os() == "windows" then "shipctl.exe" else "shipctl")
	val bundleRes = assertOk(Process.run(List(stockExe, "bundle", "examples/shipctl.st", "-o", bundledBin)))
	assertEq(bundleRes.exitCode, 0, s"stock bundle failed: ${bundleRes.stderr}")
	assertTrue(Fs.isFile(bundledBin))

	// 2. Execute the standalone bundled native executable!
	val secret = "deploy_secret_token_2026"
	val runRes = assertOk(Process.run(List(bundledBin, "--workspace", ws, "--secret", secret)))
	assertEq(runRes.exitCode, 0, s"bundled shipctl failed: ${runRes.stderr}")

	val receipt = assertOk(Json.decode[ReleaseReceipt](runRes.stdout.trim))
	assertEq(receipt.name, "orbit-agent")
	assertEq(receipt.version, "2.4.0")
	assertEq(receipt.channel, ReleaseChannel.Stable)
	assertEq(receipt.releaseId.charAt(14), '7')
	if Sys.os() != "windows" then {
		assertEq(receipt.installedOutput, "launched:orbit-agent@2.4.0")
	}

	// Verify generated .tar.gz and .zip artifacts on disk match receipt SHA-256 digests
	val tgzPath = Path.join(ws, "dist/orbit-agent-2.4.0.tar.gz")
	val zipPath = Path.join(ws, "dist/orbit-agent-2.4.0.zip")
	assertEq(Crypto.sha256(assertOk(Fs.readBytes(tgzPath))), receipt.tarGzSha256)
	assertEq(Crypto.sha256(assertOk(Fs.readBytes(zipPath))), receipt.zipSha256)
	assertTrue(assertOk(Tar.list(tgzPath)).contains("bin/app.sh"))
	assertTrue(assertOk(Zip.list(zipPath)).contains("conf/defaults.json"))

	// Verify the AEAD-sealed token inside the receipt decrypts with the derived BLAKE3 key
	val vaultKey = Crypto.blake3Bytes("shipctl-vault:orbit-agent:2.4.0", 32)
	val sealedBytes = assertOk(Base64.decode(receipt.encryptedTokenB64))
	val opened = assertOk(Crypto.decryptString(vaultKey, sealedBytes, s"${receipt.releaseId}:Stable"))
	assertEq(opened, secret)
}

"use strict";

const assert = require("node:assert/strict");
const { execFileSync, spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const test = require("node:test");

const scriptPath = path.resolve(__dirname, "../custom_commands/update_MM.sh");

function git (args, cwd) {
	execFileSync("git", args, { cwd, stdio: "ignore" });
}

function createRemote (root, name) {
	const remote = path.join(root, `${name}.git`);
	const seed = path.join(root, `${name}-seed`);
	fs.mkdirSync(seed);
	git(["init", "--bare", "--initial-branch=main", remote], root);
	git(["init", "--initial-branch=main"], seed);
	git(["config", "user.name", "Update Test"], seed);
	git(["config", "user.email", "update-test@example.invalid"], seed);
	fs.writeFileSync(path.join(seed, "README.md"), "initial\n");
	if (name === "core") {
		fs.writeFileSync(path.join(seed, "package.json"), JSON.stringify({
			scripts: { "install-mm": "true" }
		}));
	}
	git(["add", "."], seed);
	git(["commit", "-m", "initial"], seed);
	git(["remote", "add", "origin", remote], seed);
	git(["push", "-u", "origin", "main"], seed);
	return { remote, seed };
}

function pushChange (seed, content) {
	fs.writeFileSync(path.join(seed, "change.txt"), `${content}\n`);
	git(["add", "change.txt"], seed);
	git(["commit", "-m", content], seed);
	git(["push"], seed);
}

test("update check detects upstream changes in core and Git-backed modules", (t) => {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "mmm-ha-update-"));
	t.after(() => fs.rmSync(root, { recursive: true, force: true }));

	const coreRemote = createRemote(root, "core");
	const moduleRemote = createRemote(root, "module");
	const mmDir = path.join(root, "MagicMirror");
	fs.mkdirSync(mmDir);
	git(["clone", "--branch", "main", coreRemote.remote, mmDir], root);
	const modulesDir = path.join(mmDir, "modules");
	fs.mkdirSync(modulesDir);
	git(["clone", "--branch", "main", moduleRemote.remote, path.join(modulesDir, "MMM-Test")], root);
	pushChange(coreRemote.seed, "core update");
	pushChange(moduleRemote.seed, "module update");

	const logFile = path.join(root, "update.log");
	const binDir = path.join(root, "bin");
	fs.mkdirSync(binDir);
	const pm2Log = path.join(root, "pm2.log");
	fs.writeFileSync(path.join(binDir, "pm2"), `#!/bin/sh\nprintf '%s\\n' "$*" >> "$PM2_TEST_LOG"\n`);
	fs.chmodSync(path.join(binDir, "pm2"), 0o755);
	const env = {
		...process.env,
		PATH: `${binDir}:${process.env.PATH}`,
		PM2_TEST_LOG: pm2Log,
		MM_UPDATE_LOG_FILE: logFile,
		MM_UPDATE_LOG_COUNT_FILE: path.join(root, "update.count"),
		MM_UPDATE_LOCK_FILE: path.join(root, "update.lock")
	};
	const result = spawnSync("bash", [scriptPath, "--check", mmDir], { encoding: "utf8", env });

	assert.equal(result.status, 0, `${result.stdout}\n${result.stderr}`);
	assert.match(fs.readFileSync(logFile, "utf8"), /Update status: available/);

	const install = spawnSync("bash", [scriptPath, "--install", mmDir], { encoding: "utf8", env });
	assert.equal(install.status, 0, `${install.stdout}\n${install.stderr}`);
	assert.match(fs.readFileSync(logFile, "utf8"), /Update status: success/);
	assert.equal(fs.readFileSync(pm2Log, "utf8").trim(), "restart mm");

	const moduleDir = path.join(modulesDir, "MMM-Test");
	git(["remote", "set-url", "origin", path.join(root, "missing-remote.git")], moduleDir);
	const failedCheck = spawnSync("bash", [scriptPath, "--check", mmDir], { encoding: "utf8", env });
	assert.notEqual(failedCheck.status, 0);
	assert.match(fs.readFileSync(logFile, "utf8"), /Update status: check_failed/);
});

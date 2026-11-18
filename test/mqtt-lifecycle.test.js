"use strict";

const assert = require("node:assert/strict");
const { EventEmitter } = require("node:events");
const Module = require("node:module");
const path = require("node:path");
const test = require("node:test");

class FakeMqttClient extends EventEmitter {
	constructor () {
		super();
		this.connected = false;
		this.disconnecting = false;
		this.published = [];
		this.subscriptions = [];
	}

	publish (...args) {
		this.published.push(args);
		const callback = args[3];
		if (typeof callback === "function") callback(null);
	}

	end () {
		this.endCalls = (this.endCalls || 0) + 1;
		const callback = arguments[arguments.length - 1];
		if (typeof callback === "function") callback();
	}

	subscribe (topics, callback) {
		this.subscriptions.push(topics);
		callback(null, []);
	}
}

function loadHelper ({ stubPublishConfigs = true } = {}) {
	const client = new FakeMqttClient();
	const originalLoad = Module._load;
	Module._load = function (request, parent, isMain) {
		if (request === "node_helper") return { create: (definition) => definition };
		if (request === "logger") {
			return { debug () {}, error () {}, info () {}, warn () {} };
		}
		if (request === "mqtt") return { connect: () => client };
		if (request === "puppeteer") return {};
		if (request === "systeminformation") {
			return {
				system: async () => ({ serial: "test-serial" }),
				baseboard: async () => ({ serial: "test-board" })
			};
		}
		return originalLoad(request, parent, isMain);
	};

	const helperPath = require.resolve("../node_helper");
	delete require.cache[helperPath];
	let helper;
	try {
		helper = require(helperPath);
	} finally {
		Module._load = originalLoad;
	}

	helper.config = {
		deviceName: "Test Mirror",
		mqttServer: "mqtt://localhost",
		moduleControl: true
	};
	helper.modules = [{ name: "Clock", urlPath: "clock", hidden: false }];
	helper.stateTopic = "Test Mirror";
	helper.setTopic = "Test Mirror/set";
	helper.availabilityTopic = "Test Mirror/availability";
	if (stubPublishConfigs) {
		helper.publishConfigCalls = 0;
		helper.publishConfigs = async () => {
			helper.publishConfigCalls += 1;
		};
	}
	helper.connectMQTT();
	return { client, helper };
}

test("close is safe when the current client is already null", () => {
	const { client, helper } = loadHelper();
	helper.client = null;
	assert.doesNotThrow(() => client.emit("close"));
});

test("close does not publish when the client is disconnected", () => {
	const { client } = loadHelper();
	client.connected = false;
	client.emit("close");
	assert.equal(client.published.length, 0);
});

test("publishStates is safe without a client", () => {
	const { helper } = loadHelper();
	helper.client = null;
	assert.doesNotThrow(() => helper.publishStates());
});

test("publishStates skips a disconnected client", () => {
	const { client, helper } = loadHelper();
	client.connected = false;
	helper.publishStates();
	assert.equal(client.published.length, 0);
});

test("publishStates publishes normally while connected", () => {
	const { client, helper } = loadHelper();
	client.connected = true;
	helper.publishStates();
	assert.deepEqual(client.published, [[
		"Test Mirror",
		JSON.stringify({ clock: "ON" }),
		{ retain: true }
	]]);
});

test("publishing resumes after reconnect", () => {
	const { client, helper } = loadHelper();
	client.connected = true;
	client.emit("connect");
	client.connected = false;
	client.emit("close");
	client.connected = true;
	client.emit("connect");
	assert.equal(client.published.filter(([topic]) => topic === "Test Mirror/availability").length, 2);
	client.published = [];
	helper.publishStates();
	assert.equal(client.published.length, 1);
	assert.equal(helper.publishConfigCalls, 2);
});

test("publishing is skipped while the client is shutting down", () => {
	const { client, helper } = loadHelper();
	client.connected = true;
	client.disconnecting = true;
	helper.publishStates();
	assert.equal(client.published.length, 0);
});

test("reconnect does not duplicate message handling", () => {
	const { client, helper } = loadHelper();
	helper.config.pm2ProcessName = "test-process";
	let restartCalls = 0;
	helper.handleRestart = () => {
		restartCalls += 1;
	};
	client.connected = true;
	client.emit("connect");
	client.emit("close");
	client.connected = true;
	client.emit("connect");
	assert.equal(client.listenerCount("message"), 1);
	client.emit("message", "Test Mirror/set/restart", Buffer.from("restart"));
	assert.equal(restartCalls, 1);
});

test("close handler leaves offline availability to the Last Will", () => {
	const { client } = loadHelper();
	client.connected = true;
	client.emit("connect");
	client.published = [];
	client.connected = false;
	client.emit("close");
	assert.equal(client.published.length, 0);
});

test("intentional MQTT shutdown publishes offline before ending the client", () => {
	const { client, helper } = loadHelper();
	client.connected = true;
	helper.disconnectMQTT();
	const [topic, payload, options, callback] = client.published[0];
	assert.equal(topic, "Test Mirror/availability");
	assert.equal(payload, "offline");
	assert.deepEqual(options, { retain: true, qos: 1 });
	assert.equal(typeof callback, "function");
	assert.equal(client.endCalls, 1);
	assert.equal(helper.client, null);
});

test("update discovery adds native update and diagnostic status entities", async () => {
	const { client, helper } = loadHelper({ stubPublishConfigs: false });
	helper.config.autodiscoveryTopic = "homeassistant";
	client.connected = true;

	await helper.publishConfigs();

	const update = client.published.find(([topic]) => topic === "homeassistant/update/test_mirror/software/config");
	const status = client.published.find(([topic]) => topic === "homeassistant/sensor/test_mirror/update_status/config");
	assert.ok(update, JSON.stringify(client.published.map(([topic]) => topic)));
	assert.ok(status);
	assert.equal(JSON.parse(update[1]).state_topic, "Test Mirror/update/state");
	assert.equal(JSON.parse(update[1]).command_topic, "Test Mirror/set/update");
	assert.equal(JSON.parse(update[1]).payload_install, "install");
	assert.equal(JSON.parse(status[1]).name, "Update Process");
	assert.equal(JSON.parse(status[1]).value_template, "{{ value_json.display_status }}");
});

test("updateMonitoring false disables update discovery", async () => {
	const { client, helper } = loadHelper({ stubPublishConfigs: false });
	helper.config.updateMonitoring = false;
	helper.config.autodiscoveryTopic = "homeassistant";
	client.connected = true;

	await helper.publishConfigs();

	assert.equal(client.published.some(([topic]) => topic.startsWith("homeassistant/update/")), false);
});

test("update install commands launch the updater in install mode", async () => {
	const { helper } = loadHelper();
	const modes = [];
	helper.launchUpdateProcess = (mode) => modes.push(mode);

	await helper.handleMqttMessage("Test Mirror/set/update", Buffer.from("install"));

	assert.deepEqual(modes, ["install"]);
});

test("update command topic is subscribed by default", () => {
	const { client } = loadHelper();
	client.connected = true;

	client.emit("connect");

	assert.ok(client.subscriptions[0].includes("Test Mirror/set/update"));
});

test("startup update checks are scheduled once", () => {
	const { helper } = loadHelper();
	const modes = [];
	helper.launchUpdateProcess = (mode) => modes.push(mode);

	helper.scheduleUpdateChecks();
	helper.scheduleUpdateChecks();
	clearInterval(helper.updateCheckTimer);

	assert.deepEqual(modes, ["check"]);
});

test("update process environment carries MQTT configuration to the detached script", () => {
	const { helper } = loadHelper();
	helper.config.username = "mqtt-user";
	helper.config.password = "mqtt-password";

	const env = helper.updateProcessEnvironment();

	assert.equal(env.MM_UPDATE_MQTT_SERVER, "mqtt://localhost");
	assert.equal(env.MM_UPDATE_MQTT_PORT, "1883");
	assert.equal(env.MM_UPDATE_MQTT_USERNAME, "mqtt-user");
	assert.equal(env.MM_UPDATE_MQTT_PASSWORD, "mqtt-password");
	assert.equal(env.MM_UPDATE_STATE_TOPIC, "Test Mirror/update/state");
	assert.equal(env.MM_UPDATE_STATUS_TOPIC, "Test Mirror/update/status");
});

test("built-in updater and MagicMirror root resolve relative to the module", () => {
	const { helper } = loadHelper();

	assert.equal(helper.resolveUpdateScript(), path.resolve(__dirname, "..", "custom_commands", "update_MM.sh"));
	assert.equal(helper.resolveUpdateDirectory(), path.resolve(__dirname, "../../.."));
});

test("update status publisher retains progress and diagnostic state", async () => {
	const client = new FakeMqttClient();
	const originalLoad = Module._load;
	const originalArgv = process.argv;
	const originalEnv = {
		server: process.env.MM_UPDATE_MQTT_SERVER,
		stateTopic: process.env.MM_UPDATE_STATE_TOPIC,
		statusTopic: process.env.MM_UPDATE_STATUS_TOPIC
	};
	Module._load = function (request, parent, isMain) {
		if (request === "mqtt") {
			return {
				connect: () => {
					setImmediate(() => client.emit("connect"));
					return client;
				}
			};
		}
		return originalLoad(request, parent, isMain);
	};

	process.argv = [
		process.execPath,
		"publish_update_status.js",
		"installed-token",
		"latest-token",
		"true",
		"50",
		"installing",
		"Updating core"
	];
	process.env.MM_UPDATE_MQTT_SERVER = "mqtt://localhost";
	process.env.MM_UPDATE_STATE_TOPIC = "Mirror/update/state";
	process.env.MM_UPDATE_STATUS_TOPIC = "Mirror/update/status";
	const publisherPath = require.resolve("../custom_commands/publish_update_status");
	delete require.cache[publisherPath];
	try {
		require(publisherPath);
	} finally {
		Module._load = originalLoad;
		process.argv = originalArgv;
		if (originalEnv.server === undefined) delete process.env.MM_UPDATE_MQTT_SERVER;
		else process.env.MM_UPDATE_MQTT_SERVER = originalEnv.server;
		if (originalEnv.stateTopic === undefined) delete process.env.MM_UPDATE_STATE_TOPIC;
		else process.env.MM_UPDATE_STATE_TOPIC = originalEnv.stateTopic;
		if (originalEnv.statusTopic === undefined) delete process.env.MM_UPDATE_STATUS_TOPIC;
		else process.env.MM_UPDATE_STATUS_TOPIC = originalEnv.statusTopic;
		delete require.cache[publisherPath];
	}

	await new Promise((resolve) => setImmediate(resolve));
	const stateMessage = client.published.find(([topic]) => topic === "Mirror/update/state");
	const statusMessage = client.published.find(([topic]) => topic === "Mirror/update/status");
	assert.ok(stateMessage);
	assert.ok(statusMessage);
	assert.deepEqual(JSON.parse(stateMessage[1]), {
		installed_version: "installed-token",
		latest_version: "latest-token",
		in_progress: true,
		update_percentage: 50,
		release_summary: "Updating core"
	});
	assert.equal(JSON.parse(statusMessage[1]).status, "installing");
	assert.equal(JSON.parse(statusMessage[1]).display_status, "Updating");
	assert.equal(stateMessage[2].retain, true);
	assert.equal(statusMessage[2].retain, true);
});

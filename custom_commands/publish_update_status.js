"use strict";

const mqtt = require("mqtt");

const [installedVersion, latestVersion, inProgressArg, percentageArg, status, message] = process.argv.slice(2);
const server = process.env.MM_UPDATE_MQTT_SERVER;
const stateTopic = process.env.MM_UPDATE_STATE_TOPIC;
const statusTopic = process.env.MM_UPDATE_STATUS_TOPIC;

if (!server || !stateTopic || !statusTopic || !status) {
	console.error("Missing MQTT update status configuration or status value.");
	process.exit(1);
}

const displayStatus = {
	available: "Idle",
	up_to_date: "Idle",
	installing: "Updating",
	restarting: "Restarting",
	success: "Completed",
	failed: "Failed",
	check_failed: "Check failed",
	busy: "Already running"
}[status] || status.replace(/_/g, " ");

const options = {
	clientId: `MMM_HA_Update_${process.pid}`,
	port: Number(process.env.MM_UPDATE_MQTT_PORT || 1883),
	reconnectPeriod: 0,
	connectTimeout: 10000
};

if (process.env.MM_UPDATE_MQTT_USERNAME) options.username = process.env.MM_UPDATE_MQTT_USERNAME;
if (process.env.MM_UPDATE_MQTT_PASSWORD) options.password = process.env.MM_UPDATE_MQTT_PASSWORD;

const client = mqtt.connect(server, options);
const payloads = [{
	topic: statusTopic,
	payload: JSON.stringify({
		status,
		display_status: displayStatus,
		message: message || "",
		updated_at: new Date().toISOString(),
		installed_version: installedVersion || "",
		latest_version: latestVersion || ""
	})
}];

if (installedVersion && latestVersion) {
	const updateState = {
		installed_version: installedVersion,
		latest_version: latestVersion,
		in_progress: inProgressArg === "true"
	};
	if (percentageArg !== "") updateState.update_percentage = Number(percentageArg);
	if (message) updateState.release_summary = message.slice(0, 255);
	payloads.push({
		topic: stateTopic,
		payload: JSON.stringify(updateState)
	});
}

let finished = false;
let pending = payloads.length;
const timeout = setTimeout(() => fail(new Error("Timed out publishing update status")), 15000);

function finish (error) {
	if (finished) return;
	finished = true;
	clearTimeout(timeout);
	if (error) {
		console.error(error.message || error);
		process.exitCode = 1;
	}
	client.end(Boolean(error), {}, () => {
		if (error) process.exit(1);
	});
}

function fail (error) {
	finish(error);
}

client.on("error", fail);
client.on("connect", () => {
	for (const item of payloads) {
		client.publish(item.topic, item.payload, { qos: 1, retain: true }, (error) => {
			if (error) {
				fail(error);
				return;
			}
			pending -= 1;
			if (pending === 0) finish();
		});
	}
});

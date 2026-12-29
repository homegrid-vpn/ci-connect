'use strict';
// Runs connect.sh. The action has this small wrapper only because GitHub offers "post" (see post.js) to
// JavaScript actions, not to composite ones. It uses nothing outside Node.js itself.
const { spawn } = require('child_process');
const path = require('path');

function linuxOnly() {
  console.log("::error title=HomeGrid VPN::This action runs on Linux runners only. Set 'runs-on: ubuntu-24.04'.");
  console.log('この action は Linux のランナーだけで動きます。runs-on を ubuntu-24.04 にしてください。');
  process.exitCode = 1;
}

if (process.env.RUNNER_OS !== 'Linux') {
  linuxOnly();
} else {
  const child = spawn('bash', [path.join(__dirname, 'connect.sh')], {
    stdio: 'inherit',
    env: { ...process.env, HG_PROFILE_ID: process.env['INPUT_PROFILE-ID'] || '' },
  });
  // When a job is cancelled, the runner signals this process only. Pass it on, so that connect.sh can clean up.
  for (const name of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(name, () => child.kill(name));
  child.on('error', linuxOnly); // bash could not be started. There is no "exit" then.
  child.on('exit', (code) => { process.exitCode = code === null ? 1 : code; });
}

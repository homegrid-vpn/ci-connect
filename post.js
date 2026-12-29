'use strict';
// Runs at the end of the job, also when the job failed or was cancelled, and even without the disconnect step.
// disconnect.sh does nothing when the job is already disconnected.
const { spawnSync } = require('child_process');
const path = require('path');

spawnSync('bash', [path.join(__dirname, 'disconnect', 'disconnect.sh')], { stdio: 'inherit' });

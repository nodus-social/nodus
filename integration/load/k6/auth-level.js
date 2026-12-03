// One steady authenticated concurrency level, for locating the post-fix knee.
//
// The baseline auth curve is a ramp (`authenticated.js`), so its buckets average
// a moving VU count. This script holds one target for the whole run and reuses
// the warm authenticated mix, which is what a saturation point should be read
// from:
//
//   k6 run -e BASE_URL=... -e START_MS=... -e LEVEL_NAMES=400 -e STAGE_ENDS=45 \
//       -e DURATION=45s -e PROFILE_ID=... -e AUTH_TOKEN=... k6/auth-level.js
//
// LEVEL_NAMES must be one label and STAGE_ENDS one boundary, because there is
// exactly one step.

/* global __ENV */

import { Recorder } from './lib.js';

const recorder = new Recorder([
    'home_timeline',
    'notifications',
    'profile',
    'profile_statuses',
]);

const VUS = Number(__ENV.VUS || 50);
const DURATION = __ENV.DURATION || '45s';
const PROFILE_ID = __ENV.PROFILE_ID;
const TOKEN = __ENV.AUTH_TOKEN;

export const options = {
    scenarios: {
        steady_auth_level: {
            executor: 'constant-vus',
            vus: VUS,
            duration: DURATION,
            gracefulStop: '5s',
        },
    },
    summaryTrendStats: ['avg', 'min', 'med', 'p(50)', 'p(90)', 'p(95)', 'p(99)', 'max'],
};

const authorized = {
    headers: { Authorization: `Bearer ${TOKEN}` },
    tags: { mode: 'warm' },
};

export default function () {
    const roll = Math.random();
    if (roll < 0.6) {
        recorder.get('home_timeline', '/api/v1/timelines/home?limit=20', authorized);
    } else if (roll < 0.8) {
        recorder.get('notifications', '/api/v1/notifications?limit=20', authorized);
    } else if (roll < 0.9) {
        recorder.get('profile', `/api/v1/accounts/${PROFILE_ID}`, authorized);
    } else {
        recorder.get(
            'profile_statuses',
            `/api/v1/accounts/${PROFILE_ID}/statuses?limit=20`,
            authorized
        );
    }
}

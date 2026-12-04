#!/usr/bin/env node
require('../tools/agent-build.mjs').ensureAgentBuild();
require('../server/dist/server.js');

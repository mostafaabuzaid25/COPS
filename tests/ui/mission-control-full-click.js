// Run the maintained comprehensive driver unchanged, retaining its actual
// assertions and exit status while isolating this migration's artifacts.
const fs = require('fs');
const path = require('path');
process.argv[4] = path.join(process.argv[4] || 'tests/ui/results',
  'mission-control-pro-gap-closure', 'full-click');
// Each invocation owns this output directory. Earlier attempts are archived
// separately; stale failure markers or screenshots must not enter a new run.
fs.rmSync(process.argv[4], { recursive: true, force: true });
fs.mkdirSync(process.argv[4], { recursive: true });
require('./verify.js');

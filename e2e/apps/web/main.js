const path = require("path");
const { greet } = require("@e2e/greet");

// The copy of lodash node really loads, and the version in its package.json.
const lodashDir = path.dirname(require.resolve("lodash"));
const lodashPackage = require(path.join(lodashDir, "package.json"));

console.log(greet("bazel"));
console.log(`lodash ${lodashPackage.version}`);
console.log(`lodash loaded from ${lodashDir}`);

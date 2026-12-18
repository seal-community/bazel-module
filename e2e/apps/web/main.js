const { greet } = require("@e2e/greet");
const lodashPackage = require("lodash/package.json");

console.log(greet("bazel"));
console.log(`lodash ${lodashPackage.version}`);

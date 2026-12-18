const _ = require("lodash");

exports.greet = (name) => `Hello, ${_.capitalize(name)}!`;

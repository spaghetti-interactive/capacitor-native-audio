const ionic = require('@ionic/eslint-config/recommended');

module.exports = [{ ignores: ['.build/**', '.gradle/**', 'build', 'dist', 'example-app', 'docs'] }, ...ionic];

const mysql = require('mysql2/promise');

const password = process.env.DB_PASSWORD;
if (!password) {
  throw new Error('DB_PASSWORD environment variable is required');
}

const pool = mysql.createPool({
  host: process.env.DB_HOST || 'localhost',
  port: parseInt(process.env.DB_PORT || '3306', 10),
  user: process.env.DB_USER || 'wineknot',
  password,
  database: process.env.DB_NAME || 'wineknot',
  // MySQL empties its login cache on every restart, and the first login after
  // that needs the server's RSA key. mysql2 >= 3.26 refuses to fetch it over
  // plain TCP, so a reboot left the API unable to connect. The DB port is only
  // reachable on the private compose network, which makes fetching it safe.
  allowPublicKeyRetrieval: process.env.DB_ALLOW_PUBLIC_KEY_RETRIEVAL !== 'false',
  waitForConnections: true,
  connectionLimit: 10,
});

module.exports = pool;

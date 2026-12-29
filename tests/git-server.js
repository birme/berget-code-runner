// Git smart HTTP server for tests, behind basic auth.
// Usage: git-server.js <repo root> <accepted password>
const http = require('http');
const { spawn } = require('child_process');
const [root, password] = process.argv.slice(2);

const srv = http.createServer((req, res) => {
  const auth = Buffer.from((req.headers.authorization || '').replace(/^Basic /, ''), 'base64').toString();
  // the password, or (as GitHub does) the token as user name with x-oauth-basic
  if (auth.slice(auth.indexOf(':') + 1) !== password && auth !== `${password}:x-oauth-basic`) {
    res.writeHead(401, { 'WWW-Authenticate': 'Basic realm="git"' });
    return res.end();
  }
  const url = new URL(req.url, 'http://localhost');
  const git = spawn('git', ['http-backend'], {
    env: {
      PATH: process.env.PATH,
      GIT_PROJECT_ROOT: root,
      GIT_HTTP_EXPORT_ALL: '1',
      PATH_INFO: url.pathname,
      QUERY_STRING: url.search.slice(1),
      REQUEST_METHOD: req.method,
      CONTENT_TYPE: req.headers['content-type'] || '',
      HTTP_CONTENT_ENCODING: req.headers['content-encoding'] || '',
      HTTP_GIT_PROTOCOL: req.headers['git-protocol'] || ''
    }
  });
  req.pipe(git.stdin);
  const chunks = [];
  git.stdout.on('data', (c) => chunks.push(c));
  git.on('close', () => {
    const out = Buffer.concat(chunks);
    const end = out.indexOf('\r\n\r\n');
    let status = 200;
    for (const line of out.subarray(0, end).toString().split('\r\n')) {
      const name = line.slice(0, line.indexOf(':'));
      const value = line.slice(line.indexOf(':') + 2);
      if (name === 'Status') status = parseInt(value, 10);
      else res.setHeader(name, value);
    }
    res.writeHead(status);
    res.end(out.subarray(end + 4));
  });
});
srv.listen(0, '127.0.0.1', () => console.log(srv.address().port));

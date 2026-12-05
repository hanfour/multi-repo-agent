// Second layer behind the CLI, which already prints URLs without credentials:
// whatever a command or a project's own tooling writes, a credential carried
// in a URL does not reach the MCP client. Deliberately narrow, so ordinary
// output passes through byte for byte.

const REDACTED = "[redacted]";

// scheme://user:password@ — any scheme, since connection strings use it too.
const USERINFO_WITH_PASSWORD = /\b([a-z][a-z0-9+.-]*:\/\/)[^\s/@:]+:[^\s/@]*@/gi;

// https://token@host — only http(s): `ssh://git@host` names no secret.
const HTTP_USERINFO = /\b(https?:\/\/)[^\s/@:]+@/gi;

const SECRET_PARAMS = [
  "token",
  "access_token",
  "id_token",
  "refresh_token",
  "private_token",
  "api_key",
  "apikey",
  "api-key",
  "key",
  "secret",
  "client_secret",
  "password",
  "passwd",
  "pwd",
  "auth",
  "authorization",
  "sig",
  "signature",
  "x-amz-signature",
  "x-amz-credential",
  "x-amz-security-token",
  "x-goog-signature",
  "x-goog-credential",
];

// ?name=value or &name=value: the name stays, so the reader can still see what
// kind of URL it was.
const SECRET_QUERY_PARAM = new RegExp(
  `([?&](?:${SECRET_PARAMS.join("|")})=)[^&#\\s"'<>)]+`,
  "gi",
);

export function redactSecrets(text: string): string {
  return text
    .replace(USERINFO_WITH_PASSWORD, `$1${REDACTED}@`)
    .replace(HTTP_USERINFO, `$1${REDACTED}@`)
    .replace(SECRET_QUERY_PARAM, `$1${REDACTED}`);
}
